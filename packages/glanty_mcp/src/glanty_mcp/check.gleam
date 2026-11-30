//// A live check against a real MCP server, for running by hand.
////
//// The test suite covers the protocol without a server, which is the point of
//// the sans-IO split. What it cannot cover is whether a real server answers:
//// that the process starts, that a frame per line survives a server that also
//// logs to stdout, and that `tools/call` comes back. This module is that
//// check, kept out of the suite because it starts a process and needs the
//// network.
////
//// ```sh
//// cd packages/glanty_mcp
//// gleam run -m glanty_mcp/check -- npx -y @modelcontextprotocol/server-filesystem .
//// gleam run -m glanty_mcp/check -- http://127.0.0.1:8731/mcp
//// ```

@target(erlang)
import glanty/core
@target(erlang)
import glanty_mcp
@target(erlang)
import glanty_mcp/client
@target(erlang)
import glanty_mcp/config
@target(erlang)
import glanty_mcp/http
@target(erlang)
import glanty_mcp/stdio
@target(erlang)
import glanty_mcp/tools
@target(erlang)
import gleam/bool
@target(erlang)
import gleam/int
@target(erlang)
import gleam/io
@target(erlang)
import gleam/list
@target(erlang)
import gleam/string

@target(erlang)
pub fn main() -> Nil {
  case arguments() {
    [] ->
      io.println(
        "usage: gleam run -m glanty_mcp/check -- <command> [arguments...] | <url>",
      )
    // A single argument that looks like a url is an HTTP server; anything else
    // is a command to start.
    [only] ->
      case string.starts_with(only, "http") {
        True -> check(config.Http(url: only, headers: []))
        False -> check(config.Stdio(command: only, arguments: [], env: []))
      }
    [command, ..rest] ->
      check(config.Stdio(command: command, arguments: rest, env: []))
  }
}

@target(erlang)
fn check(settings: config.Transport) -> Nil {
  io.println("connecting...")
  case transport(settings) {
    Error(reason) -> io.println("could not reach it: " <> reason)
    Ok(transport) -> converse(transport)
  }
}

@target(erlang)
fn transport(
  settings: config.Transport,
) -> Result(fn(String) -> Result(String, String), String) {
  case settings {
    config.Http(url:, headers:) -> Ok(http.transport(url, headers))
    config.Stdio(..) -> stdio.transport(settings)
  }
}

@target(erlang)
fn converse(transport: fn(String) -> Result(String, String)) -> Nil {
  case
    client.open("check", transport, glanty_mcp.ClientInfo("glanty", "1.0.0"))
  {
    client.Unreachable(reason:, ..) -> io.println("unreachable: " <> reason)
    client.Connected(client: connection, specs:) -> {
      io.println("connected to " <> client.describe(connection))
      io.println(
        int.to_string(list.length(specs)) <> " tools, declared to a model as:",
      )
      list.each(tools.definitions(specs), fn(definition) {
        io.println("  " <> definition.name)
      })
      call_one(connection, specs)
    }
  }
}

@target(erlang)
fn call_one(
  connection: client.Client,
  specs: List(glanty_mcp.ToolSpec),
) -> Nil {
  // A tool whose schema requires nothing, so the check needs to know nothing
  // about the server. Failing that, a listing tool given a path.
  let #(name, arguments) = case list.find(specs, takes_nothing) {
    Ok(spec) -> #(spec.name, "{}")
    Error(Nil) ->
      case list.find(specs, fn(spec) { string.contains(spec.name, "list") }) {
        Ok(spec) -> #(spec.name, "{\"path\":\".\"}")
        Error(Nil) -> #("", "")
      }
  }
  case name {
    "" -> io.println("no tool to try; the connection itself is up")
    name -> {
      io.println("calling " <> name <> " with " <> arguments <> "...")
      let #(_, answered) = client.call(connection, name, arguments)
      case answered {
        Ok(content) -> io.println("it answered: " <> clip(content))
        // A refusal is a round trip too: the server read the frame and replied,
        // which is what this check is looking for.
        Error(failure) ->
          io.println(
            "it refused, which is still a round trip: " <> why(failure),
          )
      }
    }
  }
}

@target(erlang)
/// A tool whose schema requires nothing of the caller.
fn takes_nothing(spec: glanty_mcp.ToolSpec) -> Bool {
  !string.contains(spec.parameters, "\"required\"")
  || string.contains(spec.parameters, "\"required\":[]")
}

@target(erlang)
fn why(failure: core.ToolFailure) -> String {
  case failure {
    core.InvalidArguments(reason:) -> "invalid arguments: " <> reason
    core.ToolFailed(reason:) -> reason
  }
}

@target(erlang)
fn clip(text: String) -> String {
  use <- bool.guard(when: string.length(text) <= 300, return: text)
  string.slice(text, 0, 300) <> "..."
}

@target(erlang)
@external(erlang, "glanty_mcp_ffi", "arguments")
fn arguments() -> List(String)
