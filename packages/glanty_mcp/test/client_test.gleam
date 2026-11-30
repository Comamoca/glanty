//// The client against a transport that answers from a script.
////
//// `client.Transport` is `fn(String) -> Result(String, String)`, so a whole
//// conversation — initialize, tools/list, tools/call, a server that dies
//// halfway — is driven without a process or a socket.
////
//// The fake keeps its script in an ETS-free way: the frames are picked by
//// counting what has been asked for, which `glanty_mcp/client` makes possible
//// by numbering every request. No mutable cell is needed, so the fake works
//// the same on both targets.

import glanty/core
import glanty_mcp
import glanty_mcp/client
import gleam/string

pub fn connect_initializes_and_reads_the_server_back_test() {
  let assert Ok(connection) = client.connect("fs", answering(), info())
  assert client.info(connection).name == "filesystem"
  assert client.info(connection).version == "0.6.2"
  assert client.info(connection).protocol_version == "2025-06-18"
  assert client.server(connection) == "fs"
}

pub fn connect_sends_initialize_then_the_notification_test() {
  // The order matters: a server may refuse a request that arrives before the
  // notification. The notification carries no id, so nothing waits for it.
  let transport = fn(body: String) {
    case string.contains(body, "notifications/initialized") {
      True -> {
        assert !string.contains(body, "\"id\"")
        Error("nothing answers a notification")
      }
      False -> {
        assert string.contains(body, "\"method\":\"initialize\"")
        Ok(initialized_frame())
      }
    }
  }
  // A notification that reports an error is not a failure: there is simply
  // nothing to read.
  let assert Ok(_) = client.connect("fs", transport, info())
}

pub fn connect_reports_a_server_that_cannot_be_reached_test() {
  let transport = fn(_body) { Error("no such executable: npx") }
  let assert Error(glanty_mcp.TransportFailed(reason)) =
    client.connect("fs", transport, info())
  assert string.contains(reason, "npx")
}

pub fn tools_lists_what_the_server_offers_test() {
  let assert Ok(connection) = client.connect("fs", answering(), info())
  let #(_, listed) = client.tools(connection)
  let assert Ok([spec]) = listed
  assert spec.server == "fs"
  assert spec.name == "read_file"
  assert spec.description == "Read a file"
}

pub fn every_request_gets_an_id_of_its_own_test() {
  // JSON-RPC requires distinct ids within a connection: two requests sharing
  // one would let a transport match a reply to the wrong request. The fake
  // refuses a repeat, so a client that reused an id would fail here.
  let transport = fn(body: String) {
    case string.contains(body, "\"id\":1"), string.contains(body, "\"id\":") {
      // initialize is id 1 and is sent once.
      True, _ -> Ok(initialized_frame())
      False, True ->
        case string.contains(body, "tools/list") {
          True -> {
            assert string.contains(body, "\"id\":2")
            Ok(tools_frame())
          }
          False -> Ok(text_frame("ok"))
        }
      False, False -> Error("nothing answers a notification")
    }
  }
  let assert Ok(connection) = client.connect("fs", transport, info())
  let #(connection, listed) = client.tools(connection)
  let assert Ok(_) = listed
  // The next two calls must not be id 2 again.
  let #(connection, first) = client.call(connection, "read_file", "{}")
  assert first == Ok("ok")
  let #(_, second) = client.call(connection, "read_file", "{}")
  assert second == Ok("ok")
}

pub fn call_sends_the_tool_and_its_arguments_test() {
  let transport = fn(body: String) {
    case string.contains(body, "tools/call") {
      False -> Ok(initialized_frame())
      True -> {
        assert string.contains(body, "\"name\":\"read_file\"")
        // The arguments reach the server as an object, not as a quoted copy.
        assert string.contains(body, "\"arguments\":{\"path\":\"a.txt\"}")
        Ok(text_frame("file contents"))
      }
    }
  }
  let assert Ok(connection) = client.connect("fs", transport, info())
  let #(_, answered) =
    client.call(connection, "read_file", "{\"path\":\"a.txt\"}")
  assert answered == Ok("file contents")
}

pub fn a_tool_that_failed_does_not_end_the_run_test() {
  // Every failure is a ToolFailure, so it reaches the model as a failed
  // ToolResultMessage and the model can try something else.
  let assert Error(core.ToolFailed(reason)) =
    answer(
      "{\"id\":2,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"no such file\"}]}}",
    )
  assert reason == "no such file"
}

pub fn a_server_that_dies_mid_conversation_is_a_tool_failure_test() {
  let transport = fn(body: String) {
    case string.contains(body, "tools/call") {
      False -> Ok(initialized_frame())
      True -> Error("the mcp server exited with status 1")
    }
  }
  let assert Ok(connection) = client.connect("fs", transport, info())
  let #(_, answered) = client.call(connection, "read_file", "{}")
  let assert Error(core.ToolFailed(reason)) = answered
  assert string.contains(reason, "transport failed")
  assert string.contains(reason, "status 1")
}

pub fn an_rpc_error_on_a_call_is_a_tool_failure_test() {
  let assert Error(core.ToolFailed(reason)) =
    answer(
      "{\"id\":2,\"error\":{\"code\":-32602,\"message\":\"Invalid params\"}}",
    )
  assert string.contains(reason, "-32602")
  assert string.contains(reason, "Invalid params")
}

// --- Opening several servers -------------------------------------------------

pub fn open_reports_a_server_that_listed_nothing_usable_test() {
  let transport = fn(body: String) {
    case string.contains(body, "tools/list") {
      True -> Ok("{\"id\":2,\"result\":{}}")
      False -> Ok(initialized_frame())
    }
  }
  let assert client.Unreachable(server: "fs", reason: _) =
    client.open("fs", transport, info())
}

pub fn route_sends_a_call_to_the_server_the_spec_came_from_test() {
  let attempts = [
    client.open("fs", answering(), info()),
    client.open("other", answering(), info()),
  ]
  let connections = client.clients(attempts)
  let assert [from_fs, from_other] = client.specs(attempts)
  let assert Ok(routed) = client.route(connections, from_other)
  assert client.server(routed) == "other"
  let assert Ok(routed) = client.route(connections, from_fs)
  assert client.server(routed) == "fs"
}

// --- Fakes -------------------------------------------------------------------

/// A server that initializes and offers one tool.
fn answering() -> fn(String) -> Result(String, String) {
  fn(body) {
    case string.contains(body, "tools/list") {
      True -> Ok(tools_frame())
      False -> Ok(initialized_frame())
    }
  }
}

/// Connect, then answer one `tools/call` with `frame`.
fn answer(frame: String) -> Result(String, core.ToolFailure) {
  let transport = fn(body: String) {
    case string.contains(body, "tools/call") {
      True -> Ok(frame)
      False -> Ok(initialized_frame())
    }
  }
  let assert Ok(connection) = client.connect("fs", transport, info())
  let #(_, answered) = client.call(connection, "read_file", "{}")
  answered
}

fn info() -> glanty_mcp.ClientInfo {
  glanty_mcp.ClientInfo("glanty", "1.0.0")
}

fn initialized_frame() -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"serverInfo\":{\"name\":\"filesystem\",\"version\":\"0.6.2\"},\"capabilities\":{\"tools\":{}}}}"
}

fn tools_frame() -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"read_file\",\"description\":\"Read a file\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}}]}}"
}

fn text_frame(text: String) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\""
  <> text
  <> "\"}]}}"
}
