import glanty/core
import glanty_mcp
import glanty_value
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

// --- Building frames ---------------------------------------------------------

pub fn initialize_announces_the_protocol_and_the_client_test() {
  let call = glanty_mcp.initialize(1, glanty_mcp.ClientInfo("glanty", "1.0.0"))
  assert call.id == 1
  assert at(call.body, ["jsonrpc"]) == glanty_value.Text("2.0")
  assert at(call.body, ["id"]) == glanty_value.Integer(1)
  assert at(call.body, ["method"]) == glanty_value.Text("initialize")
  assert at(call.body, ["params", "protocolVersion"])
    == glanty_value.Text(glanty_mcp.protocol_version)
  assert at(call.body, ["params", "clientInfo", "name"])
    == glanty_value.Text("glanty")
  assert at(call.body, ["params", "clientInfo", "version"])
    == glanty_value.Text("1.0.0")
}

pub fn initialized_is_a_notification_with_no_id_test() {
  let notification = glanty_mcp.initialized()
  assert at(notification.body, ["method"])
    == glanty_value.Text("notifications/initialized")
  // A notification carries no id: a transport must not wait for a reply to it.
  assert at(notification.body, ["id"]) == glanty_value.Null
  assert glanty_mcp.response_id(notification.body) == None
}

pub fn list_tools_asks_for_the_tools_test() {
  let call = glanty_mcp.list_tools(7)
  assert at(call.body, ["method"]) == glanty_value.Text("tools/list")
  assert at(call.body, ["id"]) == glanty_value.Integer(7)
}

pub fn call_tool_sends_the_arguments_as_an_object_not_a_string_test() {
  let assert Ok(call) =
    glanty_mcp.call_tool(3, "read_file", "{\"path\":\"src/main.gleam\"}")
  assert at(call.body, ["method"]) == glanty_value.Text("tools/call")
  assert at(call.body, ["params", "name"]) == glanty_value.Text("read_file")
  // The model writes arguments as a document inside a string. Embedding that
  // string directly would reach the server as a quoted copy of itself.
  assert at(call.body, ["params", "arguments", "path"])
    == glanty_value.Text("src/main.gleam")
  assert !string.contains(call.body, "\\\"path\\\"")
}

pub fn call_tool_accepts_a_tool_that_takes_nothing_test() {
  let assert Ok(call) = glanty_mcp.call_tool(1, "list_sessions", "")
  assert at(call.body, ["params", "arguments"]) == glanty_value.Object([])
  let assert Ok(call) = glanty_mcp.call_tool(1, "list_sessions", "  ")
  assert at(call.body, ["params", "arguments"]) == glanty_value.Object([])
  let assert Ok(call) = glanty_mcp.call_tool(1, "list_sessions", "{}")
  assert at(call.body, ["params", "arguments"]) == glanty_value.Object([])
}

pub fn call_tool_refuses_arguments_that_are_not_an_object_test() {
  // Refused before anything is sent, and as InvalidArguments rather than
  // ToolFailed: the model wrote something wrong and can be told so.
  let assert Error(core.InvalidArguments(_)) =
    glanty_mcp.call_tool(1, "read_file", "{\"path\":")
  let assert Error(core.InvalidArguments(reason)) =
    glanty_mcp.call_tool(1, "read_file", "[1, 2]")
  assert reason == "arguments must be a JSON object"
  let assert Error(core.InvalidArguments(_)) =
    glanty_mcp.call_tool(1, "read_file", "\"path\"")
}

// --- Tool names --------------------------------------------------------------

pub fn declared_name_keeps_to_the_characters_a_function_name_allows_test() {
  assert glanty_mcp.declared_name("my server", "do.thing")
    == "mcp__my_server__do_thing"
  assert glanty_mcp.declared_name("@scope/pkg", "a:b") == "mcp___scope_pkg__a_b"
  // Non-ASCII is replaced per grapheme, so a name stays the length it was.
  assert glanty_mcp.declared_name("サーバ", "ツール") == "mcp__________"
  // `-` and `_` are already allowed, so they survive.
  assert glanty_mcp.declared_name("my-fs", "read_file")
    == "mcp__my-fs__read_file"
}

// --- Reading frames ----------------------------------------------------------

pub fn response_id_routes_a_frame_to_its_request_test() {
  assert glanty_mcp.response_id("{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{}}")
    == Some(42)
  assert glanty_mcp.response_id(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}",
    )
    == None
  assert glanty_mcp.response_id("not json at all") == None
}

pub fn tool_specs_reads_a_listing_test() {
  let assert Ok([read, write]) = glanty_mcp.tool_specs("fs", tools_frame())
  assert read.server == "fs"
  assert read.name == "read_file"
  assert read.description == "Read a file"
  assert write.name == "write_file"

  // The schema reaches core as a string, and it is the schema — not a quoted
  // copy of it.
  assert at(read.parameters, ["type"]) == glanty_value.Text("object")
  assert at(read.parameters, ["properties", "path", "type"])
    == glanty_value.Text("string")
  assert at(read.parameters, ["required"])
    == glanty_value.Array([glanty_value.Text("path")])
}

pub fn tool_specs_gives_a_tool_without_a_schema_a_usable_one_test() {
  let assert Ok([tool]) =
    glanty_mcp.tool_specs(
      "fs",
      "{\"id\":1,\"result\":{\"tools\":[{\"name\":\"ping\"}]}}",
    )
  assert tool.description == ""
  // A provider rejects a tool whose parameters are not a schema, so an absent
  // one becomes the schema for "takes nothing" rather than an empty string.
  assert at(tool.parameters, ["type"]) == glanty_value.Text("object")
  assert glanty_value.is_json(tool.parameters)
}

pub fn tool_specs_rejects_a_listing_it_cannot_use_test() {
  let assert Error(glanty_mcp.MalformedFrame(_)) =
    glanty_mcp.tool_specs("fs", "{\"id\":1,\"result\":{}}")
  let assert Error(glanty_mcp.MalformedFrame(_)) =
    glanty_mcp.tool_specs(
      "fs",
      "{\"id\":1,\"result\":{\"tools\":[{\"description\":\"no name\"}]}}",
    )
  let assert Error(glanty_mcp.MalformedFrame(_)) =
    glanty_mcp.tool_specs("fs", "{\"id\":1}")
  let assert Error(glanty_mcp.MalformedFrame(_)) =
    glanty_mcp.tool_specs("fs", "<html>a proxy answered</html>")
}

// --- Folding a tools/call reply ----------------------------------------------

pub fn tool_result_describes_a_part_that_is_not_text_test() {
  // The model asked for a screenshot: it should hear that one came back.
  let assert Ok(content) =
    glanty_mcp.tool_result(
      "{\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"here\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"iVBOR\"}]}}",
    )
  assert content == "here\n[image: image/png]"
}

pub fn tool_result_hands_an_attachment_to_the_keeper_test() {
  // The bytes reach whoever can store them, and what it says replaces them.
  let assert Ok(content) =
    glanty_mcp.tool_result_keeping(
      "{\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"here\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"iVBOR\"}]}}",
      fn(attachment) {
        assert attachment
          == glanty_mcp.Attachment(
            kind: "image",
            mime: "image/png",
            data: "iVBOR",
          )
        "[kept]"
      },
    )
  assert content == "here\n[kept]"
}

pub fn a_part_without_data_is_described_not_kept_test() {
  let assert Ok(content) =
    glanty_mcp.tool_result_keeping(
      "{\"id\":1,\"result\":{\"content\":[{\"type\":\"resource_link\",\"uri\":\"file:///a\"}]}}",
      fn(_attachment) { panic as "nothing to keep" },
    )
  assert content == "[resource_link: resource_link]"
}

pub fn error_to_string_renders_each_failure_on_one_line_test() {
  assert glanty_mcp.error_to_string(glanty_mcp.RpcError(-32_601, "nope"))
    == "mcp error -32601: nope"
  assert glanty_mcp.error_to_string(glanty_mcp.TransportFailed("broken pipe"))
    == "mcp transport failed: broken pipe"
  assert glanty_mcp.error_to_string(glanty_mcp.MalformedFrame("no result"))
    == "malformed frame: no result"
}

// --- Helpers -----------------------------------------------------------------

fn tools_frame() -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":["
  <> "{\"name\":\"read_file\",\"description\":\"Read a file\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}},"
  <> "{\"name\":\"write_file\",\"description\":\"Write a file\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}}"
  <> "]}}"
}

/// The value at a path of JSON text. Object keys come from a Dict, so a lookup
/// is the only honest way to read a tree.
fn at(document: String, path: List(String)) -> glanty_value.Value {
  case glanty_value.parse(document) {
    Error(_) -> glanty_value.Null
    Ok(tree) -> walk(tree, path)
  }
}

fn walk(tree: glanty_value.Value, path: List(String)) -> glanty_value.Value {
  case path, tree {
    [], _ -> tree
    [name, ..rest], glanty_value.Object(entries) ->
      case list.key_find(entries, name) {
        Ok(found) -> walk(found, rest)
        Error(Nil) -> glanty_value.Null
      }
    _, _ -> glanty_value.Null
  }
}
