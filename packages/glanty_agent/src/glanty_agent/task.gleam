//// An unattended run: one prompt, one answer, an exit status.
////
//// A timer or a cron job starts the agent with `GLANTY_TASK` set and nobody
//// reading the terminal. What it needs from a run is different from what a
//// person typing `gleam run -- "..."` needs, so it gets its own frontend over
//// the same driver rather than a flag threaded through `serve`:
////
//// - stdout holds the answer and nothing else
//// - problems go to stderr, which journald keeps next to it
//// - the exit status says whether it worked: 0, 1 for a failed run, 2 for a
////   configuration the run could not start from
//// - the conversation is the task's own (or none at all), never `main`
//// - Telegram can be told the answer and the failure, with the same
////   configuration the bot uses
////
//// Erlang only, like the driver it sits on.

@target(erlang)
import filepath
@target(erlang)
import glanty/core
@target(erlang)
import glanty_agent/frontend.{
  type Conversation, type Frontend, type Notice, type Poll, Closed, Note,
  Problem, Received, Whole,
}
@target(erlang)
import glanty_agent/frontend/telegram
@target(erlang)
import glanty_agent/history.{type HistoryStore}
@target(erlang)
import glanty_agent/keeper.{type Keeper}
@target(erlang)
import glanty_agent/serve
@target(erlang)
import glanty_agent/settings.{type Settings, type Task}
@target(erlang)
import glanty_agent/spacing
@target(erlang)
import glanty_agent/system_prompt as prompt_source
@target(erlang)
import glanty_agent/telemetry
@target(erlang)
import glanty_llm/host
@target(erlang)
import gleam/bool
@target(erlang)
import gleam/erlang/process.{type Subject}
@target(erlang)
import gleam/int
@target(erlang)
import gleam/io
@target(erlang)
import gleam/json
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{None, Some}
@target(erlang)
import gleam/result
@target(erlang)
import gleam/string
@target(erlang)
import simplifile

@target(erlang)
/// How a run ended.
pub type Outcome {
  Answered(text: String)
  Failed(reason: String)
  /// The run decided there was nothing to say, by answering exactly `NOTHING`.
  /// A watcher that wakes the model on every tick needs this to be a success
  /// that is not announced: otherwise "nothing happened" arrives as a message.
  NothingToReport
}

@target(erlang)
/// Decide the outcome from what the frontend saw. An empty answer is a
/// failure: a scheduled run that says nothing is not one anybody wants to
/// believe succeeded.
pub fn outcome_of(answer: String, problems: List(String)) -> Outcome {
  case problems, string.trim(answer) {
    [], "" -> Failed("the model returned no answer")
    [], "NOTHING" -> NothingToReport
    [], trimmed ->
      case is_nothing_with_remark(trimmed) {
        True -> NothingToReport
        False -> Answered(strip_nothing(trimmed))
      }
    problems, _ -> Failed(string.join(problems, "; "))
  }
}

@target(erlang)
/// How a run says it has nothing to report, added to the system prompt of
/// every run. A task's own prompt is written by a person or by the agent that
/// registered it, and it often says "write nothing" for a quiet run; an empty
/// answer is a failure here, so each quiet run of such a task used to be
/// announced as one.
pub const unattended_rule =
  "This is an unattended run: nobody reads it as it happens, and your final answer may be sent to the user as a message. When there is nothing worth telling them, your final answer is exactly NOTHING, alone. An empty final answer counts as a failure. When there is something to report, write only the report, without NOTHING."

@target(erlang)
/// The signal followed by punctuation or a remark (`NOTHING.`, `NOTHING（理由）`)
/// is still the signal: the model meant there was nothing to say, and
/// announcing the remark would send exactly the message the signal prevents.
/// A word that merely starts with those letters is a report.
fn is_nothing_with_remark(answer: String) -> Bool {
  use <- bool.guard(!string.starts_with(answer, "NOTHING"), False)
  case string.drop_start(answer, string.length("NOTHING")) {
    "" -> True
    rest ->
      case string.first(rest) {
        Ok(c) -> !is_ascii_word(c)
        Error(_) -> True
      }
  }
}

@target(erlang)
fn is_ascii_word(c: String) -> Bool {
  string.contains(
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_",
    c,
  )
}

@target(erlang)
/// `NOTHING` is the signal for a run with nothing to report, never a word to
/// add to a report. A model sometimes writes the report and then the signal
/// too; the signal is dropped so it is not announced as part of the message.
/// Only a trailing `NOTHING` set apart by whitespace is dropped, so a word
/// that merely ends in those letters is left alone.
fn strip_nothing(answer: String) -> String {
  case string.ends_with(answer, "NOTHING") {
    False -> answer
    True -> {
      let body = string.drop_end(answer, string.length("NOTHING"))
      case string.ends_with(body, "\n") || string.ends_with(body, " ") {
        True -> string.trim_end(body)
        False -> answer
      }
    }
  }
}

@target(erlang)
/// The exit status for an outcome.
pub fn exit_status(outcome: Outcome) -> Int {
  case outcome {
    Answered(_) -> 0
    Failed(_) -> 1
    NothingToReport -> 0
  }
}

@target(erlang)
/// Whether Telegram is to be told about an outcome.
pub fn should_notify(notify: settings.Notify, outcome: Outcome) -> Bool {
  case notify, outcome {
    _, NothingToReport -> False
    settings.OnEither, _ -> True
    settings.OnResult, Answered(_) -> True
    settings.OnFailure, Failed(_) -> True
    _, _ -> False
  }
}

@target(erlang)
/// The text sent to Telegram.
pub fn message_for(task: Task, outcome: Outcome) -> String {
  case outcome {
    Answered(text) -> "[" <> task.name <> "] " <> string.trim(text)
    Failed(reason) -> "[" <> task.name <> "] failed: " <> reason
    NothingToReport -> "[" <> task.name <> "] nothing to report"
  }
}

@target(erlang)
/// A conversation store that remembers nothing.
pub fn ephemeral_store() -> HistoryStore {
  history.whole(load: fn() { Ok(core.Session([], [])) }, save: fn(_) { Ok(Nil) })
}

@target(erlang)
fn store_for(task: Task, getenv: fn(String) -> String) -> HistoryStore {
  case task.memory {
    settings.Ephemeral -> ephemeral_store()
    settings.Remembered(name) ->
      history.jsonl_named(settings.history_directory_from(getenv), name)
  }
}

@target(erlang)
/// Where a run's output goes: this process's stdout and stderr, or, for a run
/// handed to a resident VM, back to the client that asked for it.
pub type Output {
  Output(out: fn(String) -> Nil, err: fn(String) -> Nil)
}

@target(erlang)
/// This process's stdout and stderr.
pub fn standard_output() -> Output {
  Output(out: io.println, err: to_stderr)
}

@target(erlang)
/// What the frontend saw. Its callbacks run in the turn's own process, so they
/// report to the run's process by message rather than through shared state:
/// a resident VM runs several tasks at once, and each has its own mailbox.
type Seen {
  SawAnswer(text: String)
  SawProblem(reason: String)
}

@target(erlang)
/// The last answer, and every problem line in the order they came.
fn collected(
  seen: Subject(Seen),
  answer: String,
  problems: List(String),
) -> #(String, List(String)) {
  case process.receive(seen, 0) {
    Ok(SawAnswer(text)) -> collected(seen, text, problems)
    Ok(SawProblem(reason)) ->
      collected(
        seen,
        answer,
        list.append(
          list.reverse(
            list.filter(string.split(reason, "\n"), fn(line) { line != "" }),
          ),
          problems,
        ),
      )
    Error(Nil) -> #(answer, list.reverse(problems))
  }
}

@target(erlang)
/// The frontend: it hands over the question once, keeps the answer and the
/// problems for `run`, and prints nothing itself.
fn frontend_of(seen: Subject(Seen)) -> Frontend(List(String)) {
  frontend.Frontend(
    name: "task",
    receive: fn(queue) -> #(List(String), Poll) {
      case queue {
        [] -> #([], Closed)
        [first, ..rest] -> #(
          rest,
          Received(frontend.incoming(
            frontend.conversation(id: "task", label: "task"),
            frontend.Say(first),
          )),
        )
      }
    },
    reply: Whole(
      status: fn(_conversation, _status) { Nil },
      send: fn(_conversation, text) { process.send(seen, SawAnswer(text)) },
      limit: 0,
    ),
    notify: fn(_conversation: Conversation, notice: Notice) {
      case notice {
        Problem(reason) -> process.send(seen, SawProblem(reason))
        Note(_) -> Nil
      }
    },
  )
}

@target(erlang)
/// Run the task to the end and exit the VM with its status.
pub fn main(task: Task) -> Nil {
  let status = run(task)
  halt(status)
}

@target(erlang)
/// Exit the VM with a status. For callers that ran `run_with` themselves.
pub fn exit(status: Int) -> Nil {
  halt(status)
}

@target(erlang)
/// Run the task and return its exit status.
pub fn run(task: Task) -> Int {
  run_with(task, settings.initial_question())
}

@target(erlang)
/// Run the task on a question the caller built, rather than the one in the
/// environment. This is how the watcher hands over its briefing.
pub fn run_with(task: Task, question: option.Option(String)) -> Int {
  run_in(task, question, host.getenv, standard_output(), None)
}

@target(erlang)
/// Run the task with the variables `getenv` reads instead of this process's,
/// writing to `output`. `shared`, when given, is the keeper of the task's
/// conversation, kept by the caller across runs; a task that remembers nothing
/// never uses it. This is how a resident VM runs a task it was handed
/// (`glanty_agent/task_server`).
pub fn run_in(
  task: Task,
  question: option.Option(String),
  getenv: fn(String) -> String,
  output: Output,
  shared: option.Option(fn(HistoryStore) -> Keeper),
) -> Int {
  case question, settings.from_lookup(getenv) {
    None, _ ->
      usage(output, "set GLANTY_PROMPT (or pass the prompt as arguments)")
    _, Error(reason) -> usage(output, reason)
    Some(question), Ok(options) ->
      case prompt_from(getenv, output) {
        Error(reason) -> usage(output, "system prompt: " <> reason)
        Ok(prompt) ->
          drive(task, options, prompt, question, getenv, output, shared)
      }
  }
}

@target(erlang)
fn usage(output: Output, reason: String) -> Int {
  output.err("configuration error: " <> reason)
  2
}

@target(erlang)
fn drive(
  task: Task,
  options: Settings,
  prompt: String,
  question: String,
  getenv: fn(String) -> String,
  output: Output,
  shared: option.Option(fn(HistoryStore) -> Keeper),
) -> Int {
  let seen = process.new_subject()
  let store = store_for(task, getenv)
  let extras = case shared, task.memory {
    Some(keeper_of), settings.Remembered(_) ->
      serve.Extras(
        ..serve.no_extras,
        keeper: Some(fn(_conversation) { keeper_of(store) }),
      )
    _, _ -> serve.no_extras
  }
  serve.run_extended(
    serve.Options(
      engine: serve.engine(options),
      history: fn(_conversation) { store },
      memory: fn(_conversation) { "" },
      prompt: prompt <> "\n\n" <> unattended_rule,
      max_failures: 1,
    ),
    serve.unchanged(),
    serve.Limits(
      wait: serve.tool_wait,
      parallel: serve.parallel_from_environment(),
    ),
    extras,
    frontend_of(seen),
    [question],
  )
  let #(answer, problems) = collected(seen, "", [])
  let outcome = outcome_of(answer, problems)
  case outcome {
    Answered(text) -> output.out(string.trim(text))
    Failed(reason) -> output.err("task " <> task.name <> " failed: " <> reason)
    NothingToReport -> output.err("task " <> task.name <> ": nothing to report")
  }
  record_outcome(task, outcome)
  tell(
    task,
    outcome,
    failure_streak(task, outcome, getenv, output),
    getenv,
    output,
  )
  exit_status(outcome)
}

@target(erlang)
/// Tell Telegram how the run went, when the task asks for it. A notification
/// that cannot be sent is reported and otherwise ignored: it must not change
/// the status of a run that did its work.
///
/// `streak` is how many runs in a row, this one included, have failed. A task
/// that keeps failing is reported at logarithmic intervals (`spacing`), so a
/// timer that fires every few minutes during an outage does not fill the chat.
fn tell(
  task: Task,
  outcome: Outcome,
  streak: Int,
  getenv: fn(String) -> String,
  output: Output,
) -> Nil {
  use <- bool.guard(when: !should_notify(task.notify, outcome), return: Nil)
  use <- bool.guard(when: !worth_telling(outcome, streak), return: Nil)
  case telegram.from_lookup(getenv) {
    Error(reason) -> output.err("notification skipped: " <> reason)
    Ok(config) ->
      case chat_for(config, getenv) {
        None -> output.err("notification skipped: no chat to send to")
        Some(chat) ->
          telegram.send_text(
            config,
            frontend.conversation(id: chat, label: task.name),
            message_for(task, outcome) <> spacing.in_a_row(streak),
          )
      }
  }
}

@target(erlang)
/// Whether an outcome is told, given how many runs in a row have failed. Only
/// failures are spaced out: an answer is always news.
pub fn worth_telling(outcome: Outcome, streak: Int) -> Bool {
  case outcome {
    Failed(_) -> spacing.worth_reporting(streak)
    _ -> True
  }
}

@target(erlang)
/// Count this run into the task's run of failures and return the new length:
/// one more after a failure, zero after anything else. Runs are separate
/// processes, so the count lives in a file beside the task's history. A count
/// that cannot be read starts again from zero, which at worst reports a
/// failure early.
fn failure_streak(
  task: Task,
  outcome: Outcome,
  getenv: fn(String) -> String,
  output: Output,
) -> Int {
  let directory =
    filepath.join(settings.history_directory_from(getenv), "task-failures")
  let path = filepath.join(directory, task.name)
  let streak = case outcome {
    Failed(_) ->
      case simplifile.read(path) {
        Ok(text) -> result.unwrap(int.parse(string.trim(text)), 0) + 1
        Error(_) -> 1
      }
    _ -> 0
  }
  let saved = {
    use _ <- result.try(simplifile.create_directory_all(directory))
    simplifile.write(path, int.to_string(streak))
  }
  case saved {
    Ok(_) -> Nil
    Error(error) ->
      output.err(
        "could not record the failure count: "
        <> simplifile.describe_error(error),
      )
  }
  streak
}

@target(erlang)
/// `GLANTY_NOTIFY_CHAT` if set, else the first allowed user: a private chat
/// with a user has the user's id as its chat id.
fn chat_for(
  config: telegram.Config,
  getenv: fn(String) -> String,
) -> option.Option(String) {
  case string.trim(getenv("GLANTY_NOTIFY_CHAT")), config.allowed_users {
    "", [first, ..] -> Some(int.to_string(first))
    "", [] -> None
    chat, _ -> Some(chat)
  }
}

@target(erlang)
@external(erlang, "glanty_agent_task_ffi", "to_stderr")
fn to_stderr(text: String) -> Nil

@target(erlang)
@external(erlang, "glanty_agent_task_ffi", "halt")
fn halt(status: Int) -> Nil

@target(erlang)
/// The system prompt the environment selects, the way the CLI resolves it, but
/// with the provenance line on stderr: stdout is the answer and only that.
fn prompt_from(
  getenv: fn(String) -> String,
  output: Output,
) -> Result(String, String) {
  use resolution <- result.map(
    prompt_source.resolve(
      getenv: getenv,
      read_file: fn(path) { prompt_source.load(prompt_source.file(path)) },
      fallback: fn() { Ok(settings.default_persona) },
    ),
  )
  list.each(resolution.warnings, fn(warning) {
    output.err("warning: " <> warning)
  })
  output.err(prompt_source.describe(resolution.prompt))
  resolution.prompt.text
}

@target(erlang)
/// A `task_finished` event: which task, and how it ended. A task run is too
/// short-lived to be scraped, so the journal line is what is left of it.
fn record_outcome(task: Task, outcome: Outcome) -> Nil {
  let #(label, detail) = case outcome {
    Answered(text) -> #("answered", [
      #("answer", json.string(telemetry.clip(text, 300))),
    ])
    Failed(reason) -> #("failed", [
      #("reason", json.string(telemetry.clip(reason, 500))),
    ])
    NothingToReport -> #("nothing_to_report", [])
  }
  telemetry.event("task_finished", [
    #("task", json.string(task.name)),
    #("outcome", json.string(label)),
    ..detail
  ])
}
