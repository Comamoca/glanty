//// Tools that operate things outside the machine, from the connectors.
////
//// Today that is Nature Remo. Reading is the watcher's job and needs no tool;
//// these change the house, so they are offered to the model only when
//// `connectors.json` opts in with a `control` section, and then only for the
//// ids and temperatures it lists. The fence is enforced by
//// `glanty_connectors/remo`, not by asking the model to behave: a refused call
//// comes back as a tool failure the model can read.
////
//// With no configuration file at the default path, or one that does not opt
//// in, there are no tools and no warning: that is the usual state. A file that
//// does not load, or a credential that is missing, is warned about at startup
//// (see `warnings`), and `glanty_agent --describe` says the same per group.

import glanty/core
import glanty/runtime
import glanty_connectors/config
import glanty_connectors/remo
import glanty_llm.{type HttpRequest, type HttpResponse}
import glanty_llm/host
import glanty_value
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

/// The tools, and the warnings about the configuration.
///
/// This is the one place the configuration's problems are reported, for the
/// tools here and for `service_tools`, which reads the same file: a file that
/// does not load (every connector and service tool is then off), a source or a
/// section switched off for a missing credential, and a file that was named in
/// `GLANTY_CONNECTORS_CONFIG` but is not there.
pub fn tools() -> #(List(runtime.Tool), List(String)) {
  let loaded = load()
  case loaded {
    Loaded(_, parsed) -> #(from_config(parsed, host.send), warnings(loaded))
    _ -> #([], warnings(loaded))
  }
}

/// What came of reading the configuration.
pub type Loaded {
  /// No file, at the default path. Connectors are off, which is the usual
  /// state, so there is nothing to warn about.
  Absent(path: String)
  /// No file, at a path someone set on purpose.
  Missing(path: String, variable: String)
  Unreadable(path: String, reason: String)
  Invalid(path: String, reason: String)
  Loaded(path: String, config: config.Config)
}

/// Read and parse the configuration, without running any `token_command`.
pub fn load() -> Loaded {
  let path = config_path()
  case simplifile.read(path) {
    Error(simplifile.Enoent) ->
      case configured_path() {
        "" -> Absent(path)
        _ -> Missing(path, config_variable)
      }
    Error(error) -> Unreadable(path, simplifile.describe_error(error))
    Ok(document) ->
      case config.parse_with(document, host.getenv, not_needed) {
        Error(reason) -> Invalid(path, reason)
        Ok(parsed) -> Loaded(path, parsed)
      }
  }
}

/// The lines worth printing at startup for a loaded configuration.
pub fn warnings(loaded: Loaded) -> List(String) {
  let prefix = fn(path) { "connectors config " <> path <> ": " }
  case loaded {
    Absent(_) -> []
    Missing(path, variable) -> [
      prefix(path)
      <> "not found ("
      <> variable
      <> " points here); connector and service tools are off",
    ]
    Unreadable(path, reason) -> [
      prefix(path)
      <> "could not be read: "
      <> reason
      <> "; connector and service tools are off",
    ]
    Invalid(path, reason) -> [
      prefix(path) <> reason <> "; connector and service tools are off",
    ]
    Loaded(path, parsed) ->
      list.map(parsed.warnings, fn(warning) { prefix(path) <> warning })
  }
}

/// The variable that moves the configuration.
pub const config_variable = "GLANTY_CONNECTORS_CONFIG"

/// Where the configuration is read from when the variable is unset.
pub const default_config_path = ".glanty/connectors.json"

/// These tools never read a source's token_command, so it is not run: starting
/// `gh` on every launch of the agent would be work for nothing. The value is a
/// placeholder that nothing here uses.
fn not_needed(_command: String) -> Result(String, String) {
  Ok("unused")
}

/// Where the configuration is read from.
pub fn config_path() -> String {
  case configured_path() {
    "" -> default_config_path
    path -> path
  }
}

fn configured_path() -> String {
  string.trim(host.getenv(config_variable))
}

/// Build the tools for a parsed configuration, with `send` as the transport.
/// Split from `tools` so a test can run them against a canned answer.
pub fn from_config(
  parsed: config.Config,
  send: fn(HttpRequest) -> Result(HttpResponse, String),
) -> List(runtime.Tool) {
  list.flat_map(parsed.sources, fn(source) {
    case source {
      config.Remo(token, _, Some(control)) -> remo_tools(token, control, send)
      _ -> []
    }
  })
}

fn remo_tools(
  token: String,
  control: remo.Control,
  send: fn(HttpRequest) -> Result(HttpResponse, String),
) -> List(runtime.Tool) {
  let act = fn(request: Result(HttpRequest, String), done: String) {
    use request <- result.try(
      request |> result.map_error(core.InvalidArguments),
    )
    use response <- result.try(
      send(request) |> result.map_error(core.ToolFailed),
    )
    case response.status {
      status if status >= 200 && status < 300 -> Ok(done)
      status ->
        Error(core.ToolFailed(
          "Nature Remo answered "
          <> int.to_string(status)
          <> ": "
          <> response.body,
        ))
    }
  }
  [
    tool(
      "remo_list",
      "List the Nature Remo appliances and their signals, marking which ones you are allowed to operate. Call this first to find ids.",
      "{\"type\":\"object\",\"properties\":{}}",
      fn(_) {
        use response <- result.try(
          send(remo.controls_request(token))
          |> result.map_error(core.ToolFailed),
        )
        remo.read_controls(response, control)
        |> result.map_error(core.ToolFailed)
      },
    ),
    tool(
      "remo_send_signal",
      "Send one learned remote signal (a TV, a fan, a light) through Nature Remo. Only signals marked [allowed] by remo_list will work.",
      "{\"type\":\"object\",\"properties\":{\"signal_id\":{\"type\":\"string\"}},\"required\":[\"signal_id\"]}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use id <- result.try(text(args, "signal_id"))
        act(remo.send_signal(token, control, id), "sent signal " <> id)
      },
    ),
    tool(
      "remo_set_aircon",
      "Turn an air conditioner on or off, or change its settings, through Nature Remo. power is \"on\" or \"off\". With power on you may give mode (cool, warm, dry, blow, auto), temperature (whole degrees, limited to the configured range) and volume (auto or 1-10). Omitted settings stay as they were.",
      "{\"type\":\"object\",\"properties\":{\"appliance_id\":{\"type\":\"string\"},\"power\":{\"type\":\"string\",\"enum\":[\"on\",\"off\"]},\"mode\":{\"type\":\"string\"},\"temperature\":{\"type\":\"integer\"},\"volume\":{\"type\":\"string\"}},\"required\":[\"appliance_id\",\"power\"]}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use id <- result.try(text(args, "appliance_id"))
        use power <- result.try(text(args, "power"))
        use change <- result.try(case power {
          "off" -> Ok(remo.AirconOff)
          "on" ->
            Ok(remo.AirconOn(
              mode: optional_text(args, "mode"),
              temperature: optional_int(args, "temperature"),
              volume: optional_text(args, "volume"),
            ))
          _ -> Error(core.InvalidArguments("power must be on or off"))
        })
        act(
          remo.set_aircon(token, control, id, change),
          "air conditioner " <> id <> " set: " <> power,
        )
      },
    ),
    tool(
      "remo_light",
      "Press a button on a Nature Remo light appliance: on, off, on-100, on-favorite, night, bright-up or bright-down.",
      "{\"type\":\"object\",\"properties\":{\"appliance_id\":{\"type\":\"string\"},\"button\":{\"type\":\"string\"}},\"required\":[\"appliance_id\",\"button\"]}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use id <- result.try(text(args, "appliance_id"))
        use button <- result.try(text(args, "button"))
        act(
          remo.light(token, control, id, button),
          "light " <> id <> ": " <> button,
        )
      },
    ),
  ]
}

fn tool(
  name: String,
  description: String,
  parameters: String,
  run: runtime.ToolImpl,
) -> runtime.Tool {
  runtime.Tool(core.ToolDefinition(name:, description:, parameters:), run)
}

fn parse(arguments: String) -> Result(glanty_value.Value, core.ToolFailure) {
  glanty_value.parse(arguments) |> result.map_error(core.InvalidArguments)
}

fn entry(args: glanty_value.Value, name: String) -> Option(glanty_value.Value) {
  case args {
    glanty_value.Object(entries) ->
      list.key_find(entries, name) |> option.from_result
    _ -> None
  }
}

fn text(
  args: glanty_value.Value,
  name: String,
) -> Result(String, core.ToolFailure) {
  case entry(args, name) {
    Some(glanty_value.Text(value)) -> Ok(value)
    _ -> Error(core.InvalidArguments(name <> " must be a string"))
  }
}

fn optional_text(args: glanty_value.Value, name: String) -> Option(String) {
  case entry(args, name) {
    Some(glanty_value.Text(value)) -> Some(value)
    _ -> None
  }
}

fn optional_int(args: glanty_value.Value, name: String) -> Option(Int) {
  case entry(args, name) {
    Some(glanty_value.Integer(value)) -> Some(value)
    Some(glanty_value.Number(value)) -> Some(float.round(value))
    _ -> None
  }
}
