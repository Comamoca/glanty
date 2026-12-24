//// `glanty_agent --describe`: what this build is and which tools it offers.
////
//// An agent that wants to know its own tools should not have to disassemble
//// `.beam` files to find out, and a configuration mistake should not look the
//// same as a tool that was never asked for. This prints the version, the tools
//// the model is offered, every optional group with the reason it is off, and
//// which files and variables were read.
////
//// It is cheap and changes nothing: the configuration files are read, the
//// `gws` lookup is `command -v`, and no token command is run. The MCP servers
//// are listed but not contacted unless `--mcp` is also given, because reaching
//// one can start a process.
////
//// Everything that decides what to print is a pure function over what was
//// read, so the tests drive it without a disk.

@target(erlang)
import glanty/runtime
import glanty_agent/connector_tools.{
  type Loaded, Absent, Invalid, Loaded, Missing, Unreadable,
}
@target(erlang)
import glanty_agent/mcp
@target(erlang)
import glanty_agent/nango_tools
import glanty_agent/service_tools
@target(erlang)
import glanty_agent/tools
import glanty_connectors/config
import glanty_connectors/spotify
@target(erlang)
import glanty_llm/host
import glanty_mcp
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
@target(erlang)
import simplifile

/// Whether an optional group of tools is offered.
pub type Status {
  On
  Off(reason: String)
}

/// A set of tools that comes and goes together.
pub type Group {
  Group(name: String, tools: List(String), status: Status)
}

/// What the MCP servers turned out to be.
pub type Mcp {
  /// The configuration could not be read.
  McpBroken(path: String, reason: String)
  /// Servers that were not contacted.
  McpListed(path: String, servers: List(String))
  /// Servers that were contacted: the tools they gave and one warning line per
  /// server that could not be reached.
  McpProbed(
    path: String,
    servers: List(String),
    tools: List(String),
    warnings: List(String),
  )
}

/// Everything `--describe` prints.
pub type Report {
  Report(
    version: String,
    build: Option(String),
    /// The names of the tools the model is offered, in order.
    exposed: List(String),
    /// The tools that are always there.
    builtin: List(String),
    groups: List(Group),
    /// Files read, each with what came of it.
    files: List(#(String, String)),
    /// Variables read, each with whether it is set. Values are never shown.
    variables: List(#(String, Bool)),
    warnings: List(String),
  )
}

/// The optional groups that come from `connectors.json`. `gws_found` is whether
/// the `gws` command is on the PATH.
pub fn connector_groups(loaded: Loaded, gws_found: Bool) -> List(Group) {
  let names = group_names()
  case loaded {
    Loaded(path, parsed) -> [
      Group("status snapshot", names.snapshot, On),
      Group("twitter (nitter)", names.nitter, case has_nitter(parsed) {
        True -> On
        False ->
          Off(
            "no {\"type\": \"nitter\", \"instance\": ..., \"handles\": [...]} source in "
            <> path,
          )
      }),
      Group("spotify", names.spotify, spotify_status(path, parsed)),
      Group(
        "spotify playback",
        names.playback,
        case spotify_status(path, parsed), parsed.spotify_control {
          On, Some(_) -> On
          On, None ->
            Off("no \"control\" object in the \"spotify\" section of " <> path)
          Off(_), _ -> Off("needs the spotify group, which is off")
        },
      ),
      Group("google (gws)", names.gws, case parsed.gws, gws_found {
        True, True -> On
        True, False ->
          Off("\"gws\" is true but the gws command is not on the PATH")
        False, _ ->
          Off(
            "\"gws\": true is not set at the top level of "
            <> path
            <> " (it is a switch, not a source)",
          )
      }),
      Group("nature remo", names.remo, remo_status(path, parsed)),
    ]
    other -> {
      let reason = unloaded_reason(other)
      [
        Group("status snapshot", names.snapshot, Off(reason)),
        Group("twitter (nitter)", names.nitter, Off(reason)),
        Group("spotify", names.spotify, Off(reason)),
        Group("spotify playback", names.playback, Off(reason)),
        Group("google (gws)", names.gws, Off(reason)),
        Group("nature remo", names.remo, Off(reason)),
      ]
    }
  }
}

fn unloaded_reason(loaded: Loaded) -> String {
  case loaded {
    Absent(path) ->
      "no connectors config at "
      <> path
      <> " (create it, or set "
      <> connector_tools.config_variable
      <> ")"
    Missing(path, variable) ->
      path <> " (from " <> variable <> ") does not exist"
    Unreadable(path, reason) -> path <> " could not be read: " <> reason
    Invalid(path, reason) -> path <> " does not load: " <> reason
    Loaded(..) -> ""
  }
}

fn has_nitter(parsed: config.Config) -> Bool {
  list.any(parsed.sources, fn(source) {
    case source {
      config.Nitter(..) -> True
      _ -> False
    }
  })
}

fn spotify_status(path: String, parsed: config.Config) -> Status {
  case parsed.spotify {
    Some(_) -> On
    None ->
      case switched_off(parsed, "spotify") {
        Some(warning) -> Off(warning)
        None ->
          Off(
            "no \"spotify\" section in "
            <> path
            <> " (it names client_id_env, client_secret_env and refresh_token_env, and those variables must be set)",
          )
      }
  }
}

fn remo_status(path: String, parsed: config.Config) -> Status {
  let remos =
    list.filter_map(parsed.sources, fn(source) {
      case source {
        config.Remo(control:, ..) -> Ok(control)
        _ -> Error(Nil)
      }
    })
  case list.any(remos, option.is_some), remos, switched_off(parsed, "remo") {
    True, _, _ -> On
    False, [_, ..], _ ->
      Off("the remo source in " <> path <> " has no \"control\" section")
    False, [], Some(warning) -> Off(warning)
    False, [], None ->
      Off(
        "no {\"type\": \"remo\", \"control\": {...}} source in "
        <> path
        <> " (reading the house is the watcher's job; the tools only operate it)",
      )
  }
}

/// The configuration's own word on why `name` was switched off.
fn switched_off(parsed: config.Config, name: String) -> Option(String) {
  list.find(parsed.warnings, string.starts_with(_, name <> " is switched off"))
  |> option.from_result
}

/// The MCP servers as groups, one per server.
pub fn mcp_groups(found: Mcp) -> List(Group) {
  case found {
    McpBroken(path, reason) -> [
      Group("mcp", [], Off(path <> " does not load: " <> reason)),
    ]
    McpListed(path, []) | McpProbed(path, [], _, _) -> [
      Group("mcp", [], Off("no servers configured in " <> path)),
    ]
    McpListed(_, servers) ->
      list.map(servers, fn(server) {
        Group(
          "mcp " <> server,
          [],
          Off("configured but not contacted; run with --describe --mcp"),
        )
      })
    McpProbed(_, servers, tools, warnings) ->
      list.map(servers, fn(server) {
        let prefix = glanty_mcp.declared_name(server, "")
        let unavailable = "mcp server " <> server <> " is unavailable: "
        Group(
          "mcp " <> server,
          list.filter(tools, string.starts_with(_, prefix)),
          case list.find(warnings, string.starts_with(_, unavailable)) {
            Ok(warning) ->
              Off(
                "unreachable: "
                <> string.drop_start(warning, string.length(unavailable)),
              )
            Error(_) -> On
          },
        )
      })
  }
}

@target(erlang)
fn nango_groups(
  tools: List(runtime.Tool),
  warnings: List(String),
) -> List(Group) {
  let names = list.map(tools, fn(tool) { tool.definition.name })
  case names {
    [] -> [
      Group(
        "Nango REST proxy",
        [],
        Off(case warnings {
          [warning, ..] -> warning
          [] ->
            "no Nango proxy connections configured in "
            <> nango_tools.config_path()
        }),
      ),
    ]
    _ -> [Group("Nango REST proxy", names, On)]
  }
}

type Names {
  Names(
    snapshot: List(String),
    nitter: List(String),
    spotify: List(String),
    playback: List(String),
    gws: List(String),
    remo: List(String),
  )
}

/// The names each group would offer, taken from the tools themselves so the
/// report cannot drift from what is built.
fn group_names() -> Names {
  let none =
    service_tools.Parts(
      nitter: None,
      snapshot: None,
      spotify: None,
      spotify_control: None,
      gws: None,
      send: fn(_) { Error("not sent") },
      now: fn() { 0 },
    )
  let named = fn(parts) {
    service_tools.from_parts(parts) |> list.map(fn(t) { t.definition.name })
  }
  let token = fn() { Ok("") }
  let spotify = named(service_tools.Parts(..none, spotify: Some(token)))
  let remo = case
    config.parse(
      "{\"sources\":[{\"type\":\"remo\",\"token_env\":\"T\",\"control\":{}}]}",
      fn(_) { "t" },
    )
  {
    Ok(parsed) ->
      connector_tools.from_config(parsed, fn(_) { Error("not sent") })
      |> list.map(fn(t) { t.definition.name })
    Error(_) -> []
  }
  Names(
    snapshot: named(service_tools.Parts(..none, snapshot: Some(fn() { "" }))),
    nitter: named(service_tools.Parts(..none, nitter: Some(""))),
    spotify: spotify,
    playback: named(
      service_tools.Parts(
        ..none,
        spotify: Some(token),
        spotify_control: Some(spotify.Control(70)),
      ),
    )
      |> list.filter(fn(name) { !list.contains(spotify, name) }),
    gws: named(service_tools.Parts(..none, gws: Some(fn(_) { Ok("") }))),
    remo: remo,
  )
}

/// The report as text.
pub fn render(report: Report) -> String {
  let lines =
    list.flatten([
      [
        "glanty_agent "
          <> report.version
          <> case report.build {
          Some(build) -> " (build " <> build <> ")"
          None -> ""
        },
        "",
        "tools offered (" <> int.to_string(list.length(report.exposed)) <> "):",
        "  " <> string.join(report.exposed, ", "),
        "",
        "built in (" <> int.to_string(list.length(report.builtin)) <> "): on",
        "",
        "optional groups:",
      ],
      list.flat_map(report.groups, render_group),
      [
        "",
        "the Telegram frontend and glanty_agent.run offer the built-in tools and the groups that are on; the terminal chat and GLANTY_TASK runs offer the built-in tools only.",
        "",
        "files read:",
      ],
      list.map(report.files, fn(file) { "  " <> file.0 <> ": " <> file.1 }),
      ["", "environment variables read (values not shown):"],
      list.map(report.variables, fn(variable) {
        "  "
        <> variable.0
        <> ": "
        <> case variable.1 {
          True -> "set"
          False -> "unset"
        }
      }),
      case report.warnings {
        [] -> []
        warnings -> ["", "startup warnings:", ..list.map(warnings, indent)]
      },
    ])
  string.join(lines, "\n")
}

fn render_group(group: Group) -> List(String) {
  let names = case group.tools {
    [] -> ""
    tools -> " [" <> string.join(tools, ", ") <> "]"
  }
  case group.status {
    On -> ["  " <> group.name <> ": on" <> names]
    Off(reason) -> [
      "  " <> group.name <> ": off" <> names,
      "    why: " <> reason,
    ]
  }
}

fn indent(line: String) -> String {
  "  " <> line
}

/// What came of reading a configuration file, for the "files read" list.
pub fn file_state(loaded: Loaded) -> #(String, String) {
  case loaded {
    Absent(path) -> #(path, "absent")
    Missing(path, _) -> #(path, "missing")
    Unreadable(path, reason) -> #(path, "unreadable: " <> reason)
    Invalid(path, reason) -> #(path, "invalid: " <> reason)
    Loaded(path, _) -> #(path, "loaded")
  }
}

@target(erlang)
/// Print the report. `probe` also connects to the MCP servers.
pub fn main(probe: Bool) -> Nil {
  io.println(render(gather(probe)))
}

@target(javascript)
pub fn main(_probe: Bool) -> Nil {
  io.println("--describe needs the Erlang target")
}

@target(erlang)
fn gather(probe: Bool) -> Report {
  let builtin = list.map(tools.all(), fn(t) { t.definition.name })
  let loaded = connector_tools.load()
  let gws_found = case loaded {
    Loaded(_, parsed) if parsed.gws -> service_tools.gws_on_path()
    _ -> False
  }
  let #(from_connectors, connector_warnings) = connector_tools.tools()
  let #(from_services, service_warnings) = service_tools.tools()
  let #(from_nango, nango_warnings) = nango_tools.tools()
  let found = mcp_found(probe)
  let #(from_mcp, mcp_warnings) = case found {
    McpProbed(tools:, warnings:, ..) -> #(tools, warnings)
    McpBroken(reason:, ..) -> #([], [reason])
    McpListed(..) -> #([], [])
  }
  let connectors_document =
    simplifile.read(connector_tools.config_path()) |> result.unwrap("")
  Report(
    version: version(),
    build: build() |> option.from_result,
    exposed: list.flatten([
      builtin,
      list.map(from_connectors, fn(t) { t.definition.name }),
      list.map(from_services, fn(t) { t.definition.name }),
      list.map(from_nango, fn(t) { t.definition.name }),
      from_mcp,
    ]),
    builtin: builtin,
    groups: list.append(
      list.append(
        connector_groups(loaded, gws_found),
        nango_groups(from_nango, nango_warnings),
      ),
      mcp_groups(found),
    ),
    files: [
      file_state(loaded),
      #(mcp.config_path(), case simplifile.is_file(mcp.config_path()) {
        Ok(True) -> "present"
        _ -> "absent"
      }),
      #(
        nango_tools.config_path(),
        case simplifile.is_file(nango_tools.config_path()) {
          Ok(True) -> "present"
          _ -> "absent"
        },
      ),
    ],
    variables: list.map(
      list.append(
        [
          connector_tools.config_variable,
          "GLANTY_MCP_CONFIG",
          nango_tools.config_variable,
          "NANGO_API_KEY",
          "GLANTY_PROVIDERS_CONFIG",
          "GLANTY_WATCH",
          "GLANTY_TASK",
        ],
        config.env_names(connectors_document),
      ),
      fn(name) { #(name, string.trim(host.getenv(name)) != "") },
    ),
    warnings: list.flatten([
      connector_warnings,
      service_warnings,
      nango_warnings,
      mcp_warnings,
    ]),
  )
}

@target(erlang)
fn mcp_found(probe: Bool) -> Mcp {
  let path = mcp.config_path()
  case mcp.servers() {
    Error(reason) -> McpBroken(path, reason)
    Ok(servers) -> {
      let names = list.map(servers, fn(server) { server.name })
      case probe {
        False -> McpListed(path, names)
        True -> {
          let #(found, warnings) = mcp.tools()
          McpProbed(
            path,
            names,
            list.map(found, fn(t) { t.definition.name }),
            warnings,
          )
        }
      }
    }
  }
}

@target(erlang)
fn version() -> String {
  version_ffi() |> result.unwrap(fallback_version)
}

/// What `gleam.toml` says, for when the application file cannot be read.
const fallback_version = "1.0.0"

@target(erlang)
@external(erlang, "glanty_agent_describe_ffi", "version")
fn version_ffi() -> Result(String, Nil)

@target(erlang)
@external(erlang, "glanty_agent_describe_ffi", "build")
fn build() -> Result(String, Nil)
