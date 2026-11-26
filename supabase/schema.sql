-- Safe to rerun; upgrades milestone 1 without deleting existing rooms.
begin;
create table if not exists public.rooms (
 id uuid primary key default gen_random_uuid(),
 code text unique not null default substr(replace(gen_random_uuid()::text, '-', ''), 1, 10),
 members uuid[] not null,
 state jsonb not null default '{"queue":[],"current":null,"playing":false,"position":0,"at":0,"messages":[]}',
 version bigint not null default 0,
 expires_at timestamptz not null default now() + interval '7 days'
);
alter table public.rooms add column if not exists recent_commands text[] not null default '{}';
alter table public.rooms add column if not exists legacy_code text;
create unique index if not exists rooms_legacy_code_idx on public.rooms(legacy_code);
alter table public.rooms alter column code set default substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
create index if not exists rooms_expiry_idx on public.rooms(expires_at);
alter table public.rooms enable row level security;
revoke all on public.rooms from anon, authenticated;
grant select on public.rooms to authenticated;
drop policy if exists member_read on public.rooms;
create policy member_read on public.rooms for select to authenticated
 using (auth.uid() = any(members) and expires_at > now());
create table if not exists public.room_limits (
 actor uuid not null, bucket text not null, window_at timestamptz not null,
 hits integer not null, primary key(actor, bucket)
);
alter table public.room_limits enable row level security;
revoke all on public.room_limits from public, anon, authenticated;

create or replace function public.check_room_limit(bucket_name text, maximum integer)
returns void language plpgsql security definer set search_path = public as $$
declare n integer;
begin
 if auth.uid() is null then raise exception 'Sign in first'; end if;
 insert into room_limits as l values(auth.uid(), bucket_name, clock_timestamp(), 1)
 on conflict(actor, bucket) do update set
 hits = case when l.window_at < clock_timestamp() - interval '1 minute' then 1 else l.hits + 1 end,
 window_at = case when l.window_at < clock_timestamp() - interval '1 minute' then clock_timestamp() else l.window_at end
 returning hits into n;
 if n > maximum then raise exception 'Too many requests. Wait one minute and retry.'; end if;
end $$;
revoke all on function public.check_room_limit(text, integer) from public, anon, authenticated;

create or replace function public.open_room(invite text default null)
returns public.rooms language plpgsql security definer set search_path = public as $$
declare r public.rooms; attempts integer := 0;
begin
 perform check_room_limit('open', 10);
 -- Opportunistic retention cleanup; admin Cron can also run cleanup_syncora.
 delete from rooms where expires_at <= now();
 delete from room_limits where window_at < now() - interval '1 day';
 perform pg_advisory_xact_lock(hashtextextended(auth.uid()::text, 0));
 if invite is null then
 if (select count(*) from rooms where auth.uid() = any(members) and expires_at > now()) >= 5
 then raise exception 'You already have five active rooms. Leave one first.'; end if;
 loop
 begin
 insert into rooms(members) values(array[auth.uid()]) returning * into r;
 exit;
 exception when unique_violation then
 attempts := attempts + 1;
 if attempts >= 5 then raise exception 'Could not create a room. Please retry.'; end if;
 end;
 end loop;
 else
 invite := lower(replace(trim(invite), '-', ''));
 if invite !~ '^([a-f0-9]{10}|[a-f0-9]{32})$' then raise exception 'Invalid room code'; end if;
 select * into r from rooms where (code = invite or legacy_code = invite) and expires_at > now() for update;
 if r.id is null then raise exception 'Room not found or expired'; end if;
 if not auth.uid() = any(r.members) then
 if cardinality(r.members) >= 6 then raise exception 'This room is full (maximum 6 people)'; end if;
 if (select count(*) from rooms where auth.uid() = any(members) and expires_at > now()) >= 5
 then raise exception 'You already have five active rooms. Leave one first.'; end if;
 r.members := array_append(r.members, auth.uid());
 end if;
 update rooms set members = r.members, expires_at = now() + interval '7 days', version = version + 1
 where id = r.id returning * into r;
 end if;
 return r;
end $$;

drop function if exists public.save_room(uuid, bigint, jsonb);
create or replace function public.room_action(room_id uuid, command_id uuid, action jsonb)
returns public.rooms language plpgsql security definer set search_path = public as $$
declare r public.rooms; s jsonb; q jsonb; p jsonb; item jsonb; kind text;
 idx integer; dest integer; stamp bigint; receipt text;
begin
 if auth.uid() is null then raise exception 'Sign in first'; end if;
 select * into r from rooms where id = room_id for update;
 if r.id is null or not auth.uid() = any(r.members) or r.expires_at <= now()
 then raise exception 'Room access denied or expired'; end if;
 if command_id is null then raise exception 'Missing command ID'; end if;
 receipt := auth.uid()::text || ':' || command_id::text;
 if receipt = any(r.recent_commands) then return r; end if;
 perform check_room_limit('action', 120);
 if action is null or jsonb_typeof(action) <> 'object' or pg_column_size(action) > 4096
 then raise exception 'Invalid command'; end if;
 kind := action->>'type'; p := action->'payload'; s := r.state; q := s->'queue';
 if kind = 'controls' then
   if auth.uid() is distinct from r.members[1] then raise exception 'Only the host can change room controls'; end if;
   if jsonb_typeof(p->'hostOnly') is distinct from 'boolean' then raise exception 'Invalid control setting'; end if;
 elsif coalesce((s->>'hostOnly')::boolean, false) and kind <> 'chat' and auth.uid() is distinct from r.members[1] then
   raise exception 'Only the host can change playback or the queue';
 end if;
 stamp := greatest(floor(extract(epoch from clock_timestamp()) * 1000)::bigint, coalesce((s->>'at')::bigint, 0) + 1);
 if kind in ('play', 'skip', 'previous', 'restart', 'transport') then
 stamp := greatest(floor(extract(epoch from clock_timestamp()) * 1000)::bigint + 1500, coalesce((s->>'at')::bigint, 0) + 1);
 end if;
 if kind = 'controls' then
 s := s || jsonb_build_object('hostOnly', (p->>'hostOnly')::boolean, 'controlsVersion', 1);
 elsif kind = 'add' then
 if jsonb_typeof(p) is distinct from 'object' or (p->>'id') is null
 or (p->>'id') !~ '^[A-Za-z0-9_-]{11}$' or (p->>'key') is null
 or length(p->>'key') not between 1 and 64 or length(p->>'title') not between 1 and 120
 or (p->>'title') is null then raise exception 'Invalid video'; end if;
 if jsonb_array_length(q) >= 100 then raise exception 'Queue is full'; end if;
 if exists(select 1 from jsonb_array_elements(q) v where v->>'key' = p->>'key')
 or s->'current'->>'key' = p->>'key' then raise exception 'Duplicate queue item'; end if;
 q := q || jsonb_build_array(jsonb_build_object('key', p->>'key', 'id', p->>'id', 'title', p->>'title'));
 elsif kind in ('remove', 'move', 'play') then
 select ord::integer - 1, v into idx, item from jsonb_array_elements(q) with ordinality a(v, ord)
 where v->>'key' = p->>'key';
 if idx is null then return r; end if;
 if kind <> 'play' then q := q - idx; end if;
 if kind = 'remove' and s->'current'->>'key' = item->>'key' then
 s := s || jsonb_build_object('current', null, 'playing', false, 'position', 0, 'at', stamp);
 end if;
 if kind = 'move' then
 if jsonb_typeof(p->'to') is distinct from 'number' or (p->>'to') !~ '^\d{1,3}$'
 then raise exception 'Invalid queue position'; end if;
 dest := greatest(0, least((p->>'to')::integer, jsonb_array_length(q)));
 if dest = jsonb_array_length(q) then q := q || jsonb_build_array(item);
 else q := jsonb_insert(q, array[dest::text], item); end if;
 elsif kind = 'play' then
 q := (select coalesce(jsonb_agg(v order by ord), '[]'::jsonb) from jsonb_array_elements(q) with ordinality a(v, ord)
 where v->>'key' <> item->>'key' and v->>'key' is distinct from s->'current'->>'key');
 q := jsonb_build_array(item) || q || case when s->'current' <> 'null'::jsonb and s->'current'->>'key' <> item->>'key' then jsonb_build_array(s->'current') else '[]'::jsonb end;
 s := s || jsonb_build_object('current', item, 'playing', true, 'position', 0, 'at', stamp);
 end if;
 elsif kind in ('skip', 'previous', 'restart') then
 if (p->>'key') is distinct from (s->'current'->>'key') then return r; end if;
 if p ? 'at' and (p->>'at') is distinct from (s->>'at') then return r; end if;
 if kind = 'skip' and s->'current' <> 'null'::jsonb and jsonb_array_length(q) > 1 then
 q := (select coalesce(jsonb_agg(v order by ord), '[]'::jsonb) from jsonb_array_elements(q) with ordinality a(v, ord) where v->>'key' <> s->'current'->>'key') || jsonb_build_array(s->'current');
 elsif kind = 'previous' and s->'current' <> 'null'::jsonb and jsonb_array_length(q) > 1 then
 q := jsonb_build_array(q->(jsonb_array_length(q)-1)) || (q - (jsonb_array_length(q)-1));
 end if;
 item := q->0;
 s := s || jsonb_build_object('current', coalesce(item, s->'current'), 'playing', item is not null and not (kind = 'skip' and s->'current' <> 'null'::jsonb and jsonb_array_length(q) = 1), 'position', 0, 'at', stamp);
 elsif kind = 'transport' then
 if s->'current' = 'null'::jsonb or (p->>'key') is distinct from (s->'current'->>'key') then return r; end if;
 if jsonb_typeof(p->'playing') is distinct from 'boolean' or jsonb_typeof(p->'position') is distinct from 'number'
 or (p->>'position')::numeric not between 0 and 604800 then raise exception 'Invalid playback command'; end if;
 s := s || jsonb_build_object('playing', p->'playing', 'position', least(604800, (p->>'position')::numeric + case when p->'seek' = 'true'::jsonb or s->'playing' <> 'true'::jsonb then 0 else greatest(0, stamp - floor(extract(epoch from clock_timestamp()) * 1000)) / 1000.0 end), 'at', stamp);
 elsif kind = 'chat' then
 perform check_room_limit('chat', 30);
 if jsonb_typeof(p) is distinct from 'object' or (p->>'text') is null
 or length(trim(p->>'text')) not between 1 and 500 or (p->>'name') is null
 or length(trim(p->>'name')) not between 1 and 30 then raise exception 'Invalid message'; end if;
 item := jsonb_build_object('id', command_id, 'sender', auth.uid(), 'name', trim(p->>'name'), 'text', trim(p->>'text'), 'at', stamp);
 s := jsonb_set(s, '{messages}', (s->'messages') || jsonb_build_array(item));
 if jsonb_array_length(s->'messages') > 100 then s := jsonb_set(s, '{messages}', (s->'messages') - 0); end if;
 else raise exception 'Unknown command'; end if;
 select ord::integer - 1 into idx from jsonb_array_elements(q) with ordinality a(v, ord) where v->>'key' = s->'current'->>'key';
 if idx > 0 then q := jsonb_build_array(q->idx) || (q - idx); end if;
 s := jsonb_set(s, '{queue}', q);
 update rooms set state = s, expires_at = now() + interval '7 days', version = version + 1,
 recent_commands = (array_prepend(receipt, recent_commands))[1:2048]
 where id = room_id returning * into r;
 return r;
end $$;

create or replace function public.leave_room(room_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
 if auth.uid() is null then raise exception 'Sign in first'; end if;
 update rooms set members = array_remove(members, auth.uid()), version = version + 1
 where id = room_id and auth.uid() = any(members);
 delete from rooms where id = room_id and cardinality(members) = 0;
end $$;
create or replace function public.room_clock() returns double precision
language sql volatile set search_path = public as $$select extract(epoch from clock_timestamp()) * 1000$$;
create or replace function public.cleanup_syncora() returns void
language plpgsql security definer set search_path = public as $$
begin
 delete from rooms where expires_at <= now();
 delete from room_limits where window_at < now() - interval '1 day';
end $$;
revoke all on function public.cleanup_syncora() from public, anon, authenticated;
grant execute on function public.cleanup_syncora() to service_role;
revoke all on function public.open_room(text) from public, anon;
revoke all on function public.room_action(uuid, uuid, jsonb) from public, anon;
revoke all on function public.leave_room(uuid) from public, anon;
revoke all on function public.room_clock() from public, anon;
grant execute on function public.open_room(text), public.room_action(uuid, uuid, jsonb), public.leave_room(uuid), public.room_clock() to authenticated;
do $$begin
 if to_regclass('realtime.messages') is not null then
 execute 'drop policy if exists syncora_presence_read on realtime.messages';
 execute 'drop policy if exists syncora_presence_write on realtime.messages';
 execute $policy$create policy syncora_presence_read on realtime.messages for select to authenticated
 using (extension = 'presence' and exists(select 1 from public.rooms where id::text = split_part(realtime.topic(), ':', 2) and realtime.topic() = 'room:' || id::text and auth.uid() = any(members) and expires_at > now()))$policy$;
 execute $policy$create policy syncora_presence_write on realtime.messages for insert to authenticated
 with check (extension = 'presence' and exists(select 1 from public.rooms where id::text = split_part(realtime.topic(), ':', 2) and realtime.topic() = 'room:' || id::text and auth.uid() = any(members) and expires_at > now()))$policy$;
 end if;
 if exists(select 1 from pg_publication where pubname = 'supabase_realtime') and not exists(
 select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'rooms'
 ) then alter publication supabase_realtime add table public.rooms; end if;
end $$;
commit;

-- Persistent abuse budgets: rejection responses commit counters rather than throwing.
begin;
create or replace function public.consume_syncora_budget(bucket_name text, maximum integer, seconds integer)
returns boolean language plpgsql security definer set search_path = public as $$
declare n integer;
begin
 if auth.uid() is null then return false; end if;
 insert into room_limits as l values(auth.uid(), bucket_name, clock_timestamp(), 1)
 on conflict(actor,bucket) do update set
 hits = case when l.window_at <= clock_timestamp() - make_interval(secs => seconds) then 1 else least(l.hits + 1, maximum + 1) end,
 window_at = case when l.window_at <= clock_timestamp() - make_interval(secs => seconds) then clock_timestamp() else l.window_at end
 returning hits into n;
 return n <= maximum;
end $$;
revoke all on function public.consume_syncora_budget(text,integer,integer) from public,anon,authenticated;

create or replace function public.secure_room_request(operation text, invite text default null, room_id uuid default null, command_id uuid default null, action jsonb default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare result public.rooms; n integer;
begin
 if auth.uid() is null or auth.jwt()->>'is_anonymous' is distinct from 'false' then return jsonb_build_object('error','Sign in with Google to use rooms'); end if;
 if operation not in ('open','action') or operation is null then return jsonb_build_object('error','Invalid operation'); end if;
 if not consume_syncora_budget('request:' || operation, case when operation='open' then 10 else 120 end,60)
 then return jsonb_build_object('error','Too many requests. Wait one minute and retry.'); end if;
 if operation='action' then
 if action is null or jsonb_typeof(action) is distinct from 'object' or pg_column_size(action)>4096
 or jsonb_typeof(action->'type') is distinct from 'string' or jsonb_typeof(action->'payload') is distinct from 'object'
 then return jsonb_build_object('error','Invalid command'); end if;
 if action->>'type'='add' and (jsonb_typeof(action->'payload'->'title') is distinct from 'string'
 or jsonb_typeof(action->'payload'->'id') is distinct from 'string' or jsonb_typeof(action->'payload'->'key') is distinct from 'string')
 then return jsonb_build_object('error','Invalid video'); end if;
 if action->>'type'='chat' and (jsonb_typeof(action->'payload'->'name') is distinct from 'string'
 or jsonb_typeof(action->'payload'->'text') is distinct from 'string')
 then return jsonb_build_object('error','Invalid message'); end if;
 end if;
 if operation='open' and invite is null then
 insert into search_budget as b values('rooms:day',clock_timestamp(),1)
 on conflict(scope) do update set
 hits=case when b.window_at<=clock_timestamp()-interval '1 day' then 1 else least(b.hits+1,201) end,
 window_at=case when b.window_at<=clock_timestamp()-interval '1 day' then clock_timestamp() else b.window_at end
 returning hits into n;
 if n>200 then return jsonb_build_object('error','Room creation daily limit reached. Try later or join an existing room.'); end if;
 end if;
 -- Only this inner block rolls back on invalid guesses/commands. Budget remains.
 begin
 if operation='open' then result := open_room(invite);
 else result := room_action(room_id,command_id,action); end if;
 return jsonb_build_object('data',to_jsonb(result));
 exception when raise_exception then return jsonb_build_object('error',SQLERRM);
 when others then return jsonb_build_object('error','Invalid request. Check your input and retry.');
 end;
end $$;
revoke all on function public.secure_room_request(text,text,uuid,uuid,jsonb) from public,anon;
grant execute on function public.secure_room_request(text,text,uuid,uuid,jsonb) to authenticated;
revoke all on function public.open_room(text),public.room_action(uuid,uuid,jsonb) from public,anon,authenticated;

create table if not exists public.search_budget (
 scope text primary key, window_at timestamptz not null, hits integer not null
);
alter table public.search_budget enable row level security;
revoke all on public.search_budget from public,anon,authenticated;
create or replace function public.reserve_youtube_search()
returns jsonb language plpgsql security definer set search_path = public as $$
declare room uuid; n integer;
begin
 if auth.uid() is null or auth.jwt()->>'is_anonymous' is distinct from 'false' then return jsonb_build_object('status',401); end if;
 if not consume_syncora_budget('search:minute',6,60) or not consume_syncora_budget('search:day',30,86400)
 then return jsonb_build_object('status',429); end if;
 select id into room from rooms where auth.uid()=any(members) and expires_at>now() order by id limit 1;
 if room is null then return jsonb_build_object('status',403); end if;
 -- Serialize all reservations before the shared Google quota can be spent.
 insert into search_budget as b values('youtube:day',clock_timestamp(),1)
 on conflict(scope) do update set
 hits=case when b.window_at<=clock_timestamp()-interval '1 day' then 1 else least(b.hits+1,81) end,
 window_at=case when b.window_at<=clock_timestamp()-interval '1 day' then clock_timestamp() else b.window_at end
 returning hits into n;
 if n>80 then return jsonb_build_object('status',429); end if;
 return jsonb_build_object('status',200);
end $$;
revoke all on function public.reserve_youtube_search() from public,anon;
grant execute on function public.reserve_youtube_search() to authenticated;
commit;

-- Host is the first remaining member. Releasing that seat transfers hosting.
-- Back to lobby does not release a seat or transfer hosting.
begin;
alter table public.rooms alter column state set default '{"queue":[],"current":null,"playing":false,"position":0,"at":0,"messages":[],"hostOnly":false,"controlsVersion":1}'::jsonb;
update public.rooms set state = state || '{"controlsVersion":1}'::jsonb where state->>'controlsVersion' is distinct from '1';
commit;
begin;
create table if not exists public.account_libraries (
 owner_id uuid primary key, playlists jsonb not null default '[]', room_names jsonb not null default '{}', updated_at timestamptz not null default now()
);
alter table public.account_libraries enable row level security;
revoke all on public.account_libraries from public,anon,authenticated;
grant select on public.account_libraries to authenticated;
drop policy if exists own_library on public.account_libraries;
create policy own_library on public.account_libraries for select to authenticated using(owner_id=auth.uid() and auth.jwt()->>'is_anonymous'='false');
create table if not exists public.guest_account_transfers (
 guest_id uuid primary key, token_hash text unique not null, expires_at timestamptz not null, claimed_by uuid
);
alter table public.guest_account_transfers enable row level security;
revoke all on public.guest_account_transfers from public,anon,authenticated;
create or replace function public.prepare_guest_transfer(token text) returns void language plpgsql security definer set search_path=public as $$
begin
 if auth.uid() is null or auth.jwt()->>'is_anonymous' is distinct from 'true' then raise exception 'A guest session is required'; end if;
 if token is null or token !~ '^[a-f0-9]{64}$' then raise exception 'Invalid transfer token'; end if;
 perform check_room_limit('prepare_transfer',5);
 delete from guest_account_transfers where expires_at<now();
 insert into guest_account_transfers values(auth.uid(),encode(sha256(convert_to(token,'UTF8')),'hex'),now()+interval '30 minutes',null)
 on conflict(guest_id) do update set token_hash=excluded.token_hash,expires_at=excluded.expires_at,claimed_by=null;
end $$;
create or replace function public.claim_guest_transfer(token text) returns void language plpgsql security definer set search_path=public as $$
declare transfer guest_account_transfers; r rooms; n integer;
begin
 if auth.uid() is null or auth.jwt()->>'is_anonymous' is distinct from 'false' then raise exception 'Sign in with Google first'; end if;
 if token is null or token !~ '^[a-f0-9]{64}$' then raise exception 'Invalid transfer token'; end if;
 perform check_room_limit('claim_transfer',10);
 select * into transfer from guest_account_transfers where token_hash=encode(sha256(convert_to(token,'UTF8')),'hex') for update;
 if transfer.guest_id is null or transfer.expires_at<=now() or (transfer.claimed_by is not null and transfer.claimed_by<>auth.uid()) then raise exception 'Guest transfer expired or unavailable'; end if;
 if transfer.claimed_by=auth.uid() then return; end if;
 perform pg_advisory_xact_lock(hashtextextended(auth.uid()::text,0));
 select count(*) into n from rooms where expires_at>now() and (auth.uid()=any(members) or transfer.guest_id=any(members));
 if n>5 then raise exception 'Release a room first: accounts support five active rooms. Then retry importing guest rooms.'; end if;
 for r in select * from rooms where transfer.guest_id=any(members) and expires_at>now() order by id for update loop
  update rooms set members=(select array_agg(member order by first_position) from (select case when v=transfer.guest_id then auth.uid() else v end as member,min(ord) as first_position from unnest(r.members) with ordinality a(v,ord) group by 1) unique_members),version=version+1 where id=r.id;
 end loop;
 update guest_account_transfers set claimed_by=auth.uid() where guest_id=transfer.guest_id;
end $$;
create or replace function public.account_library(operation text,payload jsonb default '{}') returns jsonb language plpgsql security definer set search_path=public as $$
declare library account_libraries; item jsonb; track jsonb; key text; room_key uuid;
begin
 if auth.uid() is null or auth.jwt()->>'is_anonymous' is distinct from 'false' then return jsonb_build_object('error','Sign in with Google to sync your library'); end if;
 if not consume_syncora_budget('account_library',120,60) then return jsonb_build_object('error','Too many library requests. Please wait a minute.'); end if;
 begin
 insert into account_libraries(owner_id) values(auth.uid()) on conflict do nothing;
 select * into library from account_libraries where owner_id=auth.uid() for update;
 if payload is null or jsonb_typeof(payload)<>'object' or pg_column_size(payload)>50000 then raise exception 'Invalid library request'; end if;
 if operation='save_playlist' then
  item:=payload; key:=item->>'id';
  if key is null or key !~ '^[A-Za-z0-9-]{1,64}$' or jsonb_typeof(item->'name') is distinct from 'string' or length(trim(item->>'name')) not between 1 and 40 or jsonb_typeof(item->'tracks') is distinct from 'array' then raise exception 'Invalid playlist'; end if;
  if jsonb_array_length(item->'tracks') not between 1 and 100 then raise exception 'Playlists need 1 to 100 videos'; end if;
  for track in select value from jsonb_array_elements(item->'tracks') loop
   if jsonb_typeof(track)<>'object' or jsonb_typeof(track->'id') is distinct from 'string' or track->>'id' !~ '^[A-Za-z0-9_-]{11}$' or jsonb_typeof(track->'title') is distinct from 'string' or length(trim(track->>'title')) not between 1 and 120 then raise exception 'Invalid playlist video'; end if;
  end loop;
  library.playlists:=(select coalesce(jsonb_agg(v),'[]') from jsonb_array_elements(library.playlists) v where v->>'id'<>key);
  if jsonb_array_length(library.playlists)>=20 then raise exception 'You can save up to 20 playlists'; end if;
  item:=jsonb_build_object('id',key,'name',trim(item->>'name'),'tracks',(select jsonb_agg(jsonb_build_object('id',v->>'id','title',trim(v->>'title'))) from jsonb_array_elements(item->'tracks') v));
  library.playlists:=library.playlists||jsonb_build_array(item);
 elsif operation='delete_playlist' then
  library.playlists:=(select coalesce(jsonb_agg(v),'[]') from jsonb_array_elements(library.playlists) v where v->>'id' is distinct from payload->>'id');
 elsif operation in ('name_room','hide_room') then
  room_key:=(payload->>'id')::uuid;
  if not exists(select 1 from rooms where id=room_key and auth.uid()=any(members) and expires_at>now()) then raise exception 'Room access denied or expired'; end if;
  if jsonb_typeof(payload->'name') is distinct from 'string' or length(trim(payload->>'name')) not between 1 and 40 then raise exception 'Room names need 1 to 40 characters'; end if;
  library.room_names:=jsonb_set(library.room_names,array[room_key::text],jsonb_build_object('name',trim(payload->>'name'),'hidden',operation='hide_room'));
 elsif operation<>'read' or operation is null then raise exception 'Unknown library operation'; end if;
 update account_libraries set playlists=library.playlists,room_names=library.room_names,updated_at=now() where owner_id=auth.uid();
 return jsonb_build_object('data',jsonb_build_object('playlists',library.playlists,'room_names',library.room_names));
 exception when others then return jsonb_build_object('error',SQLERRM); end;
end $$;
revoke all on function public.prepare_guest_transfer(text),public.claim_guest_transfer(text),public.account_library(text,jsonb) from public,anon;
grant execute on function public.prepare_guest_transfer(text),public.claim_guest_transfer(text),public.account_library(text,jsonb) to authenticated;
-- Enforce account access even for previously issued guest sessions.
drop policy if exists account_room_access on public.rooms;
create policy account_room_access on public.rooms as restrictive for select to authenticated
using (auth.jwt()->>'is_anonymous' = 'false');
commit;
