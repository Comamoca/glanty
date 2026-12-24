//// Nango Proxy tools. The only reachable connections are the aliases explicitly
//// listed in `.glanty/nango.json`; the Nango API key stays in the environment.
//// Mutating methods are exposed because this file is an explicit opt-in.

import glanty/core
import glanty/runtime
import glanty_llm.{type HttpRequest, type HttpResponse, HttpRequest}
import glanty_llm/host
import glanty_value
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

pub type Destination {
  Destination(alias: String, integration_id: String, connection_id: String)
}

pub type Config {
  Config(api_key: String, destinations: List(Destination))
}

pub const config_variable = "GLANTY_NANGO_CONFIG"

pub const default_config_path = ".glanty/nango.json"

/// Read the optional configuration and report problems without exposing secrets.
pub fn tools() -> #(List(runtime.Tool), List(String)) {
  let path = config_path()
  case simplifile.read(path) {
    Error(simplifile.Enoent) ->
      case string.trim(host.getenv(config_variable)) {
        "" -> #([], [])
        _ -> #([], [
          "Nango config " <> path <> " does not exist; Nango tools are off",
        ])
      }
    Error(error) -> #([], [
      "Nango config "
      <> path
      <> " could not be read: "
      <> simplifile.describe_error(error)
      <> "; Nango tools are off",
    ])
    Ok(document) ->
      case parse(document, host.getenv("NANGO_API_KEY")) {
        Error(reason) -> #([], ["Nango config " <> path <> ": " <> reason])
        Ok(config) -> #(
          from_config(config, host.send),
          case config.destinations {
            [] -> [
              "Nango config "
              <> path
              <> " lists no connections; Nango tools are off",
            ]
            _ -> []
          },
        )
      }
  }
}

pub fn config_path() -> String {
  case string.trim(host.getenv(config_variable)) {
    "" -> default_config_path
    path -> path
  }
}

/// Pure config parsing for tests. The API key is passed in, never stored on disk.
pub fn parse(document: String, api_key: String) -> Result(Config, String) {
  use raw <- result.try(
    json.parse(document, raw_config())
    |> result.map_error(glanty_value.describe),
  )
  use _ <- result.try(case string.trim(api_key) {
    "" ->
      Error(
        "environment variable NANGO_API_KEY is not set; Nango tools are off",
      )
    _ -> Ok(Nil)
  })
  use _ <- result.try(validate_aliases(raw.destinations))
  Ok(Config(string.trim(api_key), raw.destinations))
}

type RawConfig {
  RawConfig(destinations: List(Destination))
}

fn raw_config() -> decode.Decoder(RawConfig) {
  use destinations <- decode.field("connections", decode.list(destination()))
  decode.success(RawConfig(destinations))
}

fn destination() -> decode.Decoder(Destination) {
  use alias <- decode.field("name", decode.string)
  use integration <- decode.field("integration_id", decode.string)
  use connection <- decode.field("connection_id", decode.string)
  decode.success(Destination(alias, integration, connection))
}

fn validate_aliases(destinations: List(Destination)) -> Result(Nil, String) {
  case
    list.any(destinations, fn(item) {
      string.trim(item.alias) == ""
      || string.trim(item.integration_id) == ""
      || string.trim(item.connection_id) == ""
      || string.contains(string.lowercase(item.integration_id), "replace_with")
      || string.contains(string.lowercase(item.connection_id), "replace_with")
      || unsafe_header(item.integration_id)
      || unsafe_header(item.connection_id)
    })
  {
    True ->
      Error(
        "connection names and IDs must be real, non-empty values; IDs cannot contain line breaks or REPLACE_WITH placeholders",
      )
    False ->
      case has_duplicate_aliases(destinations) {
        True -> Error("connection names in \"connections\" must be unique")
        False -> Ok(Nil)
      }
  }
}

fn unsafe_header(value: String) -> Bool {
  string.contains(value, "\n") || string.contains(value, "\r")
}

fn has_duplicate_aliases(destinations: List(Destination)) -> Bool {
  case destinations {
    [] -> False
    [first, ..rest] ->
      list.any(rest, fn(item) { item.alias == first.alias })
      || has_duplicate_aliases(rest)
  }
}

pub fn from_config(
  config: Config,
  send: fn(HttpRequest) -> Result(HttpResponse, String),
) -> List(runtime.Tool) {
  case config.destinations {
    [] -> []
    _ -> [proxy_tool(config, send)]
  }
}

fn proxy_tool(
  config: Config,
  send: fn(HttpRequest) -> Result(HttpResponse, String),
) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "nango_proxy_request",
      description: "Send an HTTP request to an explicitly configured OAuth connection through Nango Proxy. This can change or delete data. Choose a connection alias from the configured list, a provider API path beginning with /, and method GET, POST, PUT, PATCH or DELETE. Body must be valid JSON when provided. Only use the requested operation; confirm with the user before consequential or irreversible changes.",
      parameters: "{\"type\":\"object\",\"properties\":{\"connection\":{\"type\":\"string\"},\"method\":{\"type\":\"string\",\"enum\":[\"GET\",\"POST\",\"PUT\",\"PATCH\",\"DELETE\"]},\"path\":{\"type\":\"string\"},\"body\":{\"type\":\"string\",\"description\":\"Optional JSON request body, encoded as a string\"}},\"required\":[\"connection\",\"method\",\"path\"]}",
    ),
    run: fn(arguments) {
      use args <- result.try(parse_arguments(arguments))
      use alias <- result.try(text(args, "connection"))
      use destination <- result.try(find_destination(config.destinations, alias))
      use method <- result.try(
        text(args, "method") |> result.map(string.uppercase),
      )
      use _ <- result.try(validate_method(method))
      use path <- result.try(text(args, "path"))
      use _ <- result.try(validate_path(path))
      use body <- result.try(optional_text(args, "body"))
      use _ <- result.try(validate_body(method, body))
      use encoded_body <- result.try(encode_body(body))
      let request =
        HttpRequest(
          method: method,
          url: "https://api.nango.dev/proxy" <> path,
          headers: [
            #("authorization", "Bearer " <> config.api_key),
            #("provider-config-key", destination.integration_id),
            #("connection-id", destination.connection_id),
            #("content-type", "application/json"),
          ],
          body: encoded_body,
        )
      use response <- result.try(
        send(request) |> result.map_error(core.ToolFailed),
      )
      case response.status >= 200 && response.status < 300 {
        True ->
          Ok(
            "Nango Proxy returned HTTP "
            <> int.to_string(response.status)
            <> ": "
            <> clip(response.body),
          )
        False ->
          Error(core.ToolFailed(
            "Nango Proxy returned HTTP "
            <> int.to_string(response.status)
            <> ": "
            <> clip(response.body),
          ))
      }
    },
  )
}

fn find_destination(
  destinations: List(Destination),
  alias: String,
) -> Result(Destination, core.ToolFailure) {
  case list.find(destinations, fn(item) { item.alias == alias }) {
    Ok(found) -> Ok(found)
    Error(Nil) ->
      Error(core.InvalidArguments(
        "connection must be one of the configured aliases",
      ))
  }
}

fn validate_method(method: String) -> Result(Nil, core.ToolFailure) {
  case method {
    "GET" | "POST" | "PUT" | "PATCH" | "DELETE" -> Ok(Nil)
    _ ->
      Error(core.InvalidArguments(
        "method must be GET, POST, PUT, PATCH or DELETE",
      ))
  }
}

/// Paths stay on the fixed Nango Proxy origin and cannot escape to another URL.
fn validate_path(path: String) -> Result(Nil, core.ToolFailure) {
  let segments = string.split(path, "/")
  let bad_segment = list.any(segments, fn(part) { part == ".." || part == "." })
  let has_control =
    list.any(string.to_graphemes(path), fn(char) {
      char == "\n"
      || char == "\r"
      || char == "\\"
      || char == " "
      || char == "\t"
    })
  case
    string.starts_with(path, "/")
    && !string.starts_with(path, "//")
    && !bad_segment
    && !has_control
    && !string.contains(path, "#")
    && string.length(path) <= 2048
  {
    True -> Ok(Nil)
    False ->
      Error(core.InvalidArguments(
        "path must be a relative API path beginning with /, without dot segments, fragments, whitespace or backslashes (max 2048 characters)",
      ))
  }
}

fn validate_body(
  method: String,
  body: Option(String),
) -> Result(Nil, core.ToolFailure) {
  case method, body {
    "GET", Some(value) ->
      case string.trim(value) != "" {
        True ->
          Error(core.InvalidArguments("GET requests cannot include a body"))
        False -> Ok(Nil)
      }
    _, _ -> Ok(Nil)
  }
}

fn encode_body(body: Option(String)) -> Result(String, core.ToolFailure) {
  case body {
    None | Some("") -> Ok("")
    Some(document) ->
      case glanty_value.parse(document) {
        Ok(value) -> Ok(json.to_string(glanty_value.to_json(value)))
        Error(reason) ->
          Error(core.InvalidArguments("body must be valid JSON: " <> reason))
      }
  }
}

fn parse_arguments(
  arguments: String,
) -> Result(glanty_value.Value, core.ToolFailure) {
  glanty_value.parse(arguments) |> result.map_error(core.InvalidArguments)
}

fn field(
  args: glanty_value.Value,
  name: String,
) -> Result(glanty_value.Value, core.ToolFailure) {
  case args {
    glanty_value.Object(entries) ->
      list.key_find(entries, name)
      |> result.map_error(fn(_) {
        core.InvalidArguments("missing field " <> name)
      })
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}

fn text(
  args: glanty_value.Value,
  name: String,
) -> Result(String, core.ToolFailure) {
  use value <- result.try(field(args, name))
  case value {
    glanty_value.Text(value) -> Ok(value)
    _ -> Error(core.InvalidArguments(name <> " must be a string"))
  }
}

fn optional_text(
  args: glanty_value.Value,
  name: String,
) -> Result(Option(String), core.ToolFailure) {
  case args {
    glanty_value.Object(entries) ->
      case list.key_find(entries, name) {
        Error(Nil) -> Ok(None)
        Ok(glanty_value.Text(value)) -> Ok(Some(value))
        Ok(_) -> Error(core.InvalidArguments(name <> " must be a string"))
      }
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}

fn clip(value: String) -> String {
  case string.length(value) > 12_000 {
    True -> string.slice(value, 0, 12_000) <> "… [response clipped]"
    False -> value
  }
}
