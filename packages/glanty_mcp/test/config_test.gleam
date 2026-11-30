import glanty_mcp/config

pub fn parse_reads_an_http_server_test() {
  let assert Ok([server]) =
    config.parse(
      "{\"mcpServers\":{\"github\":{\"url\":\"https://example.com/mcp/\",\"headers\":{\"Authorization\":\"Bearer t0ken\"}}}}",
    )
  assert server.name == "github"
  assert server.transport
    == config.Http(url: "https://example.com/mcp/", headers: [
      #("Authorization", "Bearer t0ken"),
    ])
}

pub fn parse_rejects_a_server_it_cannot_reach_test() {
  assert config.parse("{\"mcpServers\":{\"fs\":{}}}")
    == Error(config.UnreachableServer("fs"))
  assert config.parse("{\"mcpServers\":{\"fs\":{\"command\":\"  \"}}}")
    == Error(config.UnreachableServer("fs"))
  assert config.parse("{\"mcpServers\":{\"fs\":{\"args\":[\"-y\"]}}}")
    == Error(config.UnreachableServer("fs"))
}

pub fn an_odd_entry_does_not_switch_a_whole_server_off_test() {
  // One number in args, or one non-string header, should not cost the server.
  let assert Ok([server]) =
    config.parse(
      "{\"mcpServers\":{\"fs\":{\"command\":\"npx\",\"args\":[\"-y\",3,\".\"],\"env\":{\"A\":\"1\",\"B\":2}}}}",
    )
  assert server.transport
    == config.Stdio(command: "npx", arguments: ["-y", "."], env: [#("A", "1")])
}

pub fn error_to_string_renders_each_failure_on_one_line_test() {
  assert config.error_to_string(config.UnreachableServer("fs"))
    == "mcp server fs has neither a command nor a url"
  assert config.error_to_string(config.DuplicateServer("fs"))
    == "mcp server fs is configured twice"
  assert config.error_to_string(config.NotJson("unexpected end of input"))
    == "the mcp configuration is not json: unexpected end of input"
  assert config.error_to_string(config.NotAConfiguration("no mcpServers"))
    == "the mcp configuration is unreadable: no mcpServers"
}
