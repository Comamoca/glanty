//// The stdio transport: a child process spoken to over its pipes.
////
//// Erlang only, and deliberately. A port is linked to the VM, so a server
//// cannot outlive the program that started it, and one process can own the
//// pipes and read a frame per line. Node has neither: `spawnSync` cannot hold a
//// conversation, and keeping a long lived child behind `Atomics.wait` would
//// mean a worker that owns child processes and a protocol for killing them —
//// much more machinery for a target whose agent runs on Erlang anyway.
////
//// `glanty_otp` declares `target = "erlang"` for the same reason. A JavaScript
//// caller that needs MCP uses `glanty_mcp/http`, which works on both targets.
////
//// The two functions that decide something rather than perform it —
//// `is_notification` and `servers` — are visible on both targets, so they are
//// tested without a process.

import glanty_mcp/config
import gleam/list
import gleam/string

/// How long one call may take before the server is considered gone.
pub const timeout_ms = 30_000

@target(erlang)
/// A running server. Opaque: the port stays behind its owning process.
pub type Server

@target(erlang)
/// Start a server and return a transport that talks to it.
///
/// The process is started once and kept; each call writes one frame and reads
/// the frame that answers it. A server that writes a log line to stdout, which
/// many do, does not break the conversation: only a JSON object is taken as a
/// frame.
pub fn transport(
  settings: config.Transport,
) -> Result(fn(String) -> Result(String, String), String) {
  case settings {
    config.Http(..) ->
      Error(
        "this transport starts a process; an http server needs glanty_mcp/http",
      )
    config.Stdio(command:, arguments:, env:) ->
      case start_server(command, arguments, env) {
        Error(reason) -> Error(reason)
        Ok(server) -> Ok(fn(body) { send(server, body) })
      }
  }
}

@target(erlang)
/// Send one frame and read the frame that answers it.
///
/// A notification carries no id and nothing comes back for one, so it is
/// written with no wait at all rather than waiting out the timeout.
pub fn send(server: Server, body: String) -> Result(String, String) {
  let wait = case is_notification(body) {
    True -> 0
    False -> timeout_ms
  }
  case call_server(server, body, wait) {
    #(0, reason) -> Error(reason)
    #(_, frame) -> Ok(frame)
  }
}

@target(erlang)
/// Stop a server. Its port closes with the process that owns it, so this is
/// only needed to stop one early.
pub fn stop(server: Server) -> Nil {
  stop_server(server)
}

/// Whether a frame is a notification, which is a request without an id.
///
/// Read from the text rather than by parsing: this is the one decision the
/// transport makes about a frame, and `glanty_mcp` builds notifications without
/// an id precisely so it can be seen from the outside. Getting it wrong would
/// hang a call on a frame that is never answered, so it is tested directly.
pub fn is_notification(body: String) -> Bool {
  !string.contains(body, "\"id\"")
}

/// Everything configured as stdio, in the order the configuration settled.
pub fn servers(configured: List(config.Server)) -> List(config.Server) {
  list.filter(configured, fn(server) {
    case server.transport {
      config.Stdio(..) -> True
      config.Http(..) -> False
    }
  })
}

@target(erlang)
@external(erlang, "glanty_mcp_ffi", "start_server")
fn start_server(
  command: String,
  arguments: List(String),
  env: List(#(String, String)),
) -> Result(Server, String)

@target(erlang)
@external(erlang, "glanty_mcp_ffi", "call_server")
fn call_server(server: Server, body: String, timeout: Int) -> #(Int, String)

@target(erlang)
@external(erlang, "glanty_mcp_ffi", "stop_server")
fn stop_server(server: Server) -> Nil
