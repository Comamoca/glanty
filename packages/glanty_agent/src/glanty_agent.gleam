//// Assembling the agent.
////
//// One package per concern: `glanty` has the loop, `glanty_llm` has the
//// protocol and the transports, and this package puts them together into
//// something you can run. Nothing here knows about JSON or HTTP.
////
//// Input and output are behind `glanty_agent/frontend`, and
//// `glanty_agent/serve` is the driver that runs any frontend. The terminal is
//// one of them — see `glanty_agent/frontend/cli` — and Telegram is another,
//// in `glanty_agent/frontend/telegram`. What is left in this module is the
//// wiring: read the configuration, pick the frontend, hand both to the driver.
////
//// There are two ways to reach the model, and they share everything else:
////
//// - the synchronous transport, which is `httpc` on Erlang and `curl` on Node
//// - `fetch`, which is JavaScript only and needs its own promise driven loop,
////   so the JavaScript CLI path below stays separate from `serve`
////
//// The loop is the same state machine in both cases, so the stop conditions and
//// the failure taxonomy do not change with the transport.

import glanty/core
import glanty/runtime
@target(erlang)
import glanty_agent/background
@target(javascript)
import glanty_agent/compaction
import glanty_agent/describe
import glanty_agent/dreaming
@target(erlang)
import glanty_agent/frontend/cli
import glanty_agent/history.{type HistoryStore}
@target(erlang)
import glanty_agent/serve
import glanty_agent/settings.{type Settings, model_of}
import glanty_agent/system_prompt.{type SystemPromptSource} as prompt_source
@target(erlang)
import glanty_agent/task
import glanty_agent/tools
@target(erlang)
import glanty_agent/watch
import glanty_llm/async
import glanty_llm/host
@target(javascript)
import gleam/bool
@target(javascript)
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
@target(javascript)
import gleam/string

/// The configuration the fetch driver takes, re-exported so that a caller only
/// needs to import this module.
pub type Fetch =
  async.Config

/// What the agent is told it is before the conversation starts.
pub const system_prompt = settings.default_persona

/// The opening history for a question, under the built-in prompt.
///
/// This reads nothing from the environment. The prompt an agent runs on is
/// resolved once at startup (`system_prompt.environment`, which also logs where
/// it came from) and handed to `conversation_with_prompt`.
pub fn conversation(question: String) -> List(core.Message) {
  conversation_with_prompt(system_prompt, question)
}

/// Build a conversation with an explicit system prompt.
pub fn conversation_with_prompt(
  prompt: String,
  question: String,
) -> List(core.Message) {
  [
    core.SystemMessage(settings.with_contract(prompt)),
    core.UserMessage(question),
  ]
}

/// Run the agent over the synchronous transport. Works on both targets.
pub fn run(settings: Settings, question: String) -> core.Run {
  runtime.run(configure(settings), conversation(question))
}

/// The configuration handed to the synchronous driver, exposed so a caller can
/// swap the model for a stub without rebuilding the tool set.
///
/// The MCP servers are connected to here, once per run. A server that cannot be
/// reached is reported on stderr-ish output and its tools are left out; the
/// agent still starts, because it can answer plenty without them.
pub fn configure(settings: Settings) -> runtime.Config {
  let #(tools, warnings) = tools.all_with_mcp()
  list.each(warnings, io.println)
  let config =
    runtime.solo(
      model: model_of(settings),
      tools: tools,
      max_turns: settings.max_turns,
    )
  case settings.trace {
    True -> runtime.traced(config, io.println)
    False -> config
  }
}

@target(javascript)
/// Run the agent with `fetch`, handing the outcome to `next` when it settles.
///
/// The call returns before the run finishes; Node stays alive while requests are
/// in flight. Tracing is not wired up here, since the transcript `next` receives
/// already carries every message.
pub fn run_with_fetch(
  settings: Settings,
  question: String,
  next: fn(core.Run) -> Nil,
) -> Nil {
  run_with_fetch_history(settings, conversation(question), next)
}

@target(javascript)
fn run_with_fetch_history(
  settings: Settings,
  history: List(core.Message),
  next: fn(core.Run) -> Nil,
) -> Nil {
  let #(tools, warnings) = tools.all_with_mcp()
  list.each(warnings, io.println)
  let config: Fetch =
    async.solo(
      model: async.model_stream(settings.endpoint, show_delta, end_stream),
      tools: async.from_sync_each(tools),
      max_turns: settings.max_turns,
    )
  async.run_then(config, history, next)
}

@target(javascript)
fn show_delta(piece: String, first: Bool) -> Nil {
  case first {
    True -> io.print("agent> ")
    False -> Nil
  }
  io.print(piece)
}

@target(javascript)
fn end_stream(shown: Bool) -> Nil {
  use <- bool.guard(when: !shown, return: Nil)
  io.println("")
}

/// Start a one-shot run when a prompt is supplied, or an interactive session.
///
/// `--describe` as the first argument prints the version, the tools on offer
/// and why each optional group is on or off, then stops: see
/// `glanty_agent/describe`. `--dream [conversation]` reflects over one saved
/// transcript and writes a new unreviewed OKF candidate under
/// `knowledge/dreams/` without changing the source conversation.
pub fn main() -> Nil {
  case host.argv() {
    ["--describe"] -> describe.main(False)
    ["--describe", "--mcp"] | ["--mcp", "--describe"] -> describe.main(True)
    ["--dream"] -> dreaming.main("main")
    ["--dream", conversation] -> dreaming.main(conversation)
    _ ->
      case settings.task_from_environment() {
        Some(job) -> run_task(job)
        None -> run_cli(history.jsonl_store(settings.history_directory()))
      }
  }
}

@target(erlang)
/// `GLANTY_TASK` set: an unattended run, see `glanty_agent/task`.
fn run_task(job: settings.Task) -> Nil {
  case watch.prepare() {
    watch.NotWatching -> task.main(job)
    watch.Misconfigured(reason) -> {
      io.println_error("configuration error: " <> reason)
      task.exit(2)
    }
    watch.Quiet(reason) -> {
      io.println_error("watch: nothing to say (" <> reason <> ")")
      task.exit(0)
    }
    watch.Wake(prompt, commit) -> {
      let status = task.run_with(job, Some(prompt))
      case status {
        0 -> commit()
        _ -> Nil
      }
      task.exit(status)
    }
  }
}

@target(javascript)
fn run_task(_task: settings.Task) -> Nil {
  io.println("GLANTY_TASK needs the Erlang target")
}

/// Run the CLI with an injected history backend.
pub fn run_cli(store: HistoryStore) -> Nil {
  run_cli_with(
    store,
    prompt_source.environment(
      prompt_source.text(settings.default_persona),
      derived: None,
    ),
  )
}

/// Run the CLI with injected history and system prompt implementations.
pub fn run_cli_with(store: HistoryStore, source: SystemPromptSource) -> Nil {
  case start() {
    Error(reason) -> io.println("configuration error: " <> reason)
    Ok(options) ->
      case prompt_source.load(source) {
        Error(reason) -> io.println("system prompt error: " <> reason)
        Ok(prompt) -> run_terminal(options, store, prompt)
      }
  }
}

fn start() -> Result(Settings, String) {
  use base <- result.map(settings.from_environment())
  settings.with_steering(base, prompt_source.steering_from_environment())
}

@target(erlang)
/// The terminal, through the same driver every other frontend uses.
///
/// One-shot mode and interactive mode differ only in which frontend is handed
/// over: `cli.once` gives up the question it was started with and closes,
/// `cli.interactive` reads until the user leaves.
fn run_terminal(
  settings: Settings,
  store: HistoryStore,
  prompt: String,
) -> Nil {
  let options =
    serve.Options(
      engine: serve.engine(settings),
      // The terminal is a single conversation, and the store was chosen by the
      // caller, so every conversation id maps to it.
      history: fn(_conversation) { store },
      memory: fn(_conversation) { "" },
      prompt: prompt,
      max_failures: 3,
    )
  case settings.initial_question() {
    Some(question) -> serve.run(options, cli.once(), [question])
    None -> {
      io.println("glanty agent — /help for commands, /exit to quit")
      serve.run(options, cli.interactive(), Nil)
    }
  }
  background.clear()
}

@target(javascript)
/// Node reaches the model with `fetch`, which returns a promise, so the loop
/// has to be continuation passing rather than the synchronous one in `serve`.
fn run_terminal(
  settings: Settings,
  store: HistoryStore,
  prompt: String,
) -> Nil {
  case store.load() {
    Error(reason) -> io.println("history error: " <> reason)
    Ok(saved) ->
      case settings.initial_question() {
        Some(question) -> {
          io.println("> " <> question)
          run_and_save_async(
            settings,
            store,
            saved,
            prompt,
            Some(question),
            fn(_) { Nil },
          )
        }
        None -> {
          io.println("glanty agent — /help for commands, /exit to quit")
          chat_loop_async(settings, store, saved, prompt)
        }
      }
  }
}

@target(javascript)
fn chat_loop_async(
  settings: Settings,
  store: HistoryStore,
  session: core.Session,
  prompt: String,
) -> Nil {
  io.print("you> ")
  let line = host.read_line() |> string.trim
  case line {
    "\u{0}" -> Nil
    "" -> chat_loop_async(settings, store, session, prompt)
    "/exit" | "/quit" -> Nil
    "/help" -> {
      io.println(
        "Enter a message to chat. /continue resumes after a turn limit; /new clears this conversation; /exit quits.",
      )
      chat_loop_async(settings, store, session, prompt)
    }
    "/new" -> {
      io.println("Started a new conversation.")
      let fresh = core.Session([], [])
      save_history(store, fresh)
      chat_loop_async(settings, store, fresh, prompt)
    }
    "/continue" -> {
      case can_continue(session) {
        True ->
          run_and_save_async(settings, store, session, prompt, None, fn(next) {
            chat_loop_async(settings, store, next, prompt)
          })
        False -> {
          io.println("error> no unfinished tool turn to continue")
          chat_loop_async(settings, store, session, prompt)
        }
      }
    }
    message -> {
      run_and_save_async(
        settings,
        store,
        session,
        prompt,
        Some(message),
        fn(next) { chat_loop_async(settings, store, next, prompt) },
      )
    }
  }
}

@target(javascript)
fn show_streamed_reply(run: core.Run) -> Nil {
  case run.stop {
    core.Completed("") -> io.println("agent> ")
    core.Completed(_) -> Nil
    core.ModelFailed(reason) -> io.println("error> " <> reason)
    core.Truncated(_) ->
      io.println(
        "error> model output was truncated; increase GLANTY_MAX_TOKENS",
      )
    core.TurnLimit(turns) ->
      io.println(
        "error> reached the turn limit ("
        <> int.to_string(turns)
        <> "); use /continue to resume or increase GLANTY_MAX_TURNS",
      )
  }
}

@target(javascript)
fn append_user(session: core.Session, question: String) -> core.Session {
  core.Session(
    ..session,
    messages: list.append(session.messages, [core.UserMessage(question)]),
  )
}

/// A turn stopped after tools have returned and the model has not answered yet.
pub fn can_continue(session: core.Session) -> Bool {
  case list.reverse(session.messages) {
    [core.ToolResultMessage(..), ..] -> True
    _ -> False
  }
}

@target(javascript)
fn record_run(
  session: core.Session,
  input: List(core.Message),
  run: core.Run,
) -> core.Session {
  core.Session(
    ..session,
    messages: list.append(
      session.messages,
      list.drop(run.history, list.length(input)),
    ),
  )
}

@target(javascript)
fn run_and_save_async(
  settings: Settings,
  store: HistoryStore,
  session: core.Session,
  prompt: String,
  question: option.Option(String),
  next: fn(core.Session) -> Nil,
) -> Nil {
  let pending = case question {
    Some(value) -> append_user(session, value)
    None -> session
  }
  prepare_async(settings, pending, prompt, fn(result) {
    case result {
      Error(reason) -> {
        io.println("error> compaction failed: " <> reason)
        next(session)
      }
      Ok(prepared) -> {
        let input = compaction.project(prepared, settings.with_contract(prompt))
        run_with_fetch_history(settings, input, fn(run) {
          show_streamed_reply(run)
          let saved = record_run(prepared, input, run)
          save_history(store, saved)
          next(saved)
        })
      }
    }
  })
}

@target(javascript)
fn prepare_async(
  settings: Settings,
  session: core.Session,
  prompt: String,
  next: fn(Result(core.Session, String)) -> Nil,
) -> Nil {
  case
    compaction.prepare(
      session,
      prompt,
      runtime.definitions(tools.all()),
      settings.compaction,
    )
  {
    None -> next(Ok(session))
    Some(request) -> {
      let config =
        async.solo(
          model: async.model(settings.endpoint),
          tools: [],
          max_turns: 1,
        )
      async.run_then(config, compaction.summary_messages(request), fn(run) {
        case run.stop {
          core.Completed(summary) ->
            next(compaction.apply(session, request, summary))
          core.ModelFailed(reason) -> next(Error(reason))
          core.Truncated(_) -> next(Error("summary output was truncated"))
          core.TurnLimit(_) -> next(Error("summary did not complete"))
        }
      })
    }
  }
}

@target(javascript)
fn save_history(store: HistoryStore, session: core.Session) -> Nil {
  case store.save(session) {
    Ok(Nil) -> Nil
    Error(reason) -> io.println("history error: " <> reason)
  }
}
