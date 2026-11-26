export const quickReactions = ["❤️", "😂", "🔥", "👏", "🎶", "🥹"];
export function freshReactions(messages, seen, now = Date.now()) {
  return messages
    .filter(
      (message) =>
        !seen.has(message.id) &&
        quickReactions.includes(message.text) &&
        Number.isFinite(message.at) &&
        now - message.at >= -5000 &&
        now - message.at < 5000,
    )
    .slice(-6);
}
