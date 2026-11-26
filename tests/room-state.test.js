import test from "node:test";
import assert from "node:assert/strict";
import { normalizeRoom, normalizeRoomState } from "../src/lib/roomState.js";
import { initialState, reduce } from "../src/lib/model.js";

const track = { id: "dQw4w9WgXcQ", key: "track-1", title: "A saved video" };

test("older rooms get missing display fields without changing stored data", () => {
  const old = {
    queue: [track],
    current: track,
    playing: true,
    position: 14,
    at: 100,
  };
  const snapshot = structuredClone(old);
  const room = normalizeRoom({
    id: "past-room",
    members: ["listener"],
    state: old,
  });
  assert.deepEqual(room.state.messages, []);
  assert.equal(room.state.current, track);
  assert.equal(room.state.position, 14);
  assert.equal(room.state.controlsVersion, 0);
  assert.deepEqual(old, snapshot);
  const next = reduce(room.state, {
    type: "chat",
    payload: { id: "message", name: "You", text: "Back again" },
  });
  assert.equal(next.messages.length, 1);
});

test("incomplete arrays and invalid entries cannot crash queue and chat renders", () => {
  for (const value of [null, {}, { queue: null, messages: {} }]) {
    const state = normalizeRoomState(value);
    assert.deepEqual(state.queue, []);
    assert.deepEqual(state.messages, []);
    assert.equal(state.current, null);
  }
  const message = { id: "m", name: "You", text: "Hello", at: 123 };
  const state = normalizeRoomState({
    queue: [null, {}, track],
    messages: [null, {}, message],
    current: { title: {} },
    position: "14",
    at: NaN,
  });
  assert.deepEqual(state.queue, [track]);
  assert.deepEqual(state.messages, [message]);
  assert.equal(state.current, null);
  assert.equal(state.position, 0);
  assert.equal(state.at, 0);
});

test("current room fields and host restrictions survive normalization", () => {
  const state = {
    ...initialState(),
    queue: [track],
    current: track,
    hostOnly: true,
  };
  assert.deepEqual(normalizeRoomState(state), state);
  assert.throws(
    () => normalizeRoom({ id: "room", members: null }),
    /could not be loaded/,
  );
});
