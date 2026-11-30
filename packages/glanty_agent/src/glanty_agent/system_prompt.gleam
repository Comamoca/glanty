//// Pluggable sources for the agent's system prompt.
////
//// An agent's identity is explicit. `GLANTY_AGENT_NAME` names it, or failing
//// that the name the frontend learned (a Telegram bot's username, a room
//// agent's name). A named agent reads only variables and the file carrying its
//// own name, so a prompt that belongs to another agent cannot be picked up by
//// accident, even when several agents share one history directory.

import glanty_agent/character_card
import glanty_agent/settings
import glanty_llm
import glanty_llm/host
import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

/// A deferred system prompt loader. Implement this type to source prompts from
/// any storage or service, then pass it to `glanty_agent.run_cli_with`.
pub type SystemPromptSource {
  SystemPromptSource(load: fn() -> Result(String, String))
}

/// Load the prompt from a source.
pub fn load(source: SystemPromptSource) -> Result(String, String) {
  source.load()
}

/// Wrap any prompt-loading function as a source.
pub fn custom(loader: fn() -> Result(String, String)) -> SystemPromptSource {
  SystemPromptSource(loader)
}

/// A prompt held directly as a string.
pub fn text(prompt: String) -> SystemPromptSource {
  custom(fn() { Ok(prompt) })
}

/// Read a UTF-8 prompt from a file.
pub fn file(path: String) -> SystemPromptSource {
  custom(fn() {
    case simplifile.read(from: path) {
      Ok(prompt) -> Ok(prompt)
      Error(error) -> Error(simplifile.describe_error(error))
    }
  })
}

/// Where a resolved prompt came from.
pub type Origin {
  /// The text of an environment variable, named here.
  Variable(name: String)
  /// A file read from this path.
  File(path: String)
  /// The prompt compiled into the program.
  Builtin
  /// The identity file at this path, header stripped.
  AgentFile(path: String)
  /// The built-in prompt, because the agent's own file does not exist here.
  BuiltinNoAgentFile(path: String)
}

/// A prompt together with the facts needed to tell, from a log line, which
/// prompt an agent is running on.
pub type Resolved {
  Resolved(text: String, origin: Origin, sha256: String, bytes: Int)
}

/// A resolved prompt plus the configuration mistakes noticed on the way.
pub type Resolution {
  Resolution(prompt: Resolved, warnings: List(String))
}

/// Describe where a prompt came from: `env:NAME`, `file:/path` or `builtin`.
pub fn describe_origin(origin: Origin) -> String {
  case origin {
    Variable(name) -> "env:" <> name
    File(path) -> "file:" <> path
    Builtin -> "builtin"
    AgentFile(path) -> "file:" <> path
    BuiltinNoAgentFile(path) -> "builtin (no agent file at " <> path <> ")"
  }
}

/// The startup line: `system prompt: source=file:/p sha256=... 5174 bytes`.
pub fn describe(prompt: Resolved) -> String {
  "system prompt: source="
  <> describe_origin(prompt.origin)
  <> " sha256="
  <> prompt.sha256
  <> " "
  <> int.to_string(prompt.bytes)
  <> " bytes"
}

/// Attach the origin, digest and size to a prompt text.
pub fn resolved(text: String, origin: Origin) -> Resolved {
  let bytes = bit_array.from_string(text)
  Resolved(
    text: text,
    origin: origin,
    sha256: crypto.hash(crypto.Sha256, bytes)
      |> bit_array.base16_encode
      |> string.lowercase,
    bytes: bit_array.byte_size(bytes),
  )
}

/// How an agent came by its name.
pub type Derivation {
  /// `GLANTY_AGENT_NAME` said so. Having no prompt is then a startup failure.
  Configured
  /// Learned from the frontend. With no agent file the built-in prompt is used.
  Derived
}

/// Who the agent is and how that was decided.
pub type Identity {
  Identity(name: String, derivation: Derivation)
}

/// Pick the identity: `GLANTY_AGENT_NAME` if set, else the name the frontend
/// learned, else none.
pub fn identity(
  getenv getenv: fn(String) -> String,
  derived derived: Option(String),
) -> Option(Identity) {
  case string.trim(getenv("GLANTY_AGENT_NAME")), derived {
    "", Some(name) ->
      case string.trim(string.replace(name, "@", "")) {
        "" -> None
        name -> Some(Identity(name, Derived))
      }
    "", None -> None
    name, _ -> Some(Identity(name, Configured))
  }
}

/// The environment variable suffix for an agent name: uppercased, with every
/// character that is not a letter or digit replaced by an underscore.
pub fn name_key(name: String) -> String {
  name
  |> string.trim
  |> string.uppercase
  |> string.to_graphemes
  |> list.map(fn(character) {
    case is_alphanumeric(character) {
      True -> character
      False -> "_"
    }
  })
  |> string.concat
}

fn is_alphanumeric(character: String) -> Bool {
  case string.to_utf_codepoints(character) {
    [point] -> {
      let code = string.utf_codepoint_to_int(point)
      { code >= 48 && code <= 57 }
      || { code >= 65 && code <= 90 }
      || { code >= 97 && code <= 122 }
    }
    _ -> False
  }
}

fn is_path_character(character: String) -> Bool {
  character == "-" || character == "_" || is_alphanumeric(character)
}

/// The file an agent's prompt lives in:
/// `<history_directory>/agents/<name>/system_prompt.md`, with the name
/// lowercased. Only letters, digits, `-` and `_` are allowed, so a name can
/// never reach another directory. The characters are kept as they are, so
/// `a-b` and `a_b` stay two agents.
pub fn agent_file(
  history_directory history_directory: String,
  name name: String,
) -> Result(String, String) {
  let valid =
    name != "" && list.all(string.to_graphemes(name), is_path_character)
  case valid {
    True ->
      Ok(
        history_directory
        <> "/agents/"
        <> string.lowercase(name)
        <> "/system_prompt.md",
      )
    False ->
      Error(
        "agent name "
        <> string.inspect(name)
        <> " cannot be used for a prompt file path: use only letters, digits, - and _",
      )
  }
}

/// Split the `---` delimited header off a prompt file. Returns the agent its
/// `agent:` line names and the text after the header.
fn split_header(text: String) -> Result(#(String, String), Nil) {
  case string.split(string.replace(text, "\r\n", "\n"), "\n") {
    ["---", ..rest] -> {
      let #(header, after) = list.split_while(rest, fn(line) { line != "---" })
      case after {
        [_, ..body] -> {
          use name <- result.map(list.find_map(header, agent_line))
          #(name, trim_leading_newlines(string.join(body, "\n")))
        }
        [] -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

fn agent_line(line: String) -> Result(String, Nil) {
  case string.split_once(line, ":") {
    Ok(#(key, value)) ->
      case string.trim(key) {
        "agent" -> Ok(string.trim(value))
        _ -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

fn trim_leading_newlines(text: String) -> String {
  case text {
    "\n" <> rest -> trim_leading_newlines(rest)
    _ -> text
  }
}

const text_variable = "GLANTY_SYSTEM_PROMPT"

const file_variable = "GLANTY_SYSTEM_PROMPT_FILE"

/// Decide which prompt an agent runs on.
///
/// A prompt file named by an environment variable whose name ends in `.json` is
/// read as a Character Card V2 (see `character_card`) and rendered into prompt
/// text.
///
/// With no identity this is the old behaviour: the unsuffixed
/// `GLANTY_SYSTEM_PROMPT`, then `GLANTY_SYSTEM_PROMPT_FILE`, then `fallback`.
///
/// With an identity, only the agent's own sources are consulted, in this order:
/// `GLANTY_SYSTEM_PROMPT_<NAME>`, `GLANTY_SYSTEM_PROMPT_FILE_<NAME>`, then the
/// file `agent_file` names. That file must open with an `agent: <name>` header
/// matching the identity (ignoring case); a missing or different header is an
/// error, never a fallback. The header is stripped, and the digest and size
/// describe the text after stripping. The unsuffixed variables are process
/// wide, so they may belong to another agent: they are ignored and reported in
/// `warnings`.
///
/// If nothing resolves, a `Derived` identity uses `fallback` (noting the absent
/// file in the origin) while a `Configured` one is an error: an agent that was
/// told who it is and quietly runs on someone else's prompt is worse than one
/// that does not start.
pub fn resolve_with(
  getenv getenv: fn(String) -> String,
  read_file read_file: fn(String) -> Result(String, String),
  file_exists file_exists: fn(String) -> Bool,
  history_directory history_directory: String,
  identity identity: Option(Identity),
  fallback fallback: fn() -> Result(String, String),
) -> Result(Resolution, String) {
  let from_file = fn(path) {
    use text <- result.try(
      read_file(path)
      |> result.map_error(fn(reason) { unreadable(path, reason) }),
    )
    case string.ends_with(string.lowercase(path), ".json") {
      False -> Ok(resolved(text, File(path)))
      True ->
        character_card.parse(text)
        |> result.map(character_card.to_prompt(
          _,
          original: result.unwrap(fallback(), ""),
        ))
        |> result.map(resolved(_, File(path)))
        |> result.map_error(fn(reason) { path <> ": " <> reason })
    }
  }
  case identity {
    None -> {
      use prompt <- result.map(
        case getenv(text_variable), getenv(file_variable) {
          "", "" -> fallback() |> result.map(resolved(_, Builtin))
          "", path -> from_file(path)
          text, _ -> Ok(resolved(text, Variable(text_variable)))
        },
      )
      Resolution(prompt, [])
    }
    Some(Identity(name, derivation)) -> {
      use path <- result.try(agent_file(history_directory:, name:))
      let key = name_key(name)
      let named_text = text_variable <> "_" <> key
      let named_file = file_variable <> "_" <> key
      let warnings =
        [text_variable, file_variable]
        |> list.filter(fn(variable) { getenv(variable) != "" })
        |> list.map(fn(variable) {
          variable
          <> " is set but ignored: agent "
          <> name
          <> " reads "
          <> named_text
          <> " or "
          <> named_file
        })
      use prompt <- result.map(case getenv(named_text), getenv(named_file) {
        "", "" ->
          case file_exists(path), derivation {
            True, _ -> from_agent_file(read_file, name, path)
            False, Derived ->
              fallback() |> result.map(resolved(_, BuiltinNoAgentFile(path)))
            False, Configured ->
              Error(
                "GLANTY_AGENT_NAME is "
                <> name
                <> " but none of "
                <> named_text
                <> ", "
                <> named_file
                <> " or the file "
                <> path
                <> " exists; refusing to fall back to the built-in prompt",
              )
          }
        "", file_path -> from_file(file_path)
        text, _ -> Ok(resolved(text, Variable(named_text)))
      })
      Resolution(prompt, warnings)
    }
  }
}

fn unreadable(path: String, reason: String) -> String {
  "cannot read system prompt file " <> path <> ": " <> reason
}

fn from_agent_file(
  read_file: fn(String) -> Result(String, String),
  name: String,
  path: String,
) -> Result(Resolved, String) {
  use text <- result.try(
    read_file(path) |> result.map_error(fn(reason) { unreadable(path, reason) }),
  )
  case split_header(text) {
    Error(_) ->
      Error(
        "system prompt file "
        <> path
        <> " has no header: it must start with a --- block containing 'agent: "
        <> name
        <> "'",
      )
    Ok(#(declared, body)) ->
      case string.lowercase(declared) == string.lowercase(name) {
        True -> Ok(resolved(body, AgentFile(path)))
        False ->
          Error(
            "system prompt file "
            <> path
            <> " belongs to agent '"
            <> declared
            <> "' but this agent is '"
            <> name
            <> "'",
          )
      }
  }
}

/// Resolve from the process environment (see `resolve`), print the warnings
/// and the one-line `system prompt: source=... sha256=... N bytes` summary, and
/// return the prompt text. The identity is `GLANTY_AGENT_NAME`, else `derived`
/// (the name the frontend learned), else none. `fallback` is used when there is
/// no identity, or when a derived one has no file.
pub fn environment(
  fallback: SystemPromptSource,
  derived derived: Option(String),
) -> SystemPromptSource {
  environment_as(fallback, identity(getenv: host.getenv, derived:))
}

/// Like `environment`, for an agent whose identity is already settled. The
/// process-wide `GLANTY_AGENT_NAME` is not consulted, so one agent among
/// several in a process cannot take on another's name.
pub fn environment_as(
  fallback: SystemPromptSource,
  identity: Option(Identity),
) -> SystemPromptSource {
  custom(fn() {
    use resolution <- result.map(
      resolve_with(
        getenv: host.getenv,
        read_file: fn(path) { load(file(path)) },
        file_exists: fn(path) { result.unwrap(simplifile.is_file(path), False) },
        history_directory: settings.history_directory(),
        identity: identity,
        fallback: fn() { load(fallback) },
      ),
    )
    list.each(resolution.warnings, fn(warning) {
      io.println("warning: " <> warning)
    })
    io.println(describe(resolution.prompt))
    resolution.prompt.text
  })
}

/// `resolve_with` for callers that have no agent files: the identity is
/// `GLANTY_AGENT_NAME` alone and the identity file is never looked for.
pub fn resolve(
  getenv getenv: fn(String) -> String,
  read_file read_file: fn(String) -> Result(String, String),
  fallback fallback: fn() -> Result(String, String),
) -> Result(Resolution, String) {
  resolve_with(
    getenv: getenv,
    read_file: read_file,
    file_exists: fn(_) { False },
    history_directory: "",
    identity: identity(getenv:, derived: None),
    fallback: fallback,
  )
}

/// What the card behind the prompt asks each request to carry (see
/// `character_card.steering`). Only the case where the prompt itself came from a
/// card through the unsuffixed `GLANTY_SYSTEM_PROMPT_FILE` has any: an agent
/// with an identity reads its own prompt, and `GLANTY_SYSTEM_PROMPT` wins over
/// the file. An unreadable or invalid card gives none here; resolving the
/// prompt reports that.
pub fn steering(
  getenv getenv: fn(String) -> String,
  read_file read_file: fn(String) -> Result(String, String),
) -> glanty_llm.Steering {
  let path = getenv(file_variable)
  let applies =
    string.trim(getenv("GLANTY_AGENT_NAME")) == ""
    && getenv(text_variable) == ""
    && string.ends_with(string.lowercase(path), ".json")
  case applies {
    False -> glanty_llm.no_steering
    True ->
      result.try(read_file(path), character_card.parse)
      |> result.map(character_card.steering)
      |> result.unwrap(glanty_llm.no_steering)
  }
}

/// `steering` over the process environment.
pub fn steering_from_environment() -> glanty_llm.Steering {
  steering(getenv: host.getenv, read_file: fn(path) { load(file(path)) })
}
