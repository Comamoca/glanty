//// The join between the HTTP transport and `wire`, without a network.
////
//// `receive` is the half that matters and is hard to see otherwise: a session
//// a server assigns has to be picked up and sent back on every later request,
//// and the frame has to be found whichever of the two shapes the server used.

import glanty_mcp/http
import glanty_mcp/wire
import gleam/list

pub fn a_session_the_server_assigns_is_sent_back_test() {
  let session = http.new_session()
  assert http.session_id(session) == ""
  assert header(http.request(session, url, [], "{}"), wire.session_header) == ""

  let assert Ok(_) =
    http.receive(
      session,
      wire.Response(
        status: 200,
        headers: [#("Mcp-Session-Id", "s-1")],
        body: "{\"id\":1,\"result\":{}}",
      ),
    )

  assert http.session_id(session) == "s-1"
  // Every later request carries it, which is what keeps the server from
  // treating the next call as a new session.
  assert header(http.request(session, url, [], "{}"), wire.session_header)
    == "s-1"
}

pub fn a_response_without_a_session_leaves_the_one_we_have_test() {
  let session = http.new_session()
  let assert Ok(_) =
    http.receive(session, answered([#("Mcp-Session-Id", "s-1")]))
  let assert Ok(_) = http.receive(session, answered([]))
  assert http.session_id(session) == "s-1"
}

pub fn receive_reads_a_frame_from_either_shape_test() {
  let session = http.new_session()
  let frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}"
  assert http.receive(
      session,
      wire.Response(
        status: 200,
        headers: [#("content-type", "application/json")],
        body: frame,
      ),
    )
    == Ok(frame)
  assert http.receive(
      session,
      wire.Response(
        status: 200,
        headers: [#("content-type", "text/event-stream")],
        body: "data: " <> frame <> "\n\n",
      ),
    )
    == Ok(frame)
}

pub fn receive_reports_a_response_with_no_frame_test() {
  let session = http.new_session()
  let assert Error(_) =
    http.receive(session, wire.Response(status: 401, headers: [], body: ""))
  let assert Error(_) =
    http.receive(session, wire.Response(status: 200, headers: [], body: ""))
}

const url = "https://example.com/mcp/"

fn answered(headers: List(#(String, String))) -> wire.Response {
  wire.Response(
    status: 200,
    headers: headers,
    body: "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
  )
}

fn header(request: wire.Request, name: String) -> String {
  case list.key_find(request.headers, name) {
    Ok(value) -> value
    Error(Nil) -> ""
  }
}
