import glanty/core
import glanty_mcp
import glanty_mcp/tools
import gleam/list
import gleam/string

pub fn a_declaration_is_namespaced_and_says_where_it_came_from_test() {
  let definition = tools.definition(spec("fs", "read_file", "Read a file"))
  assert definition.name == "mcp__fs__read_file"
  // A model shown read_file twice has to be able to tell them apart.
  assert string.contains(definition.description, "Read a file")
  assert string.contains(definition.description, "fs")
  // The schema is passed through as the string core carries.
  assert definition.parameters == schema
}

pub fn a_tool_without_a_description_still_gets_one_test() {
  let definition = tools.definition(spec("fs", "ping", ""))
  assert string.contains(definition.description, "ping")
  assert string.contains(definition.description, "fs")
}

pub fn a_collision_after_sanitizing_is_resolved_test() {
  // Both names sanitize to the same thing, so the second gains a suffix.
  // First wins, which is how runtime.Config resolves a duplicate tool too.
  let declared =
    names([
      spec("fs", "do.thing", "a"),
      spec("fs", "do:thing", "b"),
      spec("fs", "do thing", "c"),
    ])
  assert declared
    == [
      "mcp__fs__do_thing",
      "mcp__fs__do_thing_2",
      "mcp__fs__do_thing_3",
    ]
}

pub fn lookup_routes_a_declared_name_back_to_its_spec_test() {
  let specs = [
    spec("fs", "read_file", "a"),
    spec("other", "read_file", "b"),
    spec("fs", "do.thing", "c"),
    spec("fs", "do:thing", "d"),
  ]
  // A model answers with the name it was shown, suffixes included.
  let assert Ok(found) = tools.lookup(specs, "mcp__other__read_file")
  assert found.server == "other"
  let assert Ok(found) = tools.lookup(specs, "mcp__fs__do_thing")
  assert found.name == "do.thing"
  let assert Ok(found) = tools.lookup(specs, "mcp__fs__do_thing_2")
  assert found.name == "do:thing"
  assert tools.lookup(specs, "read_file") == Error(Nil)
  assert tools.lookup(specs, "mcp__fs__absent") == Error(Nil)
}

pub fn a_failing_server_answers_as_a_tool_failure_test() {
  // Which is what keeps the loop running: the failure reaches the model.
  let assert [tool] =
    tools.all([spec("fs", "read_file", "a")], fn(_spec, _arguments) {
      Error(core.ToolFailed("mcp transport failed: broken pipe"))
    })
  let assert Error(core.ToolFailed(reason)) = tool.run("{}")
  assert string.contains(reason, "broken pipe")
}

// --- Helpers -----------------------------------------------------------------

const schema =
  "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}"

fn spec(
  server: String,
  name: String,
  description: String,
) -> glanty_mcp.ToolSpec {
  glanty_mcp.ToolSpec(
    server: server,
    name: name,
    description: description,
    parameters: schema,
  )
}

fn names(specs: List(glanty_mcp.ToolSpec)) -> List(String) {
  tools.definitions(specs)
  |> list.map(fn(definition) { definition.name })
}
