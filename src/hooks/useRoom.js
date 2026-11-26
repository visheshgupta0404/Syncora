import { useEffect, useRef, useState } from "react";
import { db, measureClock, readRoom, rpc, signIn } from "../lib/backend";
import { initialState, reduce, parseInvite } from "../lib/model";
import { readSaved, save } from "../lib/storage";
import { cleanRooms, rememberRoom } from "../lib/library";
import { normalizeRoom, normalizeRoomState } from "../lib/roomState";
import { roomEntryError, roomPeople } from "../lib/roomExperience";

export function useRoom(notify, account, name) {
  const [recentRooms, setRecentRooms] = useState(() =>
    cleanRooms(readSaved("recentRooms")),
  );
  const [userId, setUserId] = useState(null);
  const [entryError, setEntryError] = useState(null);
  const [presenceState, setPresenceState] = useState({});
  const presenceChannel = useRef(null);
  const currentName = useRef(name);
  currentName.current = name;
  function storeRooms(next) {
    if (!save("recentRooms", next))
      notice.current("Room history could not be saved on this device.");
    setRecentRooms(next);
  }
  function remember(r) {
    if (actor.current && !actor.current.is_anonymous) {
      const saved = account?.library?.room_names?.[r.id];
      if (saved?.hidden)
        account.mutate("name_room", {
          id: r.id,
          name: saved.name || "My room",
        });
      account?.refresh();
      return;
    }
    storeRooms(rememberRoom(readSaved("recentRooms", []), r));
  }
  function forget(id) {
    if (readSaved("room")?.id === id) save("room", null);
    storeRooms(
      cleanRooms(readSaved("recentRooms", [])).filter((item) => item.id !== id),
    );
  }
  function rename(id, name) {
    storeRooms(
      cleanRooms(readSaved("recentRooms", [])).map((item) =>
        item.id === id
          ? { ...item, name: name.trim().slice(0, 40) || "My room" }
          : item,
      ),
    );
  }
  const [room, setRoom] = useState(null),
    [busy, setBusy] = useState(false);
  const [status, setStatus] = useState("Not connected"),
    [online, setOnline] = useState(navigator.onLine);
  const [offset, setOffset] = useState(0),
    [presence, setPresence] = useState(0);
  const ref = useRef(null),
    epoch = useRef(0),
    chain = useRef(Promise.resolve()),
    actor = useRef(null);
  const notice = useRef(notify);
  notice.current = notify;
  const accept = (r, generation) => {
    if (
      generation !== epoch.current ||
      (ref.current && r.id !== ref.current.id)
    )
      return;
    if (ref.current && r.version < ref.current.version) return;
    const next = normalizeRoom(r);
    ref.current = next;
    setRoom(next);
  };
  const reset = () => {
    epoch.current++;
    ref.current = null;
    setRoom(null);
    setPresence(0);
    setPresenceState({});
    save("room", null);
    history.replaceState(null, "", location.pathname);
  };
  async function open(invite) {
    setBusy(true);
    setEntryError(null);
    const generation = ++epoch.current;
    try {
      if (!db)
        throw Error(
          "Shared rooms are temporarily unavailable. Please try again later.",
        );
      if (!navigator.onLine)
        throw Error("You are offline. Reconnect before joining.");
      actor.current = await signIn();
      setUserId(actor.current.id);
      const r = await rpc("open_room", { invite: invite || null });
      if (generation !== epoch.current) return;
      // YouTube's widget reads location.href; remove invite fragments before mounting it.
      history.replaceState(null, "", location.pathname);
      ref.current = null;
      accept(r, generation);
      save("room", { id: r.id, code: r.code, ownerId: actor.current.id });
      remember(r);
      setStatus("Connecting…");
      return true;
    } catch (e) {
      if (generation !== epoch.current) return false;
      const problem = roomEntryError(e);
      setEntryError({ ...problem, invite });
      if (problem.kind === "unavailable") {
        if (readSaved("room")?.code === invite) save("room", null);
        account?.refresh();
      }
      return false;
    } finally {
      if (generation === epoch.current) setBusy(false);
    }
  }
  function demo() {
    const generation = ++epoch.current;
    const saved = readSaved("demo");
    const state = normalizeRoomState(saved || initialState());
    // Pause restored demo playback until the listener chooses Play.
    state.playing = false;
    ref.current = null;
    accept(
      { id: "demo", code: "LOCAL-DEMO", members: [], state, version: 0 },
      generation,
    );
    setStatus("Local demo · this browser only");
    setPresence(1);
  }
  useEffect(() => {
    if (!db || !account.signedIn) return;
    function enter(navigation = false) {
      const invite = parseInvite(location.href);
      const saved = readSaved("room");
      if (invite) {
        if (ref.current && ref.current.code !== invite) reset();
        open(invite);
      } else if (location.hash.startsWith("#room=")) {
        if (ref.current) reset();
        setEntryError({
          kind: "unavailable",
          message:
            "This invitation is incomplete. Ask your friend to share the full room link.",
        });
      } else if (
        !navigation &&
        saved?.id &&
        (!saved.ownerId || saved.ownerId === account.user.id)
      ) {
        if (typeof saved.code === "string" && parseInvite(saved.code))
          open(saved.code);
        else {
          save("room", null);
          setEntryError({
            kind: "unavailable",
            message:
              "The saved room invitation is incomplete. Open it from Your rooms or ask for a new invitation.",
          });
        }
      }
    }
    const invitationChanged = () => enter(true);
    enter();
    window.addEventListener("hashchange", invitationChanged);
    return () => {
      epoch.current++;
      window.removeEventListener("hashchange", invitationChanged);
    };
  }, []);
  useEffect(() => {
    const channel = presenceChannel.current;
    if (!channel) return;
    const timer = setTimeout(() => {
      channel
        .track({
          name:
            String(name || "You")
              .trim()
              .slice(0, 30) || "You",
        })
        .catch(() => {});
    }, 300);
    return () => clearTimeout(timer);
  }, [name]);
  useEffect(() => {
    const on = () => setOnline(true),
      off = () => setOnline(false);
    window.addEventListener("online", on);
    window.addEventListener("offline", off);
    return () => {
      window.removeEventListener("online", on);
      window.removeEventListener("offline", off);
    };
  }, []);
  useEffect(() => {
    if (!room || room.id === "demo") return;
    let active = true,
      refreshing = false,
      subscribed = false;
    const generation = epoch.current,
      id = room.id;
    async function refresh() {
      if (!active || refreshing || !navigator.onLine) return;
      refreshing = true;
      try {
        const r = await readRoom(id);
        if (!active) return;
        accept(r, generation);
        setStatus(subscribed ? "Live room" : "Connected · recovery mode");
      } catch (e) {
        if (!active) return;
        if (e.code === "PGRST116") {
          forget(id);
          reset();
          setEntryError({
            kind: "unavailable",
            message:
              "This room expired or your seat was released. Create a room or ask for a new invitation.",
          });
          account?.refresh();
        } else if (roomEntryError(e).kind === "account") {
          reset();
          setEntryError({ ...roomEntryError(e), invite: room.code });
        } else setStatus("Reconnecting…");
      } finally {
        refreshing = false;
      }
    }
    const channel = db
      .channel(`room:${id}`, {
        config: {
          private: true,
          postgres_changes_options: { wait: true, timeout: 15000 },
          presence: { key: actor.current?.id || crypto.randomUUID() },
        },
      })
      .on(
        "postgres_changes",
        {
          event: "UPDATE",
          schema: "public",
          table: "rooms",
          filter: `id=eq.${id}`,
        },
        (e) => {
          if (active) {
            try {
              accept(e.new, generation);
            } catch {
              setStatus("Reconnecting…");
              refresh();
            }
          }
        },
      )
      .on("presence", { event: "sync" }, () => {
        if (active) setPresenceState(channel.presenceState());
      })
      .subscribe(async (s) => {
        if (!active) return;
        subscribed = s === "SUBSCRIBED";
        setStatus(subscribed ? "Live room" : "Reconnecting…");
        if (subscribed) {
          presenceChannel.current = channel;
          await channel
            .track({
              name:
                String(currentName.current || "You")
                  .trim()
                  .slice(0, 30) || "You",
            })
            .catch(() => {});
          refresh();
        }
      });
    async function clock() {
      try {
        const n = await measureClock();
        if (active) setOffset(n);
      } catch {}
    }
    const visible = () => {
      if (!document.hidden) {
        refresh();
        clock();
      }
    };
    const timer = setInterval(() => {
      if (!document.hidden) refresh();
    }, 15000);
    const clockTimer = setInterval(clock, 120000);
    document.addEventListener("visibilitychange", visible);
    window.addEventListener("online", visible);
    clock();
    refresh();
    return () => {
      active = false;
      clearInterval(timer);
      clearInterval(clockTimer);
      document.removeEventListener("visibilitychange", visible);
      window.removeEventListener("online", visible);
      if (presenceChannel.current === channel) presenceChannel.current = null;
      setPresenceState({});
      db.removeChannel(channel);
    };
  }, [room?.id]);
  function dispatch(action) {
    const id = ref.current?.id,
      generation = epoch.current,
      commandId = crypto.randomUUID();
    const job = chain.current.then(async () => {
      if (generation !== epoch.current || !id || ref.current?.id !== id)
        return false;
      if (id === "demo") {
        const state = reduce(ref.current.state, action);
        if (!save("demo", state))
          notice.current(
            "Browser storage is unavailable. The demo will not survive a reload.",
          );
        accept(
          { ...ref.current, state, version: ref.current.version + 1 },
          generation,
        );
        return true;
      }
      if (!navigator.onLine)
        throw Error(
          "You are offline. Reconnect and try again; commands are not queued offline.",
        );
      // Retry ambiguous network failures with the same ID; the server deduplicates.
      for (let attempt = 0; attempt < 2; attempt++) {
        try {
          const r = await rpc("room_action", {
            room_id: id,
            command_id: commandId,
            action,
          });
          accept(r, generation);
          return true;
        } catch (e) {
          if (attempt || e.code || !navigator.onLine) throw e;
        }
      }
    });
    chain.current = job.catch((e) => {
      notice.current(e.message || "The change could not be saved. Try again.");
      return false;
    });
    return chain.current;
  }
  async function leave(release = false) {
    if (release && ref.current?.id !== "demo") {
      setBusy(true);
      try {
        await rpc("leave_room", { room_id: ref.current.id });
        account?.refresh();
        forget(ref.current.id);
        reset();
      } catch (e) {
        notice.current(e.message);
      } finally {
        setBusy(false);
      }
    } else {
      if (ref.current && ref.current.id !== "demo") remember(ref.current);
      const saved =
        ref.current?.id !== "demo"
          ? {
              id: ref.current?.id,
              code: ref.current?.code,
              ownerId: actor.current?.id,
            }
          : null;
      reset();
      if (saved?.id) save("room", saved);
    }
  }
  const people = roomPeople(
    room?.members || [],
    online ? presenceState : {},
    userId,
    name,
  );
  function dismissEntryError() {
    setEntryError(null);
    history.replaceState(null, "", location.pathname);
  }
  return {
    entryError,
    dismissEntryError,
    people,
    recentRooms,
    userId,
    rename,
    forget,
    room,
    state: room?.state || initialState(),
    busy,
    status: online ? status : "Offline · reconnect to sync",
    online,
    offset: room?.id === "demo" ? 0 : offset,
    presence:
      room?.id === "demo"
        ? presence
        : people.filter((person) => person.online).length,
    open,
    demo,
    dispatch,
    leave,
  };
}
