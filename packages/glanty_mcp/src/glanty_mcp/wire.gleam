//// The pure half of the Streamable HTTP transport.
////
//// A transport moves bytes; everything else about HTTP MCP is decided here and
//// tested without a network: which headers go out, where the session id comes
//// from and goes back, and how one JSON-RPC frame is recovered from a body that
//// may be plain JSON or an SSE stream.

import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// A request that has not been sent.
pub type Request {
  Request(
    method: String,
    url: String,
    headers: List(#(String, String)),
    body: String,
  )
}

/// What a transport got back. `headers` is needed as well as the body: the
/// session id arrives in one.
pub type Response {
  Response(status: Int, headers: List(#(String, String)), body: String)
}

/// The header a server assigns a session under, and expects back on every
/// later request.
pub const session_header = "mcp-session-id"

/// Build the request for one frame.
///
/// `Accept` lists both media types because a Streamable HTTP server may answer
/// either with a single JSON object or with an SSE stream, and it chooses.
/// `session` is sent once the server has assigned one.
pub fn post(
  url: String,
  configured: List(#(String, String)),
  session: Option(String),
  body: String,
) -> Request {
  Request(
    method: "POST",
    url: url,
    headers: list.flatten([
      [
        #("content-type", "application/json"),
        #("accept", "application/json, text/event-stream"),
      ],
      case session {
        Some(id) -> [#(session_header, id)]
        None -> []
      },
      configured,
    ]),
    body: body,
  )
}

/// The session id a response assigned, if it assigned one.
pub fn session_of(response: Response) -> Option(String) {
  case
    list.find(response.headers, fn(header) {
      string.lowercase(header.0) == session_header
    })
  {
    Ok(#(_, "")) -> None
    Ok(#(_, id)) -> Some(id)
    Error(Nil) -> None
  }
}

/// The JSON-RPC frame in a response body, or why there is none.
///
/// A Streamable HTTP server answers a request either with the frame as the
/// whole body or with an SSE stream carrying it in a `data:` field. The caller
/// should not have to know which, so both are read here.
pub fn frame_of(response: Response) -> Result(String, String) {
  use <- bool.guard(
    when: response.status < 200 || response.status >= 300,
    return: Error(status_line(response)),
  )
  case string.trim(response.body) {
    "" ->
      Error(
        "the server answered "
        <> int.to_string(response.status)
        <> " with an empty body",
      )
    body ->
      case is_event_stream(response) || string.starts_with(body, "data:") {
        True -> data_field(body)
        False -> Ok(body)
      }
  }
}

/// The last `data:` field of an SSE body.
///
/// A reply to one request carries one frame; when a server sends several
/// events, the frame is in the last one, and any earlier event is a progress
/// notification this client does not act on.
fn data_field(body: String) -> Result(String, String) {
  let fields =
    body
    |> string.replace("\r\n", "\n")
    |> string.split("\n")
    |> list.filter_map(fn(line) {
      case string.starts_with(line, "data:") {
        True ->
          case string.trim(string.drop_start(line, 5)) {
            "" -> Error(Nil)
            data -> Ok(data)
          }
        False -> Error(Nil)
      }
    })
  case list.last(fields) {
    Ok(frame) -> Ok(frame)
    Error(Nil) -> Error("an event stream carried no data field")
  }
}

fn is_event_stream(response: Response) -> Bool {
  list.any(response.headers, fn(header) {
    string.lowercase(header.0) == "content-type"
    && string.contains(string.lowercase(header.1), "text/event-stream")
  })
}

fn status_line(response: Response) -> String {
  let body = string.trim(response.body)
  case body {
    "" -> "http " <> int.to_string(response.status)
    _ -> "http " <> int.to_string(response.status) <> ": " <> clip(body)
  }
}

fn clip(text: String) -> String {
  use <- bool.guard(when: string.length(text) <= 300, return: text)
  string.slice(text, 0, 300) <> "..."
}

/// The headers as one `name: value` per line.
///
/// The shape the bundled transports hand to their FFI: it keeps a Gleam list
/// from having to cross the boundary, as `glanty_llm` does for the same reason.
pub fn header_lines(request: Request) -> String {
  request.headers
  |> list.map(fn(header) { header.0 <> ": " <> header.1 })
  |> string.join("\n")
}

/// Read back what a transport renders as `name: value` per line.
pub fn headers_of(lines: String) -> List(#(String, String)) {
  lines
  |> string.replace("\r\n", "\n")
  |> string.split("\n")
  |> list.filter_map(fn(line) {
    case string.split_once(line, ":") {
      Ok(#(name, value)) ->
        Ok(#(string.trim(string.lowercase(name)), string.trim(value)))
      Error(Nil) -> Error(Nil)
    }
  })
}
