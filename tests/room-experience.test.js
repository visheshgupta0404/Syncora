import test from "node:test";
import assert from "node:assert/strict";
import {
  roomEntryError,
  roomPanel,
  roomPeople,
} from "../src/lib/roomExperience.js";

test("room recovery distinguishes full and expired rooms from expired sign-in", () => {
  assert.equal(
    roomEntryError(Error("Room not found or expired")).kind,
    "unavailable",
  );
  assert.equal(roomEntryError({ code: "PGRST116" }).kind, "unavailable");
  assert.equal(
    roomEntryError(Error("This room is full (maximum 6 people)")).kind,
    "full",
  );
  assert.equal(roomEntryError(Error("JWT expired")).kind, "account");
  assert.equal(roomEntryError({ status: 401 }).kind, "account");
  assert.equal(roomEntryError(Error("Failed to fetch")).kind, "retry");
  assert.match(roomEntryError(null).message, /try again/);
});

test("saved panels reject obsolete or malformed values", () => {
  for (const panel of ["search", "queue", "chat"])
    assert.equal(roomPanel(panel), panel);
  for (const panel of [null, {}, "settings", "__proto__"])
    assert.equal(roomPanel(panel), "search");
});

test("people list follows server membership and hosting order, deduplicating tabs", () => {
  const people = roomPeople(
    ["host", "me", "away"],
    {
      host: [{ name: "Old name" }, { name: " Friend " }],
      me: [{ name: "Other tab" }, { name: null }],
      outsider: [{ name: "Imposter", host: true }],
    },
    "me",
    "My nickname",
  );
  assert.equal(people.length, 3);
  assert.deepEqual(people[0], {
    id: "host",
    name: "Friend",
    online: true,
    host: true,
    self: false,
  });
  assert.equal(people[1].name, "My nickname");
  assert.equal(people[1].self, true);
  assert.equal(people[2].online, false);
  assert.equal(people.filter((person) => person.online).length, 2);
  assert.equal(roomPeople(["me", "host"], {}, "me", "")[0].host, true);
  assert.equal(
    roomPeople(["unknown"], { unknown: "bad data" }, "me", "You")[0].name,
    "Member 1",
  );
});
