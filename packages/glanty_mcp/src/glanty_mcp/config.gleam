//// Which MCP servers to talk to, and how to reach them.
////
//// The parsing is pure: reading the file belongs to whoever owns the host, the
//// way `glanty_agent/settings` keeps `from_environment` separate from the
//// functions under it.
////
//// The format is the one Claude Desktop and Claude Code use, so a configuration
//// that already exists can be pointed at without being rewritten:
////
//// ```json
//// {
////   "mcpServers": {
////     "fs":     { "command": "npx", "args": ["-y", "server-filesystem", "."] },
////     "github": { "url": "https://example.com/mcp/", "headers": { "Authorization": "Bearer ..." } }
////   }
//// }
//// ```

import glanty_value.{type Value}
import gleam/list
import gleam/result
import gleam/string

/// One configured server.
///
/// `name` is the key it was configured under. It is what namespaces the tools
/// and what routes a call back here, so two servers may not share one.
pub type Server {
  Server(name: String, transport: Transport)
}

/// How to reach a server.
pub type Transport {
  /// A child process spoken to over its standard input and output. The common
  /// case, and the one that needs a process to own the pipes.
  Stdio(command: String, arguments: List(String), env: List(#(String, String)))
  /// Streamable HTTP. `headers` carries whatever the endpoint wants, such as an
  /// Authorization header.
  Http(url: String, headers: List(#(String, String)))
}

pub type Error {
  /// The document is not JSON.
  NotJson(reason: String)
  /// The document is JSON but not a configuration.
  NotAConfiguration(reason: String)
  /// One server's entry says neither how to start it nor where to reach it.
  UnreachableServer(name: String)
  /// Two servers were configured under one name, so a tool call could not be
  /// routed to either.
  DuplicateServer(name: String)
}

/// Read a configuration document.
///
/// An empty document, or one with no servers, is not an error: it is how MCP
/// stays switched off.
pub fn parse(document: String) -> Result(List(Server), Error) {
  case string.trim(document) {
    "" -> Ok([])
    document -> {
      use tree <- result.try(
        glanty_value.parse(document) |> result.map_error(NotJson),
      )
      use entries <- result.try(servers_of(tree))
      use servers <- result.try(list.try_map(entries, server_of))
      use _ <- result.try(no_duplicates(servers))
      // Sorted by name, because the configuration cannot settle the order: a
      // JSON object is unordered and the tree holds its entries in whatever
      // order a Dict gave them, which differs between Erlang and JavaScript.
      // The order decides which of two colliding tool names keeps it, so it
      // has to be one both targets agree on.
      Ok(
        list.sort(servers, fn(left, right) {
          string.compare(left.name, right.name)
        }),
      )
    }
  }
}

/// The servers in the order they were configured.
fn servers_of(tree: Value) -> Result(List(#(String, Value)), Error) {
  case field(tree, "mcpServers") {
    glanty_value.Object(entries) -> Ok(entries)
    glanty_value.Null ->
      case tree {
        // A document that is already the server map, without the wrapper.
        glanty_value.Object(entries) -> Ok(entries)
        _ ->
          Error(NotAConfiguration("expected an object with an mcpServers field"))
      }
    _ -> Error(NotAConfiguration("mcpServers must be an object"))
  }
}

fn server_of(entry: #(String, Value)) -> Result(Server, Error) {
  let #(name, settings) = entry
  case name {
    "" -> Error(NotAConfiguration("a server was configured without a name"))
    _ ->
      // A command wins over a url: an entry carrying both is ambiguous, and
      // stdio is what such an entry almost always means.
      case text(field(settings, "command")), text(field(settings, "url")) {
        "", "" -> Error(UnreachableServer(name))
        "", url ->
          Ok(Server(
            name: name,
            transport: Http(
              url: url,
              headers: pairs(field(settings, "headers")),
            ),
          ))
        command, _ ->
          Ok(Server(
            name: name,
            transport: Stdio(
              command: command,
              arguments: strings(field(settings, "args")),
              env: pairs(field(settings, "env")),
            ),
          ))
      }
  }
}

/// Names route tool calls, so a duplicate would send a call to whichever server
/// happened to be found first.
fn no_duplicates(servers: List(Server)) -> Result(Nil, Error) {
  case servers {
    [] -> Ok(Nil)
    [server, ..rest] ->
      case list.any(rest, fn(other) { other.name == server.name }) {
        True -> Error(DuplicateServer(server.name))
        False -> no_duplicates(rest)
      }
  }
}

/// Render an error as one line.
pub fn error_to_string(error: Error) -> String {
  case error {
    NotJson(reason:) -> "the mcp configuration is not json: " <> reason
    NotAConfiguration(reason:) ->
      "the mcp configuration is unreadable: " <> reason
    UnreachableServer(name:) ->
      "mcp server " <> name <> " has neither a command nor a url"
    DuplicateServer(name:) -> "mcp server " <> name <> " is configured twice"
  }
}

// --- Reading a tree ---------------------------------------------------------

fn field(value: Value, name: String) -> Value {
  case value {
    glanty_value.Object(entries) ->
      case list.key_find(entries, name) {
        Ok(found) -> found
        Error(Nil) -> glanty_value.Null
      }
    _ -> glanty_value.Null
  }
}

fn text(value: Value) -> String {
  case value {
    glanty_value.Text(text) -> string.trim(text)
    _ -> ""
  }
}

/// A list of strings, skipping anything that is not one rather than failing:
/// one odd entry in `args` should not switch a whole server off.
fn strings(value: Value) -> List(String) {
  case value {
    glanty_value.Array(values) ->
      list.filter_map(values, fn(value) {
        case value {
          glanty_value.Text(text) -> Ok(text)
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
}

/// A string map, as `headers` and `env` are given.
fn pairs(value: Value) -> List(#(String, String)) {
  case value {
    glanty_value.Object(entries) ->
      list.filter_map(entries, fn(entry) {
        case entry.1 {
          glanty_value.Text(text) -> Ok(#(entry.0, text))
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
}
