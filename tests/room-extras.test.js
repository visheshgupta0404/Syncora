import test from "node:test";
import assert from "node:assert/strict";
import { freshReactions } from "../src/lib/roomExtras.js";

test("quick reactions ignore replayed, stale, malformed and non-reaction messages", () => {
  const messages = [
    { id: "old", text: "❤️", at: 9900 },
    { id: "new", text: "🔥", at: 9950 },
    { id: "stale", text: "😂", at: 1000 },
    { id: "bad-time", text: "👏", at: "wrong" },
    { id: "future", text: "🎶", at: 30000 },
    { id: "chat", text: "Hello", at: 9999 },
  ];
  assert.deepEqual(
    freshReactions(messages, new Set(["old"]), 10000).map((item) => item.id),
    ["new"],
  );
  assert.equal(
    freshReactions(
      Array.from({ length: 20 }, (_, id) => ({ id, text: "🔥", at: 9999 })),
      new Set(),
      10000,
    ).length,
    6,
  );
});
