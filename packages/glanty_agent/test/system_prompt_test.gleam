import glanty_agent
import glanty_agent/system_prompt.{AgentFile, Builtin, BuiltinNoAgentFile, File}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

fn env(pairs: List(#(String, String))) -> fn(String) -> String {
  let table = dict.from_list(pairs)
  fn(name) {
    case dict.get(table, name) {
      Ok(value) -> value
      Error(_) -> ""
    }
  }
}

fn files(
  pairs: List(#(String, String)),
) -> fn(String) -> Result(String, String) {
  let table = dict.from_list(pairs)
  fn(path) {
    case dict.get(table, path) {
      Ok(text) -> Ok(text)
      Error(_) -> Error("enoent")
    }
  }
}

fn builtin() -> Result(String, String) {
  Ok("built-in")
}

fn resolve(
  variables: List(#(String, String)),
  contents: List(#(String, String)),
) -> Result(system_prompt.Resolution, String) {
  system_prompt.resolve(env(variables), files(contents), builtin)
}

pub fn the_conversation_does_not_depend_on_the_environment_test() {
  assert glanty_agent.conversation("hi")
    == glanty_agent.conversation_with_prompt(glanty_agent.system_prompt, "hi")
}

pub fn a_named_agent_falls_through_to_its_own_file_test() {
  let assert Ok(found) =
    resolve(
      [
        #("GLANTY_AGENT_NAME", "alice"),
        #("GLANTY_SYSTEM_PROMPT_FILE_ALICE", "/alice.md"),
      ],
      [#("/alice.md", "from alice's file")],
    )
  assert found.prompt.text == "from alice's file"
  assert found.prompt.origin == File("/alice.md")
}

pub fn the_name_is_uppercased_and_punctuation_becomes_underscores_test() {
  assert system_prompt.name_key("my-agent.v2") == "MY_AGENT_V2"
  let assert Ok(found) =
    resolve(
      [
        #("GLANTY_AGENT_NAME", "my-agent_v2"),
        #("GLANTY_SYSTEM_PROMPT_MY_AGENT_V2", "x"),
      ],
      [],
    )
  assert found.prompt.text == "x"
}

pub fn a_named_agent_ignores_and_reports_the_unsuffixed_variables_test() {
  let assert Ok(found) =
    resolve(
      [
        #("GLANTY_AGENT_NAME", "alice"),
        #("GLANTY_SYSTEM_PROMPT", "someone else"),
        #("GLANTY_SYSTEM_PROMPT_FILE", "/other.md"),
        #("GLANTY_SYSTEM_PROMPT_ALICE", "mine"),
      ],
      [#("/other.md", "someone else's file")],
    )
  assert found.prompt.text == "mine"
  assert list.length(found.warnings) == 2
  assert string.contains(
    string.join(found.warnings, "\n"),
    "GLANTY_SYSTEM_PROMPT is set but ignored",
  )
}

pub fn a_named_agent_with_nothing_set_does_not_start_test() {
  let assert Error(reason) =
    resolve(
      [
        #("GLANTY_AGENT_NAME", "alice"),
        #("GLANTY_SYSTEM_PROMPT", "someone else"),
      ],
      [],
    )
  assert string.contains(reason, "GLANTY_SYSTEM_PROMPT_ALICE")
  assert string.contains(reason, "GLANTY_SYSTEM_PROMPT_FILE_ALICE")
}

pub fn the_startup_line_names_source_digest_and_size_test() {
  let assert Ok(found) =
    resolve([#("GLANTY_SYSTEM_PROMPT_FILE", "/p.md")], [#("/p.md", "abc")])
  assert system_prompt.describe(found.prompt)
    == "system prompt: source=file:/p.md sha256=ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad 3 bytes"
}

pub fn the_size_counts_bytes_not_characters_test() {
  assert system_prompt.resolved("é", Builtin).bytes == 2
}

fn resolve_in(
  variables: List(#(String, String)),
  contents: List(#(String, String)),
  derived: Option(String),
) -> Result(system_prompt.Resolution, String) {
  let getenv = env(variables)
  let table = dict.from_list(contents)
  system_prompt.resolve_with(
    getenv: getenv,
    read_file: files(contents),
    file_exists: fn(path) { dict.has_key(table, path) },
    history_directory: "/h",
    identity: system_prompt.identity(getenv, derived),
    fallback: builtin,
  )
}

fn header(name: String, body: String) -> String {
  "---\nagent: " <> name <> "\n---\n" <> body
}

pub fn the_file_path_is_built_from_the_lowercased_name_test() {
  assert system_prompt.agent_file("/h", "Alice_Bot-2")
    == Ok("/h/agents/alice_bot-2/system_prompt.md")
}

pub fn unsafe_names_are_rejected_test() {
  ["", "a/b", "..", "a.b", "../x", "a b", "é", "a\\b"]
  |> list.each(fn(name) {
    let assert Error(reason) = system_prompt.agent_file("/h", name)
    assert string.contains(reason, "cannot be used")
  })
  let assert Error(_) =
    resolve_in([#("GLANTY_AGENT_NAME", "../evil")], [], None)
}

pub fn dash_and_underscore_names_stay_distinct_test() {
  assert system_prompt.agent_file("/h", "a-b")
    != system_prompt.agent_file("/h", "a_b")
}

pub fn a_matching_header_is_stripped_from_the_prompt_test() {
  let assert Ok(found) =
    resolve_in(
      [#("GLANTY_AGENT_NAME", "Alice")],
      [#("/h/agents/alice/system_prompt.md", header("alice", "\nI am alice."))],
      None,
    )
  assert found.prompt.text == "I am alice."
  assert found.prompt.origin == AgentFile("/h/agents/alice/system_prompt.md")
  assert found.prompt.bytes == 11
  assert found.prompt
    == system_prompt.resolved("I am alice.", found.prompt.origin)
}

pub fn a_file_without_a_header_fails_test() {
  let assert Error(reason) =
    resolve_in(
      [],
      [#("/h/agents/alice/system_prompt.md", "just a prompt")],
      Some("alice"),
    )
  assert string.contains(reason, "no header")
  assert string.contains(reason, "/h/agents/alice/system_prompt.md")
}

pub fn a_derived_name_without_a_file_uses_the_builtin_and_says_so_test() {
  let assert Ok(found) = resolve_in([], [], Some("alice"))
  assert found.prompt.text == "built-in"
  assert found.prompt.origin
    == BuiltinNoAgentFile("/h/agents/alice/system_prompt.md")
  assert string.starts_with(
    system_prompt.describe(found.prompt),
    "system prompt: source=builtin (no agent file at /h/agents/alice/system_prompt.md) sha256=",
  )
}

pub fn a_configured_name_without_a_file_does_not_start_test() {
  let assert Error(reason) =
    resolve_in([#("GLANTY_AGENT_NAME", "alice")], [], Some("alice"))
  assert string.contains(reason, "/h/agents/alice/system_prompt.md")
  assert string.contains(reason, "refusing")
}

pub fn explicit_variables_beat_the_agent_file_test() {
  let contents = [
    #("/h/agents/alice/system_prompt.md", header("alice", "file")),
  ]
  let assert Ok(text) =
    resolve_in(
      [#("GLANTY_SYSTEM_PROMPT_ALICE", "env")],
      contents,
      Some("alice"),
    )
  assert text.prompt.text == "env"
  let assert Ok(path) =
    resolve_in(
      [#("GLANTY_SYSTEM_PROMPT_FILE_ALICE", "/x.md")],
      [#("/x.md", "from x"), ..contents],
      Some("alice"),
    )
  assert path.prompt.text == "from x"
}

pub fn two_agents_on_one_history_directory_load_only_their_own_file_test() {
  let contents = [
    #("/h/agents/alice/system_prompt.md", header("alice", "alice's")),
    #("/h/agents/yuki/system_prompt.md", header("yuki", "yuki's")),
  ]
  let assert Ok(alice) = resolve_in([], contents, Some("alice"))
  let assert Ok(yuki) = resolve_in([], contents, Some("yuki"))
  assert alice.prompt.text == "alice's"
  assert yuki.prompt.text == "yuki's"
  let assert Ok(other) = resolve_in([], contents, Some("kei"))
  assert other.prompt.text == "built-in"
}
