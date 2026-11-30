//// The Streamable HTTP transport. Works on both targets.
////
//// This is the only module here that performs IO, and it performs none that is
//// new: Erlang sends with `httpc` and Node with `fetch` on a worker thread,
//// which is the arrangement `glanty_llm/host` already settled. What it adds is
//// the response headers, because a Streamable HTTP server assigns the session
//// id in one, and that id has to go back on every later request.
////
//// The session is held in a mutable cell rather than threaded through the
//// caller: `client.Transport` is `fn(String) -> Result(String, String)`, and a
//// session that a server may assign at any point is exactly the kind of state
//// a transport should keep to itself.

import glanty_mcp/wire
import gleam/option.{type Option, None, Some}

/// A connection's own state: the session id, once the server assigns one.
pub opaque type Session {
  Session(cell: Cell)
}

/// Open a transport to one HTTP endpoint.
///
/// `headers` are whatever the endpoint wants beyond the protocol's own, such as
/// an Authorization header.
pub fn transport(
  url: String,
  headers: List(#(String, String)),
) -> fn(String) -> Result(String, String) {
  let session = Session(cell: new_cell())
  fn(body) { send(session, url, headers, body) }
}

fn send(
  session: Session,
  url: String,
  headers: List(#(String, String)),
  body: String,
) -> Result(String, String) {
  let request = wire.post(url, headers, read(session), body)
  let #(status, header_lines, response_body) =
    send_raw(
      request.method,
      request.url,
      wire.header_lines(request),
      request.body,
    )
  case status {
    // Status 0 is the agreed marker for "no HTTP response happened at all".
    0 -> Error(response_body)
    _ -> {
      let response =
        wire.Response(
          status: status,
          headers: wire.headers_of(header_lines),
          body: response_body,
        )
      // A server may assign the session on any response, not only the first.
      case wire.session_of(response) {
        Some(id) -> write(session, id)
        None -> Nil
      }
      wire.frame_of(response)
    }
  }
}

fn read(session: Session) -> Option(String) {
  case get(session.cell) {
    "" -> None
    id -> Some(id)
  }
}

fn write(session: Session, id: String) -> Nil {
  set(session.cell, id)
}

/// A one-slot mutable cell. Erlang has no mutable record field and JavaScript
/// has no process dictionary, so the one cell each target does have is behind
/// an external: a process-dictionary entry on Erlang, a closed-over object on
/// JavaScript.
type Cell

@external(erlang, "glanty_mcp_session_ffi", "new_cell")
@external(javascript, "./ffi_session.mjs", "newCell")
fn new_cell() -> Cell

@external(erlang, "glanty_mcp_session_ffi", "get")
@external(javascript, "./ffi_session.mjs", "get")
fn get(cell: Cell) -> String

@external(erlang, "glanty_mcp_session_ffi", "set")
@external(javascript, "./ffi_session.mjs", "set")
fn set(cell: Cell, value: String) -> Nil

@external(erlang, "glanty_mcp_ffi", "send")
@external(javascript, "./ffi.mjs", "send")
fn send_raw(
  method: String,
  url: String,
  headers: String,
  body: String,
) -> #(Int, String, String)

/// Read a response the way `send` does, without sending anything.
///
/// Exported so the join between the transport and `wire` can be tested: the
/// session is picked up from the headers and the frame from the body, whichever
/// of the two shapes the server used.
pub fn receive(
  session: Session,
  response: wire.Response,
) -> Result(String, String) {
  case wire.session_of(response) {
    Some(id) -> write(session, id)
    None -> Nil
  }
  wire.frame_of(response)
}

/// A session with nothing assigned yet, for a caller testing `receive`.
pub fn new_session() -> Session {
  Session(cell: new_cell())
}

/// The session id currently held, or `""` when none was assigned.
pub fn session_id(session: Session) -> String {
  get(session.cell)
}

/// Build the request one frame would be sent as. Pure, and exported so a
/// caller can check what goes out without a server.
pub fn request(
  session: Session,
  url: String,
  headers: List(#(String, String)),
  body: String,
) -> wire.Request {
  wire.post(url, headers, read(session), body)
}
