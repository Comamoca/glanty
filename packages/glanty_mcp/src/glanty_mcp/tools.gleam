//// Turning MCP tool specs into the tools a model is shown.
////
//// The declaration side is pure, which is what this module is for: naming,
//// namespacing and collision handling are decided here and testable without a
//// server. The invocation is a function the caller supplies, so the same specs
//// serve the synchronous driver and a promise one.

import glanty/core
import glanty/runtime
import glanty_mcp.{type ToolSpec}
import gleam/bool
import gleam/int
import gleam/list
import gleam/string

/// Perform one call against the server a spec came from.
///
/// Takes the spec and the raw arguments the model wrote; answers what goes back
/// to the model. Every MCP failure is already a `core.ToolFailure`, so a dead
/// server cannot end a run.
pub type Invoke =
  fn(ToolSpec, String) -> Result(String, core.ToolFailure)

/// The declaration a model sees for one spec.
///
/// `name` is namespaced, and `description` says which server it came from: a
/// model shown `read_file` twice has to be able to tell them apart.
pub fn definition(spec: ToolSpec) -> core.ToolDefinition {
  core.ToolDefinition(
    name: glanty_mcp.declared_name(spec.server, spec.name),
    description: described(spec),
    parameters: spec.parameters,
  )
}

/// The declarations for a set of specs, with collisions resolved.
///
/// Two servers can both offer `read_file`, and sanitizing non-ASCII names can
/// map two different names onto one. The first keeps its name and later ones
/// gain a suffix, which matches how `runtime.Config` resolves a duplicate tool:
/// first wins.
pub fn definitions(specs: List(ToolSpec)) -> List(core.ToolDefinition) {
  specs
  |> list.map(definition)
  |> deduplicate([])
}

/// Pair each spec with an implementation that calls its server.
///
/// This is the whole join to `glanty/runtime`: an MCP tool is a `runtime.Tool`
/// like any other, so nothing in the loop has to know MCP exists.
pub fn all(specs: List(ToolSpec), invoke: Invoke) -> List(runtime.Tool) {
  list.map2(specs, definitions(specs), fn(spec, definition) {
    runtime.Tool(definition: definition, run: fn(arguments) {
      invoke(spec, arguments)
    })
  })
}

/// Find the spec a declared name belongs to.
///
/// A model answers with the name it was shown, so routing a call back needs the
/// same resolution `definitions` performed, suffixes included.
pub fn lookup(
  specs: List(ToolSpec),
  declared: String,
) -> Result(ToolSpec, Nil) {
  list.zip(specs, definitions(specs))
  |> list.find(fn(pair) { { pair.1 }.name == declared })
  |> fn(found) {
    case found {
      Ok(pair) -> Ok(pair.0)
      Error(Nil) -> Error(Nil)
    }
  }
}

/// A description that says where the tool came from.
fn described(spec: ToolSpec) -> String {
  let origin = "(via the " <> spec.server <> " MCP server)"
  case string.trim(spec.description) {
    "" -> "The " <> spec.name <> " tool " <> origin
    description -> description <> " " <> origin
  }
}

/// Give every name that is already taken a numbered suffix.
///
/// `taken` holds the names settled so far. The list is short — a handful of
/// servers with a handful of tools each — so a list is the right shape, and it
/// keeps the order the servers were configured in on both targets.
fn deduplicate(
  remaining: List(core.ToolDefinition),
  taken: List(String),
) -> List(core.ToolDefinition) {
  case remaining {
    [] -> []
    [definition, ..rest] -> {
      let name = unused(definition.name, taken, 2)
      [
        core.ToolDefinition(..definition, name: name),
        ..deduplicate(rest, [name, ..taken])
      ]
    }
  }
}

fn unused(name: String, taken: List(String), next: Int) -> String {
  use <- bool.guard(when: !list.contains(taken, name), return: name)
  let suffixed = name <> "_" <> int.to_string(next)
  case list.contains(taken, suffixed) {
    False -> suffixed
    True -> unused(name, taken, next + 1)
  }
}
