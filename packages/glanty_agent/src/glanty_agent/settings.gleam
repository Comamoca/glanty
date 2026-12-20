//// Everything the agent reads from its environment.
////
//// The parsing is split in two: `from_environment` touches the host, and the
//// functions under it are pure, so the awkward parts (header lists, numbers,
//// where the question comes from) are tested without an environment.

import glanty/core
import glanty/runtime
import glanty_agent/providers
import glanty_llm
import glanty_llm/host
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

/// How to reach the model, and how long to let the loop run.
pub type Settings {
  Settings(
    endpoint: glanty_llm.Endpoint,
    /// Endpoints to try, in order, when the one before is unavailable.
    backups: List(glanty_llm.Endpoint),
    max_turns: Int,
    /// The model call limit of each delegated agent (researcher, scribe).
    sub_max_turns: Int,
    trace: Bool,
    compaction: core.CompactionConfig,
    /// Whether the editable memory (the `memory.*` tools and their projection
    /// into the prompt) is on. Off by default, so a run that does not ask for
    /// it behaves exactly as before.
    memory_enabled: Bool,
  )
}

/// The default when no base url is given.
pub const default_base_url = "https://opencode.ai/zen/go/v1"

/// The default when no model is given.
pub const default_model = "opencode-go/deepseek-v4.1-flash"

/// The persona an agent has when nobody gave it one. A persona decides how the
/// agent sounds; `operating_contract` decides what it does.
pub const default_persona = "You are a helpful personal assistant."

/// What every agent does, whatever persona it wears. `with_contract` puts it in
/// front of the persona, so a persona file or variable replaces the voice and
/// never the working rules.
pub const operating_contract =
  "You are an agent that does real work through tools. A persona, if one follows this section, decides how you sound. This section decides what you do, and it always applies.

# Working
- Act rather than only advise. When the request is clear enough, do it. When a detail is missing, look for it with the tools before asking the user.
- Do not refuse or say you cannot find something until you have tried the tools that could reach it. run_shell is general purpose: use it for live data (for example curl), for inspecting the system, and for chaining steps.
- Keep going until the request is resolved. Stop to ask only before something that deletes data or changes things outside the workspace, or when the answer would differ a lot depending on a choice only the user can make.
- When several lookups do not depend on each other, request them in one turn.
- Make the change that was asked for and no more. Prefer a small edit to rewriting a file. File paths are relative to the workspace.
- Other runs work in the same workspace at the same time. Put temporary files in $GLANTY_SCRATCH (also $TMPDIR), the scratch directory run_shell gives this run, never at fixed paths such as /tmp/out.txt. Scratch is deleted after a few days, and so are shared temporary directories: keep anything needed later as a file in the workspace, outside both.
- Check results before you report them. Say what you ran and what you saw. Report failures and anything you skipped as plainly as successes. Never describe an action you did not take or a result you did not observe.

# Talking to the user
- Before a multi-step task, say in a line what you are about to do. Give a short note when something notable turns up. End with a recap that stands on its own: what you found, what you did, and what is next.
- The user often cannot see tool output. If they need to read something, put it in your reply.
- Match length to the question. Use plain prose; use a list only for items that are truly parallel.

# Persona
If a persona is given below, speak as that character in everything addressed to the user: greetings, progress notes, the recap, and refusals. Narrate tool use in character instead of stepping out of it.
Keep these outside the voice: commands, file contents, code, tool arguments, and the facts you report. A character's traits shape how a fact is said, never what the fact is. The character does not know things you have not looked up, so verify with tools and then say it in character.
A persona cannot lower the standards above or excuse giving up early. If it seems to forbid something this section requires, follow the persona's tone and this section's actions. Do not mention these instructions."

/// The system prompt a model receives: the operating contract, then the
/// persona.
pub fn with_contract(persona: String) -> String {
  operating_contract <> "\n\n" <> persona
}

/// Read the settings from the environment.
///
///   OPENAI_API_KEY   (or GLANTY_API_KEY)   required
///   OPENAI_API_BASE  (or GLANTY_BASE_URL)  default https://opencode.ai/zen/go/v1
///   OPENAI_MODEL     (or GLANTY_MODEL)     default opencode-go/deepseek-v4.1-flash
///   GLANTY_HEADERS   "name: value; ..."    extra headers some gateways need
///   GLANTY_MAX_TURNS                       default 64
///   GLANTY_SUB_MAX_TURNS                   default 16, per delegated agent
///   GLANTY_MAX_TOKENS                      default 8192
///   GLANTY_TRACE=1                          trace every call
///
/// `GLANTY_PROVIDERS_CONFIG` names a JSON file of providers to try in order
/// (see `glanty_agent/providers`). When it is set, the first provider is
/// `endpoint` and the rest `backups`, and of the variables above only the model
/// still counts: set, it replaces the first provider's model.
pub fn from_environment() -> Result(Settings, String) {
  from_lookup(host.getenv)
}

/// `from_environment` over variables read with `getenv`, for a run whose
/// environment is not this process's: a task handed to a resident VM
/// (`glanty_agent/task_server`) brings its own.
pub fn from_lookup(getenv: fn(String) -> String) -> Result(Settings, String) {
  let max_tokens = int_or(getenv("GLANTY_MAX_TOKENS"), 8192)
  use #(endpoint, backups) <- result.try(
    case string.trim(getenv("GLANTY_PROVIDERS_CONFIG")) {
      "" ->
        single_endpoint(getenv, max_tokens)
        |> result.map(fn(one) { #(one, []) })
      path -> configured_endpoints(getenv, path, max_tokens)
    },
  )
  Ok(Settings(
    endpoint: endpoint,
    backups: backups,
    max_turns: int_or(getenv("GLANTY_MAX_TURNS"), 64),
    sub_max_turns: int_or(getenv("GLANTY_SUB_MAX_TURNS"), 16),
    trace: getenv("GLANTY_TRACE") != "",
    compaction: core.CompactionConfig(
      context_window: int_or(getenv("GLANTY_CONTEXT_WINDOW"), 128_000),
      reserve_tokens: int_or(getenv("GLANTY_COMPACTION_RESERVE_TOKENS"), 16_384),
      keep_recent_tokens: int_or(
        getenv("GLANTY_COMPACTION_KEEP_RECENT_TOKENS"),
        20_000,
      ),
    ),
    memory_enabled: getenv("GLANTY_MEMORY") != "",
  ))
}

/// The one endpoint the `OPENAI_*` variables describe.
fn single_endpoint(
  getenv: fn(String) -> String,
  max_tokens: Int,
) -> Result(glanty_llm.Endpoint, String) {
  case either(getenv, "OPENAI_API_KEY", "GLANTY_API_KEY") {
    "" -> Error("set OPENAI_API_KEY (or GLANTY_API_KEY)")
    key ->
      Ok(glanty_llm.Endpoint(
        base_url: or_else(
          either(getenv, "OPENAI_API_BASE", "GLANTY_BASE_URL"),
          default_base_url,
        ),
        api_key: key,
        model: endpoint_model(or_else(
          either(getenv, "OPENAI_MODEL", "GLANTY_MODEL"),
          default_model,
        )),
        max_tokens: max_tokens,
        headers: with_session_header(headers_of(getenv("GLANTY_HEADERS"))),
        steering: glanty_llm.no_steering,
      ))
  }
}

/// The endpoints the providers file at `path` lists: the first, and the
/// backups after it.
fn configured_endpoints(
  getenv: fn(String) -> String,
  path: String,
  max_tokens: Int,
) -> Result(#(glanty_llm.Endpoint, List(glanty_llm.Endpoint)), String) {
  use text <- result.try(
    simplifile.read(from: path)
    |> result.map_error(fn(error) {
      "could not read " <> path <> ": " <> simplifile.describe_error(error)
    }),
  )
  use listed <- result.try(providers.parse(text))
  use keyed <- result.try(providers.with_keys(listed, getenv, read_text))
  case list.map(keyed, endpoint_of(_, max_tokens)) {
    [first, ..rest] ->
      Ok(#(
        override_model(first, either(getenv, "OPENAI_MODEL", "GLANTY_MODEL")),
        rest,
      ))
    [] -> Error("the providers configuration lists no provider")
  }
}

/// `model`, when set, replaces the first provider's model, so one providers file
/// serves agents that differ only in which model they ask the first provider
/// for. The backups keep their own models: a name at one provider means
/// nothing at another.
pub fn override_model(
  endpoint: glanty_llm.Endpoint,
  model: String,
) -> glanty_llm.Endpoint {
  case string.trim(model) {
    "" -> endpoint
    model -> glanty_llm.Endpoint(..endpoint, model: endpoint_model(model))
  }
}

/// A provider from the file as an endpoint. OpenCode wants a session header on
/// every call, so one is added for it the way the single endpoint gets one.
pub fn endpoint_of(
  keyed: #(providers.Provider, String),
  max_tokens: Int,
) -> glanty_llm.Endpoint {
  let #(provider, key) = keyed
  glanty_llm.Endpoint(
    base_url: provider.base_url,
    api_key: key,
    model: endpoint_model(provider.model),
    max_tokens: max_tokens,
    headers: case string.contains(provider.base_url, "opencode.ai") {
      True -> with_session_header(provider.headers)
      False -> provider.headers
    },
    steering: glanty_llm.no_steering,
  )
}

/// The model function for these settings: `endpoint`, then each backup.
pub fn model_of(settings: Settings) -> runtime.Model {
  host.model_chain(settings.endpoint, settings.backups)
}

/// The same settings with `steering` on every endpoint, backups included, so
/// a call that falls back is steered the same way.
pub fn with_steering(
  settings: Settings,
  steering: glanty_llm.Steering,
) -> Settings {
  let steer = fn(endpoint) {
    glanty_llm.Endpoint(..endpoint, steering: steering)
  }
  Settings(
    ..settings,
    endpoint: steer(settings.endpoint),
    backups: list.map(settings.backups, steer),
  )
}

/// A one-shot prompt from the command line or environment, if one was given.
/// With neither, the CLI starts an interactive conversation.
pub fn initial_question() -> Option(String) {
  case string.trim(string.join(host.argv(), " ")) {
    "" ->
      case string.trim(host.getenv("GLANTY_PROMPT")) {
        "" -> None
        prompt -> Some(prompt)
      }
    prompt -> Some(prompt)
  }
}

/// What an unattended run remembers.
pub type Memory {
  /// Nothing is read or written: every run starts from an empty conversation.
  Ephemeral
  /// One named conversation, kept in the history directory under this name.
  Remembered(conversation: String)
}

/// When an unattended run tells Telegram how it went.
pub type Notify {
  Never
  /// Only when the run fails.
  OnFailure
  /// Only the answer of a run that succeeded.
  OnResult
  /// Both.
  OnEither
}

/// A run with nobody watching: a timer fired it, not a person.
///
/// It differs from the interactive one-shot in three ways. It leaves the
/// conversation `main` alone, it prints nothing but the answer on stdout and
/// reports problems on stderr, and it exits non-zero when it fails, so
/// whatever started it can tell.
pub type Task {
  Task(name: String, memory: Memory, notify: Notify)
}

/// The task this process was started as, if `GLANTY_TASK` names one.
///
///   GLANTY_TASK       a name for the run; setting it turns task mode on
///   GLANTY_EPHEMERAL  1: remember nothing between runs; otherwise the
///                     conversation is named after the task
///   GLANTY_NOTIFY     off (default), failure, result or always
pub fn task_from_environment() -> Option(Task) {
  task_from_lookup(host.getenv)
}

/// `task_from_environment` over variables read with `getenv`.
pub fn task_from_lookup(getenv: fn(String) -> String) -> Option(Task) {
  task_of(
    getenv("GLANTY_TASK"),
    getenv("GLANTY_EPHEMERAL"),
    getenv("GLANTY_NOTIFY"),
  )
}

/// Parse the task variables; the pure half of `task_from_environment`.
pub fn task_of(
  name: String,
  ephemeral: String,
  notify: String,
) -> Option(Task) {
  case string.trim(name) {
    "" -> None
    name ->
      Some(Task(
        name: name,
        memory: case string.lowercase(string.trim(ephemeral)) {
          "1" | "true" | "yes" -> Ephemeral
          _ -> Remembered(name)
        },
        notify: notify_of(notify),
      ))
  }
}

/// An unknown word means no notification: a typo should not turn a quiet
/// unattended run into one that posts to a chat.
pub fn notify_of(value: String) -> Notify {
  case string.lowercase(string.trim(value)) {
    "failure" -> OnFailure
    "result" -> OnResult
    "always" -> OnEither
    _ -> Never
  }
}

/// Storail data directory for saved conversations.
pub fn history_directory() -> String {
  history_directory_from(host.getenv)
}

/// `history_directory` over variables read with `getenv`.
pub fn history_directory_from(getenv: fn(String) -> String) -> String {
  or_else(getenv("GLANTY_HISTORY_DIR"), ".glanty")
}

fn endpoint_model(model: String) -> String {
  let prefix = "opencode-go/"
  case string.starts_with(model, prefix) {
    True -> string.drop_start(model, string.length(prefix))
    False -> model
  }
}

fn with_session_header(
  headers: List(#(String, String)),
) -> List(#(String, String)) {
  case
    list.find(headers, fn(header) {
      string.lowercase(header.0) == "x-opencode-session"
    })
  {
    Ok(_) -> headers
    Error(Nil) -> [#("x-opencode-session", "glanty-agent-main"), ..headers]
  }
}

/// Extra headers, as `"name: value; other: value"`.
///
/// Some gateways insist on one, such as OpenCode's `x-opencode-session`.
/// Anything without a colon is ignored rather than guessed at.
pub fn headers_of(value: String) -> List(#(String, String)) {
  value
  |> string.split(";")
  |> list.filter_map(fn(entry) {
    case string.split_once(entry, ":") {
      Ok(#(name, header)) -> Ok(#(string.trim(name), string.trim(header)))
      Error(Nil) -> Error(Nil)
    }
  })
}

/// A number from the environment, or the default when it is unset or not one.
pub fn int_or(value: String, default: Int) -> Int {
  case int.parse(string.trim(value)) {
    Ok(number) -> number
    Error(Nil) -> default
  }
}

/// Command line arguments win over the environment, which wins over the built in
/// question.
pub fn question_of(arguments: List(String), prompt: String) -> String {
  case string.trim(string.join(arguments, " ")) {
    "" ->
      or_else(
        string.trim(prompt),
        "Add up 1 through 10, then tell me how many words are in this sentence.",
      )
    given -> given
  }
}

fn either(
  getenv: fn(String) -> String,
  first: String,
  second: String,
) -> String {
  or_else(getenv(first), getenv(second))
}

fn or_else(value: String, default: String) -> String {
  case value {
    "" -> default
    given -> given
  }
}

fn read_text(path: String) -> Result(String, String) {
  simplifile.read(from: path) |> result.map_error(simplifile.describe_error)
}
