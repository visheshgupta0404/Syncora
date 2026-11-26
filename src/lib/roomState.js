import { initialState, videoId } from "./model.js";

function validTrack(item) {
  return (
    item &&
    typeof item.key === "string" &&
    item.key.length > 0 &&
    typeof item.id === "string" &&
    videoId(item.id) === item.id &&
    typeof item.title === "string"
  );
}

// Older rooms and saved demos may predate fields added to the room UI.
// Normalize a copy for display without rewriting the stored room.
export function normalizeRoomState(value) {
  const state = value && typeof value === "object" ? value : {};
  return {
    ...initialState(),
    ...state,
    queue: Array.isArray(state.queue) ? state.queue.filter(validTrack) : [],
    messages: Array.isArray(state.messages)
      ? state.messages.filter(
          (message) =>
            message &&
            typeof message.id === "string" &&
            typeof message.name === "string" &&
            typeof message.text === "string",
        )
      : [],
    current: validTrack(state.current) ? state.current : null,
    playing: state.playing === true,
    position:
      Number.isFinite(state.position) && state.position >= 0
        ? state.position
        : 0,
    at: Number.isFinite(state.at) ? state.at : 0,
    hostOnly: state.hostOnly === true,
    // Missing version must not advertise unsupported server controls.
    controlsVersion: state.controlsVersion === 1 ? 1 : 0,
  };
}

export function normalizeRoom(room) {
  if (!room || typeof room.id !== "string" || !Array.isArray(room.members))
    throw Error(
      "This room could not be loaded. Return to the lobby and try again.",
    );
  return { ...room, state: normalizeRoomState(room.state) };
}
