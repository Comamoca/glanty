//// A sans-IO client for Model Context Protocol tools.
////
//// This package performs no IO. Every function here either builds the JSON-RPC
//// frame that ought to be sent, or reads a frame that came back. Some transport
//// of the caller's choosing moves the bytes, which is the same seam
//// `glanty_llm` uses for HTTP. That is what keeps the whole protocol layer —
//// framing, method shapes, result flattening, failure mapping — testable on
//// both targets without a server.
////
//// Scope of v1: the tools capability only. Resources, prompts, sampling and
//// roots are not spoken.

import glanty/core
import glanty_value.{type Value}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The protocol revision this client speaks.
pub const protocol_version = "2025-06-18"

/// One request that has not been sent. Building one performs no IO.
pub type Call {
  Call(id: Int, body: String)
}

/// A notification. Nothing comes back for one.
pub type Notification {
  Notification(body: String)
}

/// Who this client says it is during `initialize`.
pub type ClientInfo {
  ClientInfo(name: String, version: String)
}

/// What the server said about itself in the `initialize` reply.
pub type ServerInfo {
  ServerInfo(name: String, version: String, protocol_version: String)
}

/// One tool a server offers.
///
/// `server` is the key the server was configured under, not anything it said
/// about itself: it is what routes a call back to the right transport. `name` is
/// what the server calls the tool, which is what `tools/call` takes. The name a
/// model sees is `declared_name(server, name)`.
pub type ToolSpec {
  ToolSpec(
    server: String,
    name: String,
    description: String,
    parameters: String,
  )
}

/// Why a frame could not be used.
pub type Error {
  /// The server answered with a JSON-RPC `error` object.
  RpcError(code: Int, message: String)
  /// The bytes never came back: the process died, the connection dropped, or
  /// the request timed out.
  TransportFailed(reason: String)
  /// Bytes came back, but not a JSON-RPC frame this client can read.
  MalformedFrame(reason: String)
}

/// Build the `initialize` request, always the first frame a client sends.
pub fn initialize(id: Int, client: ClientInfo) -> Call {
  request(
    id,
    "initialize",
    json.object([
      #("protocolVersion", json.string(protocol_version)),
      #("capabilities", json.object([])),
      #(
        "clientInfo",
        json.object([
          #("name", json.string(client.name)),
          #("version", json.string(client.version)),
        ]),
      ),
    ]),
  )
}

/// The notification saying `initialize` was accepted. It goes out after the
/// reply to `initialize` and before any other request.
pub fn initialized() -> Notification {
  Notification(
    body: json.to_string(
      json.object([
        #("jsonrpc", json.string("2.0")),
        #("method", json.string("notifications/initialized")),
      ]),
    ),
  )
}

/// Ask which tools this server offers.
pub fn list_tools(id: Int) -> Call {
  request(id, "tools/list", json.object([]))
}

/// Invoke one tool.
///
/// `arguments` is the raw JSON the model produced, carried as the string
/// `core.ToolCall` keeps it in. It goes on the wire as the object MCP expects
/// rather than as a quoted copy of itself, so a schema is never double encoded.
/// Arguments that are not a JSON object are refused before anything is sent.
pub fn call_tool(
  id: Int,
  name: String,
  arguments: String,
) -> Result(Call, core.ToolFailure) {
  use arguments <- result.try(arguments_object(arguments))
  Ok(request(
    id,
    "tools/call",
    json.object([
      #("name", json.string(name)),
      #("arguments", glanty_value.to_json(arguments)),
    ]),
  ))
}

/// The name a model sees for one tool.
///
/// Servers name tools freely and can collide with a built in one, so every MCP
/// tool is namespaced. `__` stays inside the character set function names
/// accept, unlike `.`, and rarely appears in a server or tool name.
pub fn declared_name(server: String, tool: String) -> String {
  "mcp__" <> safe(server) <> "__" <> safe(tool)
}

/// The request id a frame answers, or `None` for a notification or anything
/// that is not a response. A transport that reads frames as they arrive uses
/// this to route each one to the request waiting for it.
pub fn response_id(frame: String) -> Option(Int) {
  case field(tree(frame), "id") {
    glanty_value.Integer(id) -> Some(id)
    _ -> None
  }
}

/// What the server said about itself.
pub fn server_info(frame: String) -> Result(ServerInfo, Error) {
  use result <- result.try(result_of(frame))
  let info = field(result, "serverInfo")
  Ok(ServerInfo(
    name: text(field(info, "name")),
    version: text(field(info, "version")),
    protocol_version: text(field(result, "protocolVersion")),
  ))
}

/// The tools this server offers, under `server` as the routing key.
///
/// A long list may be paged; v1 reads the first page and stops. A server that
/// sends `nextCursor` is offering tools that are not declared until the next
/// start up.
pub fn tool_specs(
  server: String,
  frame: String,
) -> Result(List(ToolSpec), Error) {
  use result <- result.try(result_of(frame))
  case field(result, "tools") {
    glanty_value.Array(tools) -> list.try_map(tools, spec_of(server, _))
    _ -> Error(MalformedFrame("tools/list answered without a tools array"))
  }
}

/// Fold a `tools/call` reply into the one string the loop hands back.
///
/// Every way a server can fail becomes a `ToolFailure`, which is what keeps the
/// run going: the failure reaches the model as a failed `ToolResultMessage` and
/// it can try something else. No reply read here can end a run.
pub fn tool_result(frame: String) -> Result(String, core.ToolFailure) {
  tool_result_keeping(frame, described)
}

/// A content part that is not text, such as a screenshot: its kind (`image`,
/// `audio`), its media type, and the data as the server sent it, base64
/// encoded.
pub type Attachment {
  Attachment(kind: String, mime: String, data: String)
}

/// An attachment as one line of text, which is all the model can be handed:
/// it learns that something came back and what, but not the bytes.
pub fn described(attachment: Attachment) -> String {
  "[" <> attachment.kind <> ": " <> attachment.mime <> "]"
}

/// Fold a `tools/call` reply into one string, letting `keep` decide what each
/// attachment becomes.
///
/// The bytes cannot reach the model, but they need not be lost: a caller that
/// can write files stores them and says where, so a screenshot can be sent on
/// to the user. This module stays pure; `keep` is where that happens.
pub fn tool_result_keeping(
  frame: String,
  keep: fn(Attachment) -> String,
) -> Result(String, core.ToolFailure) {
  case result_of(frame) {
    Error(error) -> Error(core.ToolFailed(error_to_string(error)))
    Ok(result) -> {
      let content = render(field(result, "content"), keep)
      case field(result, "isError") {
        glanty_value.Boolean(True) ->
          Error(
            core.ToolFailed(case content {
              "" -> "the tool reported a failure without saying what"
              said -> said
            }),
          )
        _ -> Ok(content)
      }
    }
  }
}

/// Render an error as one line, for a caller that reports failures as strings.
pub fn error_to_string(error: Error) -> String {
  case error {
    RpcError(code:, message:) ->
      "mcp error " <> int.to_string(code) <> ": " <> message
    TransportFailed(reason:) -> "mcp transport failed: " <> reason
    MalformedFrame(reason:) -> "malformed frame: " <> reason
  }
}

// --- Reading a frame --------------------------------------------------------

/// The `result` of a response, or why there is none.
///
/// A JSON-RPC frame carries either `result` or `error`, so the two are read
/// together: anything with neither is malformed, whatever else it holds.
fn result_of(frame: String) -> Result(Value, Error) {
  case glanty_value.parse(frame) {
    Error(reason) -> Error(MalformedFrame(reason))
    Ok(frame) ->
      case field(frame, "error"), field(frame, "result") {
        glanty_value.Object(_) as error, _ ->
          Error(
            RpcError(
              code: number(field(error, "code")),
              message: case text(field(error, "message")) {
                "" -> "the server did not say what went wrong"
                message -> message
              },
            ),
          )
        _, glanty_value.Null ->
          Error(MalformedFrame("a response with neither result nor error"))
        _, result -> Ok(result)
      }
  }
}

fn spec_of(server: String, tool: Value) -> Result(ToolSpec, Error) {
  case text(field(tool, "name")) {
    "" -> Error(MalformedFrame("a tool was listed without a name"))
    name ->
      Ok(ToolSpec(
        server: server,
        name: name,
        description: text(field(tool, "description")),
        // A schema reaches `glanty/core` as a string, so the tree the server
        // sent is rendered back into one. A server that sends no schema still
        // gets a valid one: a model may not call a tool whose parameters a
        // provider rejects.
        parameters: case field(tool, "inputSchema") {
          glanty_value.Object(_) as schema -> glanty_value.to_string(schema)
          _ -> empty_schema
        },
      ))
  }
}

/// MCP answers with a list of content parts. The loop hands the model one
/// string, so the text parts are joined and anything else is handed to `keep`:
/// a model that asked for a screenshot should hear that one came back, not
/// nothing.
fn render(content: Value, keep: fn(Attachment) -> String) -> String {
  case content {
    glanty_value.Array(parts) ->
      parts
      |> list.map(part(_, keep))
      |> list.filter(fn(piece) { piece != "" })
      |> string.join("\n")
    // Not the shape MCP specifies, but a reply that says something is worth
    // more to the model than one that is dropped.
    glanty_value.Text(text) -> text
    _ -> ""
  }
}

fn part(part: Value, keep: fn(Attachment) -> String) -> String {
  case text(field(part, "type")) {
    "text" -> text(field(part, "text"))
    "" -> ""
    kind -> {
      let mime = case text(field(part, "mimeType")) {
        "" -> kind
        mime -> mime
      }
      let attachment = Attachment(kind:, mime:, data: text(field(part, "data")))
      case attachment.data {
        // A resource link or an embedded resource carries no data to keep.
        "" -> described(attachment)
        _ -> keep(attachment)
      }
    }
  }
}

// --- Building a frame -------------------------------------------------------

fn request(id: Int, method: String, params: json.Json) -> Call {
  Call(
    id: id,
    body: json.to_string(
      json.object([
        #("jsonrpc", json.string("2.0")),
        #("id", json.int(id)),
        #("method", json.string(method)),
        #("params", params),
      ]),
    ),
  )
}

/// The arguments a model wrote, as the object `tools/call` takes. A tool with
/// no parameters is called with `{}` rather than refused.
fn arguments_object(arguments: String) -> Result(Value, core.ToolFailure) {
  case string.trim(arguments) {
    "" -> Ok(glanty_value.Object([]))
    document ->
      case glanty_value.parse(document) {
        Error(reason) -> Error(core.InvalidArguments(reason))
        Ok(glanty_value.Object(_) as arguments) -> Ok(arguments)
        Ok(_) -> Error(core.InvalidArguments("arguments must be a JSON object"))
      }
  }
}

/// The schema declared for a tool that did not send one. An empty object is
/// what a provider accepts for a tool that takes nothing.
const empty_schema = "{\"type\":\"object\",\"properties\":{}}"

/// Everything outside `A-Z a-z 0-9 _ -` becomes `_`, which is the set a
/// function name may use.
fn safe(name: String) -> String {
  name
  |> string.to_graphemes
  |> list.map(fn(character) {
    case allowed(character) {
      True -> character
      False -> "_"
    }
  })
  |> string.join("")
}

fn allowed(character: String) -> Bool {
  case character {
    "-" | "_" -> True
    _ ->
      string.contains(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
        character,
      )
  }
}

// --- Reading a tree ---------------------------------------------------------
//
// A frame is read by walking the tree rather than with a decoder per shape.
// Servers differ in which optional fields they send, and a missing field is
// `Null` here, which every reader below already handles — so one absent
// `description` cannot fail a whole tools/list.

fn tree(document: String) -> Value {
  result.unwrap(glanty_value.parse(document), glanty_value.Null)
}

fn field(value: Value, name: String) -> Value {
  case value {
    glanty_value.Object(entries) ->
      case list.key_find(entries, name) {
        Ok(found) -> found
        Error(Nil) -> glanty_value.Null
      }
    _ -> glanty_value.Null
  }
}

fn text(value: Value) -> String {
  case value {
    glanty_value.Text(text) -> text
    _ -> ""
  }
}

fn number(value: Value) -> Int {
  case value {
    glanty_value.Integer(number) -> number
    _ -> 0
  }
}
