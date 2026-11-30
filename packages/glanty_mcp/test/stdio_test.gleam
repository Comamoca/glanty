//// The decisions the stdio transport makes, without starting a process.
////
//// `is_notification` and `servers` are visible on both targets, so they are
//// tested on both. Starting a real server is `glanty_mcp/stdio` against the
//// Erlang port, which the live check in the README covers.

import glanty_mcp
import glanty_mcp/config
import glanty_mcp/stdio
import gleam/list

pub fn a_notification_is_recognised_without_parsing_it_test() {
  // Getting this wrong hangs a call: nothing answers a notification, so a
  // transport that waits for a reply to one waits out its whole timeout.
  assert stdio.is_notification(glanty_mcp.initialized().body)

  let request = glanty_mcp.list_tools(2)
  assert !stdio.is_notification(request.body)
  let initialize = glanty_mcp.initialize(1, glanty_mcp.ClientInfo("g", "1"))
  assert !stdio.is_notification(initialize.body)
  let assert Ok(call) = glanty_mcp.call_tool(3, "read_file", "{}")
  assert !stdio.is_notification(call.body)
}

pub fn servers_picks_out_the_ones_that_need_a_process_test() {
  let assert Ok(configured) =
    config.parse(
      "{\"mcpServers\":{"
      <> "\"a_stdio\":{\"command\":\"npx\"},"
      <> "\"b_http\":{\"url\":\"https://example.com/mcp/\"},"
      <> "\"c_stdio\":{\"command\":\"gh-mcp\"}"
      <> "}}",
    )
  let names =
    stdio.servers(configured)
    |> list.map(fn(server) { server.name })
  assert names == ["a_stdio", "c_stdio"]
}

pub fn the_call_timeout_matches_the_shell_tool_test() {
  // The agent's own run_shell gives a command 30 seconds; an MCP call is the
  // same kind of wait, so it gets the same budget.
  assert stdio.timeout_ms == 30_000
}
