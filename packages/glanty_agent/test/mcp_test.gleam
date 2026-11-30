//// The wiring between the configuration file and the tool set.
////
//// Connecting to a real server is not tested here — that is the live check in
//// the README. What is tested is everything around it: where the configuration
//// is read from, that an absent one switches MCP off rather than failing, and
//// that the built in tools are unaffected either way.

import glanty/runtime
import glanty_agent/mcp
import glanty_agent/tools
import glanty_agent/workspace
import glanty_mcp
import gleam/list
import gleam/string
import simplifile

pub fn an_absent_configuration_switches_mcp_off_test() {
  // The usual case: no file, no MCP, and the agent starts anyway. Nothing is
  // written under the test's working directory, so this is what it reads.
  assert mcp.servers() == Ok([])
}

pub fn with_no_servers_the_tool_set_is_the_built_in_one_test() {
  let #(with_mcp, warnings) = tools.all_with_mcp()
  assert warnings == []
  assert list.length(with_mcp) == list.length(tools.all())
  assert names(with_mcp) == names(tools.all())
}

pub fn the_built_in_tools_come_first_test() {
  // runtime.Config resolves a duplicate name in favour of the first, so a
  // server that declares an unprefixed `read_file` must not displace the one
  // that reads the workspace.
  let #(with_mcp, _) = tools.all_with_mcp()
  let declared = names(with_mcp)
  let built_in = names(tools.all())
  assert list.take(declared, list.length(built_in)) == built_in
}

pub fn no_built_in_tool_is_namespaced_as_an_mcp_one_test() {
  // The namespace is what keeps the two sets apart; a built in tool wearing it
  // would be routed to a server that does not exist.
  assert list.all(names(tools.all()), fn(name) {
    !string.starts_with(name, "mcp__")
  })
}

fn names(declared: List(runtime.Tool)) -> List(String) {
  list.map(declared, fn(tool) { tool.definition.name })
}

const attachments = "build/mcp_test/attachments"

pub fn an_image_from_a_server_is_saved_where_send_photo_can_reach_it_test() {
  // The first bytes of a PNG.
  let note =
    mcp.keep_attachment(
      attachments,
      glanty_mcp.Attachment(
        kind: "image",
        mime: "image/png",
        data: "iVBORw0KGgo=",
      ),
    )
  assert string.starts_with(note, "[image: image/png, saved as " <> attachments)
  assert string.contains(note, "send_photo")
  let assert Ok(#(path, _)) =
    string.split_once(string.drop_start(note, 28), "; ")
  assert string.ends_with(path, ".png")
  assert workspace.checked_path(path) == Ok(path)
  assert simplifile.read_bits(path) == Ok(<<137, 80, 78, 71, 13, 10, 26, 10>>)
}

pub fn an_image_that_cannot_be_saved_is_described_with_the_reason_test() {
  let broken =
    glanty_mcp.Attachment(kind: "image", mime: "image/png", data: "not base64!")
  assert mcp.keep_attachment(attachments, broken)
    == "[image: image/png] (it could not be saved: the data is not base64)"
}
