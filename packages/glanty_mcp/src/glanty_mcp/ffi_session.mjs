// A one-slot mutable cell, for the session id a Streamable HTTP server assigns.
// The Erlang half is glanty_mcp_session_ffi.erl.

export function newCell() {
  return { value: "" };
}

export function get(cell) {
  return cell.value;
}

export function set(cell, value) {
  cell.value = value;
  return undefined;
}
