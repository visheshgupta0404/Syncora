export function roomEntryError(error) {
  const message = String(error?.message || "");
  if (
    /sign in|session|jwt|refresh token/i.test(message) ||
    [401, 403].includes(error?.status)
  )
    return {
      kind: "account",
      message:
        "Your sign-in session needs refreshing. Sign in with Google again to continue.",
    };
  if (
    /not found|expired|invalid room code|PGRST116/i.test(message) ||
    error?.code === "PGRST116"
  )
    return {
      kind: "unavailable",
      message:
        "This room has expired or its invitation is no longer valid. Ask your friend for a new invitation, or create a room.",
    };
  if (/room is full/i.test(message))
    return {
      kind: "full",
      message:
        "This room has all six seats taken. Ask someone to release their seat, then try again.",
    };
  return {
    kind: "retry",
    message:
      message ||
      "The room could not connect. Check your connection and try again.",
  };
}

export function roomPanel(value) {
  return ["search", "queue", "chat"].includes(value) ? value : "search";
}

export function roomPeople(members, presence, userId, name) {
  return members.map((id, index) => {
    const entries = Array.isArray(presence[id]) ? presence[id] : [];
    const entry = [...entries]
      .reverse()
      .find((item) => typeof item?.name === "string" && item.name.trim());
    return {
      id,
      name:
        id === userId
          ? String(name || "You")
              .trim()
              .slice(0, 30) || "You"
          : entry?.name.trim().slice(0, 30) || `Member ${index + 1}`,
      online: entries.length > 0,
      host: index === 0,
      self: id === userId,
    };
  });
}
