import glanty_mcp/wire
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn a_post_accepts_both_shapes_a_server_may_answer_with_test() {
  let request = wire.post("https://example.com/mcp/", [], None, "{}")
  assert request.method == "POST"
  assert request.url == "https://example.com/mcp/"
  assert header(request, "content-type") == "application/json"
  // A Streamable HTTP server chooses between a single JSON object and an SSE
  // stream, so both have to be acceptable or it answers 406.
  let accept = header(request, "accept")
  assert string.contains(accept, "application/json")
  assert string.contains(accept, "text/event-stream")
}

pub fn a_post_carries_the_configured_headers_test() {
  let request =
    wire.post(
      "https://example.com/mcp/",
      [#("Authorization", "Bearer t0ken")],
      None,
      "{}",
    )
  assert header(request, "Authorization") == "Bearer t0ken"
}

pub fn frame_of_reads_a_frame_out_of_an_event_stream_test() {
  // The same request may be answered either way, so the caller must not have
  // to know which shape came back.
  let frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}"
  assert wire.frame_of(response(
      200,
      [#("content-type", "text/event-stream")],
      "event: message\ndata: " <> frame <> "\n\n",
    ))
    == Ok(frame)
  // Recognised from the body too, for a server that does not set the type.
  assert wire.frame_of(response(200, [], "data: " <> frame <> "\n\n"))
    == Ok(frame)
  // And with CRLF line endings.
  assert wire.frame_of(response(
      200,
      [#("content-type", "text/event-stream")],
      "event: message\r\ndata: " <> frame <> "\r\n\r\n",
    ))
    == Ok(frame)
}

pub fn frame_of_takes_the_last_event_of_a_stream_test() {
  // A server may send progress notifications before the reply; the frame that
  // answers the request is the last one.
  let assert Ok(frame) =
    wire.frame_of(response(
      200,
      [#("content-type", "text/event-stream")],
      "data: {\"method\":\"notifications/progress\"}\n\ndata: {\"id\":1,\"result\":{}}\n\n",
    ))
  assert frame == "{\"id\":1,\"result\":{}}"
}

pub fn frame_of_reports_a_status_outside_2xx_test() {
  let assert Error(reason) =
    wire.frame_of(response(401, [], "{\"error\":\"unauthorized\"}"))
  assert string.contains(reason, "401")
  assert string.contains(reason, "unauthorized")
  let assert Error(reason) = wire.frame_of(response(500, [], ""))
  assert string.contains(reason, "500")
}

pub fn headers_survive_the_round_trip_through_the_transport_test() {
  // The transports hand headers across the FFI as text, so what goes out has
  // to come back as the same pairs.
  let request =
    wire.post(
      "https://example.com/mcp/",
      [#("Authorization", "Bearer t0ken")],
      Some("s-1"),
      "{}",
    )
  let read = wire.headers_of(wire.header_lines(request))
  assert list.key_find(read, "content-type") == Ok("application/json")
  assert list.key_find(read, wire.session_header) == Ok("s-1")
  assert list.key_find(read, "authorization") == Ok("Bearer t0ken")
}

fn response(
  status: Int,
  headers: List(#(String, String)),
  body: String,
) -> wire.Response {
  wire.Response(status: status, headers: headers, body: body)
}

fn header(request: wire.Request, name: String) -> String {
  case list.key_find(request.headers, name) {
    Ok(value) -> value
    Error(Nil) -> ""
  }
}
