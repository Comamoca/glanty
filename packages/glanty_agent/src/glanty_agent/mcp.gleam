//// Wiring the MCP servers into the agent's tool set.
////
//// The protocol is `glanty_mcp`'s and the loop is `glanty`'s; what is left here
//// is the wiring: read the configuration file, connect to each server, and hand
//// the tools back as `runtime.Tool`. Everything above this module sees ordinary
//// tools, and `glanty_agent/tools.all` is where they join the built in ones.
////
//// A server that cannot be reached costs its own tools and nothing else. The
//// agent can run `run_shell` and answer questions with MCP down, so a failure
//// here is a warning rather than a reason not to start.
////
//// stdio needs a process to own the pipes, so it is Erlang only, as
//// `glanty_mcp/stdio` explains. HTTP works on both targets.

import glanty/core
import glanty/runtime
import glanty_llm/host
import glanty_mcp
import glanty_mcp/client
import glanty_mcp/config
import glanty_mcp/http
@target(erlang)
import glanty_mcp/stdio
import glanty_mcp/tools as mcp_tools
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import simplifile

/// Where the configuration is read from when `GLANTY_MCP_CONFIG` is unset.
pub const default_config_path = ".glanty/mcp.json"

/// Who the agent says it is during `initialize`.
pub fn client_info() -> glanty_mcp.ClientInfo {
  glanty_mcp.ClientInfo(name: "glanty", version: "1.0.0")
}

/// The MCP tools, and one warning line per server that could not be reached.
///
/// Connecting happens once, here, and the tool list is fixed for the run:
/// `tools/list_changed` is not acted on, so a server that gains a tool is
/// offering one the agent declares after a restart.
pub fn tools() -> #(List(runtime.Tool), List(String)) {
  case servers() {
    Error(reason) -> #([], [reason])
    Ok([]) -> #([], [])
    Ok(configured) -> connect(configured)
  }
}

/// The configured servers, or one line saying why there are none.
///
/// An absent file is not an error: it is how MCP stays switched off, which is
/// the usual case.
pub fn servers() -> Result(List(config.Server), String) {
  let path = config_path()
  case simplifile.read(from: path) {
    Error(simplifile.Enoent) -> Ok([])
    Error(error) ->
      Error(
        "could not read " <> path <> ": " <> simplifile.describe_error(error),
      )
    Ok(document) ->
      config.parse(document) |> result.map_error(config.error_to_string)
  }
}

/// Where the configuration is read from.
pub fn config_path() -> String {
  case string.trim(host.getenv("GLANTY_MCP_CONFIG")) {
    "" -> default_config_path
    path -> path
  }
}

fn connect(
  configured: List(config.Server),
) -> #(List(runtime.Tool), List(String)) {
  let attempts = list.map(configured, open)
  let clients = client.clients(attempts)
  let specs = client.specs(attempts)
  #(mcp_tools.all(specs, calling(clients)), client.warnings(attempts))
}

/// Connect to one server over whichever transport it was configured with.
fn open(server: config.Server) -> client.Attempt {
  case transport(server) {
    Error(reason) -> client.Unreachable(server: server.name, reason: reason)
    Ok(transport) -> client.open(server.name, transport, client_info())
  }
}

@target(erlang)
fn transport(
  server: config.Server,
) -> Result(fn(String) -> Result(String, String), String) {
  case server.transport {
    config.Http(url:, headers:) -> Ok(http.transport(url, headers))
    config.Stdio(..) -> stdio.transport(server.transport)
  }
}

@target(javascript)
fn transport(
  server: config.Server,
) -> Result(fn(String) -> Result(String, String), String) {
  case server.transport {
    config.Http(url:, headers:) -> Ok(http.transport(url, headers))
    // Owning a child process from a synchronous JavaScript caller would mean a
    // worker that holds the pipes and a protocol for killing them. A server
    // that needs stdio runs on the Erlang target.
    config.Stdio(..) ->
      Error("stdio mcp servers need the erlang target; use a url instead")
  }
}

/// Route each call to the connection its spec came from.
///
/// A client that cannot be found means a spec outlived its connection, which
/// the loop should hear about as a tool failure rather than a crash.
fn calling(clients: List(client.Client)) -> mcp_tools.Invoke {
  fn(spec, arguments) {
    case client.route(clients, spec) {
      Error(Nil) ->
        Error(core.ToolFailed("no connection for mcp server " <> spec.server))
      Ok(connection) -> {
        let #(_, answered) =
          client.call_keeping(connection, spec.name, arguments, keep_attachment(
            attachment_directory,
            _,
          ))
        answered
      }
    }
  }
}

/// Where images that MCP servers return are kept, relative to the workspace.
pub const attachment_directory = ".glanty/attachments"

/// Keep an image an MCP server returned as a file, and tell the model where.
///
/// The model sees only text, so a screenshot that comes back as bytes would
/// otherwise reach it as a note that one came back, and be gone. Saved inside
/// the workspace, it is a path `send_photo` can send on to the user. Anything
/// but the image types Telegram takes is only described, and so is an image
/// that could not be saved: a failed save is not a failed call.
pub fn keep_attachment(
  directory: String,
  attachment: glanty_mcp.Attachment,
) -> String {
  case attachment.kind, extension(attachment.mime) {
    "image", Ok(extension) ->
      case save(directory, extension, attachment.data) {
        Ok(path) ->
          "["
          <> attachment.kind
          <> ": "
          <> attachment.mime
          <> ", saved as "
          <> path
          <> "; send_photo can show it to the user]"
        Error(reason) ->
          glanty_mcp.described(attachment)
          <> " (it could not be saved: "
          <> reason
          <> ")"
      }
    _, _ -> glanty_mcp.described(attachment)
  }
}

fn extension(mime: String) -> Result(String, Nil) {
  case string.lowercase(mime) {
    "image/png" -> Ok("png")
    "image/jpeg" | "image/jpg" -> Ok("jpg")
    "image/gif" -> Ok("gif")
    "image/webp" -> Ok("webp")
    _ -> Error(Nil)
  }
}

fn save(
  directory: String,
  extension: String,
  data: String,
) -> Result(String, String) {
  use bytes <- result.try(
    bit_array.base64_decode(string.trim(data))
    |> result.replace_error("the data is not base64"),
  )
  use Nil <- result.try(
    simplifile.create_directory_all(directory)
    |> result.map_error(simplifile.describe_error),
  )
  let path =
    directory
    <> "/mcp-"
    <> int.to_string(now())
    <> "-"
    <> int.to_string(int.random(1_000_000))
    <> "."
    <> extension
  simplifile.write_bits(path, bytes)
  |> result.map_error(simplifile.describe_error)
  |> result.replace(path)
}

@external(erlang, "glanty_agent_ffi", "wall_ms")
@external(javascript, "./ffi.mjs", "wallMs")
fn now() -> Int
