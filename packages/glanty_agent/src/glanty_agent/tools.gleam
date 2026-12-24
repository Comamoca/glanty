//// The tools this agent offers the model.
////
//// Each tool parses its own arguments: they arrive as the raw JSON string the
//// model produced, and `glanty/core` does not interpret JSON. Workspace tools
//// use the host filesystem and shell in the current working directory.

import glanty/core
import glanty/runtime
@target(erlang)
import glanty_agent/background
import glanty_agent/connector_tools
import glanty_agent/knowledge
import glanty_agent/mcp
import glanty_agent/nango_tools
@target(erlang)
import glanty_agent/schedule
import glanty_agent/service_tools
import glanty_agent/watch_tasks
import glanty_agent/workspace
import glanty_value
import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// Everything the agent declares to the model.
///
/// MCP tools are not here: connecting to a server is IO, and this function is
/// called wherever a tool set is wanted, tests included. `all_with_mcp` is the
/// one that reaches a server.
pub fn all() -> List(runtime.Tool) {
  all_in(workspace.current)
}

/// `all`, with the file and shell tools working in the workspace at `root`.
/// Background tools run the same tools, so they work there too. A watching run
/// (`GLANTY_WATCH=1`) also gets the tools of its task list.
pub fn all_in(root: String) -> List(runtime.Tool) {
  let base = base_in(root)
  list.flatten([
    base,
    background_tools(base),
    schedule_tools(),
    watch_tasks.tools(),
  ])
}

/// Everything the agent declares, with the MCP servers' tools after the built
/// in ones, and one warning line per server that could not be reached.
///
/// The built in tools come first, so a server offering `read_file` cannot take
/// the name from the one that reads the workspace — `runtime.Config` resolves a
/// duplicate in favour of the first. MCP tools are namespaced anyway, so this
/// only matters if a server declares an unprefixed name.
pub fn all_with_mcp() -> #(List(runtime.Tool), List(String)) {
  let #(from_mcp, warnings) = mcp.tools()
  let #(from_connectors, connector_warnings) = connector_tools.tools()
  let #(from_services, service_warnings) = service_tools.tools()
  let #(from_nango, nango_warnings) = nango_tools.tools()
  #(
    list.append(
      all(),
      list.flatten([from_connectors, from_services, from_nango, from_mcp]),
    ),
    list.flatten([
      warnings,
      connector_warnings,
      service_warnings,
      nango_warnings,
    ]),
  )
}

/// Tools that can be run directly or inside a background job.
pub fn base() -> List(runtime.Tool) {
  base_in(workspace.current)
}

/// `base`, working in the workspace at `root`.
pub fn base_in(root: String) -> List(runtime.Tool) {
  [
    sum(),
    word_count(),
    list_files_in(root),
    read_file_in(root),
    write_file_in(root),
    run_shell_in(root),
    ..knowledge.tools(root)
  ]
}

@target(erlang)
fn background_tools(base: List(runtime.Tool)) -> List(runtime.Tool) {
  background.all(base)
}

@target(erlang)
fn schedule_tools() -> List(runtime.Tool) {
  schedule.tools()
}

@target(javascript)
fn schedule_tools() -> List(runtime.Tool) {
  []
}

@target(javascript)
fn background_tools(_base: List(runtime.Tool)) -> List(runtime.Tool) {
  []
}

pub fn list_files() -> runtime.Tool {
  list_files_in(workspace.current)
}

pub fn list_files_in(root: String) -> runtime.Tool {
  string_argument_tool(
    "list_files",
    "List files and directories at a path relative to the current workspace. Use . for the workspace root.",
    "path",
    workspace.list_files_in(root, _),
  )
}

pub fn read_file() -> runtime.Tool {
  read_file_in(workspace.current)
}

pub fn read_file_in(root: String) -> runtime.Tool {
  string_argument_tool(
    "read_file",
    "Read a UTF-8 text file in the current workspace.",
    "path",
    workspace.read_file_in(root, _),
  )
}

pub fn run_shell() -> runtime.Tool {
  run_shell_in(workspace.current)
}

/// `run_shell` in the workspace at `root`, with a scratch directory of its own
/// (see `run_shell_scoped`). Each call picks a new one, so a tool set built
/// once per process (a CLI run, a scheduled task) has one per run.
pub fn run_shell_in(root: String) -> runtime.Tool {
  run_shell_scoped(root, workspace.new_scratch(root))
}

/// `run_shell` in the workspace at `root`, with `GLANTY_SCRATCH` and `TMPDIR`
/// set for every command to the scratch directory named `scratch` (see
/// `workspace.scratch_prelude`). Runs that share a workspace but not a scratch
/// directory cannot clobber each other's temporary files.
pub fn run_shell_scoped(root: String, scratch: String) -> runtime.Tool {
  string_argument_tool(
    "run_shell",
    "Run any shell command in the current workspace. General purpose: use it to reach the network (for example `curl` to fetch a URL such as weather or web data), inspect files and the system, or chain several steps into one command. $GLANTY_SCRATCH (also $TMPDIR) is a scratch directory private to this run: put temporary files there, never at fixed paths such as /tmp/out.txt. "
      <> shell_limits,
    "command",
    fn(command) {
      workspace.run_shell_in(
        root,
        workspace.scratch_prelude(scratch) <> command,
        shell_silence,
      )
    },
  )
}

/// `tools` with `run_shell`, if there is one, replaced in place by one with a
/// fresh scratch directory in the workspace at `root`. Called once per turn,
/// it gives every turn its own, so turns of different conversations running
/// at the same time do not share temporary files.
pub fn with_fresh_scratch(
  tools: List(runtime.Tool),
  root: String,
) -> List(runtime.Tool) {
  case list.any(tools, fn(tool) { tool.definition.name == "run_shell" }) {
    False -> tools
    True -> {
      let shell = run_shell_scoped(root, workspace.new_scratch(root))
      list.map(tools, fn(tool) {
        case tool.definition.name {
          "run_shell" -> shell
          _ -> tool
        }
      })
    }
  }
}

@target(erlang)
/// How long a command may go without output before it is stopped.
///
/// On Erlang a turn does not wait for a slow command: after a while it is told
/// the command is still running and moves on, and the output arrives later.
/// That is what lets the command itself take minutes.
const shell_silence = 600_000

@target(erlang)
const shell_limits =
  "A command that takes longer than 30 seconds keeps running in the background: you are told it is still running, and its output arrives later as a background_result. Commands are stopped after 10 minutes without output; output is limited to 64 KiB."

@target(javascript)
/// Node has no background work, so a command blocks the turn and is kept
/// short.
const shell_silence = 30_000

@target(javascript)
const shell_limits = "Commands have a 30 second timeout and 64 KiB output limit."

pub fn write_file() -> runtime.Tool {
  write_file_in(workspace.current)
}

pub fn write_file_in(root: String) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "write_file",
      description: "Write UTF-8 text to a file in the current workspace, creating parent directories.",
      parameters: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(parse(arguments))
      use path <- result.try(string_field(arguments, "path"))
      use contents <- result.try(write_contents(arguments))
      workspace.write_file_in(root, path, contents)
      |> result.map_error(core.ToolFailed)
    },
  )
}

/// The text `write_file` writes: `content`, as the schema says, or else
/// `contents`, the name the schema once had and that models keep sending.
fn write_contents(
  arguments: glanty_value.Value,
) -> Result(String, core.ToolFailure) {
  case field(arguments, "content"), field(arguments, "contents") {
    Error(_), Ok(_) -> string_field(arguments, "contents")
    _, _ -> string_field(arguments, "content")
  }
}

fn string_argument_tool(
  name: String,
  description: String,
  argument: String,
  action: fn(String) -> Result(String, String),
) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name:,
      description:,
      parameters: "{\"type\":\"object\",\"properties\":{\""
        <> argument
        <> "\":{\"type\":\"string\"}},\"required\":[\""
        <> argument
        <> "\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(parse(arguments))
      use argument <- result.try(string_field(arguments, argument))
      action(argument) |> result.map_error(core.ToolFailed)
    },
  )
}

fn string_field(
  arguments: glanty_value.Value,
  name: String,
) -> Result(String, core.ToolFailure) {
  use field <- result.try(field(arguments, name))
  case field {
    glanty_value.Text(text) -> Ok(text)
    _ -> Error(core.InvalidArguments(name <> " must be a string"))
  }
}

/// Add a list of numbers.
pub fn sum() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "sum",
      description: "Add a list of numbers and return the total.",
      parameters: "{\"type\":\"object\",\"properties\":{\"numbers\":{\"type\":\"array\",\"items\":{\"type\":\"number\"}}},\"required\":[\"numbers\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(parse(arguments))
      use numbers <- result.try(field(arguments, "numbers"))
      case numbers {
        glanty_value.Array(values) ->
          values
          |> list.try_fold(0.0, add)
          |> result.map(render)
        _ -> Error(core.InvalidArguments("numbers must be an array"))
      }
    },
  )
}

/// Count the words and characters of a text.
pub fn word_count() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "word_count",
      description: "Count the words and the characters of a text.",
      parameters: "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(parse(arguments))
      use text <- result.try(field(arguments, "text"))
      case text {
        glanty_value.Text(text) ->
          Ok(
            int.to_string(list.length(words(text)))
            <> " words, "
            <> int.to_string(string.length(text))
            <> " characters",
          )
        _ -> Error(core.InvalidArguments("text must be a string"))
      }
    },
  )
}

fn add(
  total: Float,
  entry: glanty_value.Value,
) -> Result(Float, core.ToolFailure) {
  case entry {
    glanty_value.Integer(number) -> Ok(total +. int.to_float(number))
    glanty_value.Number(number) -> Ok(total +. number)
    _ -> Error(core.InvalidArguments("numbers must all be numbers"))
  }
}

fn words(text: String) -> List(String) {
  text
  |> string.split(" ")
  |> list.filter(fn(word) { word != "" })
}

fn parse(arguments: String) -> Result(glanty_value.Value, core.ToolFailure) {
  glanty_value.parse(arguments)
  |> result.map_error(core.InvalidArguments)
}

fn field(
  arguments: glanty_value.Value,
  name: String,
) -> Result(glanty_value.Value, core.ToolFailure) {
  case arguments {
    glanty_value.Object(entries) ->
      list.key_find(entries, name)
      |> result.replace_error(core.InvalidArguments("missing field " <> name))
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}

/// Whole totals read better without a trailing `.0`.
fn render(total: Float) -> String {
  let rounded = float.round(total)
  case int.to_float(rounded) == total {
    True -> int.to_string(rounded)
    False -> float.to_string(total)
  }
}

/// `base` with the tools of the connectors and services read again.
///
/// Those tools come from `connectors.json` and the environment, and a running
/// bot would otherwise keep the set it had at launch: a tool added to the
/// configuration, or a source whose token arrived later, stayed invisible until
/// a restart. Reading the file is cheap, so every turn does it. A tool of the
/// same name is replaced rather than duplicated, and MCP tools are untouched,
/// because reaching a server is IO that a turn should not pay for.
///
/// `run_shell` gets a fresh scratch directory as well (`with_fresh_scratch`),
/// so each turn has its own. That assumes the workspace is the current
/// directory, as it is for the one agent that refreshes, the Telegram bot.
pub fn refreshed(
  base: List(runtime.Tool),
) -> #(List(runtime.Tool), List(String)) {
  let #(from_connectors, connector_warnings) = connector_tools.tools()
  let #(from_services, service_warnings) = service_tools.tools()
  let #(from_nango, nango_warnings) = nango_tools.tools()
  #(
    replace_named(
      with_fresh_scratch(base, workspace.current),
      list.flatten([from_connectors, from_services, from_nango]),
    ),
    list.flatten([connector_warnings, service_warnings, nango_warnings]),
  )
}

/// `base` without any tool named like one of `fresh`, followed by `fresh`.
pub fn replace_named(
  base: List(runtime.Tool),
  fresh: List(runtime.Tool),
) -> List(runtime.Tool) {
  let names = list.map(fresh, fn(tool) { tool.definition.name })
  let kept =
    list.filter(base, fn(tool) { !list.contains(names, tool.definition.name) })
  list.append(kept, fresh)
}
