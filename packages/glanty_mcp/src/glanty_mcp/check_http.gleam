//// The same live check as `glanty_mcp/check`, for HTTP only, on both targets.
////
//// It exists because `glanty_mcp/check` can start a process and is therefore
//// Erlang only, while the HTTP transport works on both. The JavaScript side of
//// that claim is worth being able to run:
////
//// ```sh
//// cd packages/glanty_mcp
//// gleam run --target javascript -m glanty_mcp/check_http -- http://127.0.0.1:8731/mcp
//// ```

import glanty/core
import glanty_mcp
import glanty_mcp/client
import glanty_mcp/http
import glanty_mcp/tools
import gleam/bool
import gleam/int
import gleam/io
import gleam/list
import gleam/string

pub fn main() -> Nil {
  case url() {
    "" -> io.println("usage: ... -m glanty_mcp/check_http -- <url>")
    url -> check(url)
  }
}

fn check(url: String) -> Nil {
  io.println("connecting to " <> url <> "...")
  let transport = http.transport(url, [])
  case
    client.open("check", transport, glanty_mcp.ClientInfo("glanty", "1.0.0"))
  {
    client.Unreachable(reason:, ..) -> io.println("unreachable: " <> reason)
    client.Connected(client: connection, specs:) -> {
      io.println("connected to " <> client.describe(connection))
      io.println(int.to_string(list.length(specs)) <> " tools:")
      list.each(tools.definitions(specs), fn(definition) {
        io.println("  " <> definition.name)
      })
      call_first(connection, specs)
    }
  }
}

fn call_first(
  connection: client.Client,
  specs: List(glanty_mcp.ToolSpec),
) -> Nil {
  case specs {
    [] -> io.println("no tools to call; the connection itself is up")
    [spec, ..] -> {
      io.println("calling " <> spec.name <> "...")
      let #(_, answered) = client.call(connection, spec.name, "{}")
      case answered {
        Ok(content) -> io.println("it answered: " <> clip(content))
        Error(core.InvalidArguments(reason:)) ->
          io.println("invalid arguments: " <> reason)
        Error(core.ToolFailed(reason:)) ->
          io.println("it refused, which is still a round trip: " <> reason)
      }
    }
  }
}

fn clip(text: String) -> String {
  use <- bool.guard(when: string.length(text) <= 300, return: text)
  string.slice(text, 0, 300) <> "..."
}

@external(erlang, "glanty_mcp_ffi", "first_argument")
@external(javascript, "./ffi.mjs", "firstArgument")
fn url() -> String
