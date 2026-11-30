//// The watcher's own to-do list: work it decided to do about what it saw.
////
//// A woken watcher used to have one run to act on the news. Work that does not
//// fit in one run (a lookup that needs a second pass, a proof of concept) was
//// lost, and the same news could start the same work twice. The ledger keeps
//// that work between runs:
////
//// ```text
//// add -> Open --run--> Doing --done--> Done
////                       |    \--drop--> Dropped
////                       \-- too many runs --> Dropped ("gave up")
//// ```
////
//// - A task remembers which observation it came from, and a second task from
////   the same one is refused, finished or not (`again` overrides).
//// - One run may add one task. Picking what is worth doing is the point.
//// - A pending task wakes the watcher on a tick with no news, so unfinished
////   work continues. It is given up after `max_runs` runs, so a task the model
////   never closes cannot wake it for ever.
////
//// The ledger is `<history dir>/watch/tasks.json`. The tools are offered only
//// to a watching run (`GLANTY_WATCH=1`).

import glanty/core
import glanty/runtime
import glanty_agent/settings
import glanty_llm/host
import glanty_value
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

pub type Status {
  Open
  Doing
  Done
  Dropped
}

pub type Task {
  Task(
    id: String,
    kind: String,
    title: String,
    detail: String,
    /// The observation id it came from, or "".
    from: String,
    status: Status,
    created: Int,
    touched: Int,
    /// How many runs have been handed this task after the one that made it.
    runs: Int,
    /// What was done and found, or why it was dropped.
    result: String,
  )
}

pub type Ledger {
  Ledger(seq: Int, tasks: List(Task))
}

pub fn new() -> Ledger {
  Ledger(seq: 0, tasks: [])
}

/// The kinds of work, and what doing each one means.
pub const kinds = [
  #("research", "look into it and write down what you found"),
  #("reply", "draft a reply; do not send it"),
  #("remind", "put the deadline and the errand in one line for the report"),
  #("check", "verify it with your tools: fetch the URL, read the file"),
  #("note", "leave a note that can be read later"),
  #("build", "make or try something; give the path of the result"),
]

/// At most this many tasks wait at once. More is a sign of adding, not doing.
pub const max_pending = 5

/// Runs a task gets after the one that made it, unless
/// `GLANTY_WATCH_TASK_RUNS` says otherwise.
pub const default_max_runs = 3

pub fn is_pending(task: Task) -> Bool {
  task.status == Open || task.status == Doing
}

/// The pending tasks, oldest first.
pub fn pending(ledger: Ledger) -> List(Task) {
  ledger.tasks
  |> list.filter(is_pending)
  |> list.sort(fn(a, b) { int.compare(a.created, b.created) })
}

/// Add a task. `started` is when the current run started: a task created at or
/// after it means this run already added one.
pub fn add(
  ledger: Ledger,
  kind kind: String,
  title title: String,
  detail detail: String,
  from from: String,
  again again: Bool,
  now now: Int,
  started started: Int,
) -> Result(#(Ledger, Task), String) {
  let title = string.trim(title)
  let from = string.trim(from)
  use <- bool.guard(
    !result.is_ok(list.key_find(kinds, kind)),
    Error(
      "kind must be one of "
      <> string.join(list.map(kinds, fn(k) { k.0 }), ", "),
    ),
  )
  use <- bool.guard(title == "", Error("title must not be empty"))
  let earlier = case from, again {
    "", _ | _, True -> []
    _, False -> list.filter(ledger.tasks, fn(t) { t.from == from })
  }
  use <- bool.lazy_guard(earlier != [], fn() {
    Error(
      "already have "
      <> string.join(
        list.map(earlier, fn(t) {
          t.id <> " [" <> status_name(t.status) <> "] " <> t.title
        }),
        ", ",
      )
      <> " from "
      <> from
      <> "; set again to make another",
    )
  })
  use <- bool.guard(
    list.any(ledger.tasks, fn(t) { t.created >= started }),
    Error("this run already added a task; one per run"),
  )
  use <- bool.guard(
    list.length(pending(ledger)) >= max_pending,
    Error(
      "already "
      <> int.to_string(max_pending)
      <> " tasks waiting; finish or drop one first",
    ),
  )
  let seq = ledger.seq + 1
  let task =
    Task(
      id: "t" <> string.pad_start(int.to_string(seq), 4, "0"),
      kind: kind,
      title: title,
      detail: string.trim(detail),
      from: from,
      status: Doing,
      created: now,
      touched: now,
      runs: 0,
      result: "",
    )
  Ok(#(Ledger(seq: seq, tasks: list.append(ledger.tasks, [task])), task))
}

/// Close a pending task as `Done` or `Dropped`, with what came of it.
pub fn close(
  ledger: Ledger,
  id: String,
  status: Status,
  outcome: String,
  now: Int,
) -> Result(Ledger, String) {
  case list.find(ledger.tasks, fn(t) { t.id == id }) {
    Error(_) -> Error("no task " <> id)
    Ok(task) ->
      case is_pending(task) {
        False -> Error(id <> " is already " <> status_name(task.status))
        True ->
          Ok(replace(
            ledger,
            Task(
              ..task,
              status: status,
              touched: now,
              result: string.trim(outcome),
            ),
          ))
      }
  }
}

/// Note a progress line on a pending task, leaving it pending: what was done
/// so far and what the next run should do.
pub fn progress(
  ledger: Ledger,
  id: String,
  note: String,
  now: Int,
) -> Result(Ledger, String) {
  case list.find(ledger.tasks, fn(t) { t.id == id }) {
    Error(_) -> Error("no task " <> id)
    Ok(task) ->
      case is_pending(task) {
        False -> Error(id <> " is " <> status_name(task.status))
        True ->
          Ok(replace(
            ledger,
            Task(..task, touched: now, result: string.trim(note)),
          ))
      }
  }
}

fn replace(ledger: Ledger, task: Task) -> Ledger {
  Ledger(
    ..ledger,
    tasks: list.map(ledger.tasks, fn(t) {
      case t.id == task.id {
        True -> task
        False -> t
      }
    }),
  )
}

/// A run is about to be handed the pending tasks. Each one counts the run;
/// a task that has had `max_runs` already is dropped instead and returned
/// in the second list, so the caller can say so.
pub fn begin_run(
  ledger: Ledger,
  now: Int,
  max_runs: Int,
) -> #(Ledger, List(Task)) {
  let #(given_up, tasks) =
    list.map_fold(ledger.tasks, [], fn(given_up, task) {
      case is_pending(task) {
        False -> #(given_up, task)
        True ->
          case task.runs >= max_runs {
            True -> {
              let dropped =
                Task(
                  ..task,
                  status: Dropped,
                  touched: now,
                  result: "gave up after "
                    <> int.to_string(task.runs)
                    <> " runs. "
                    <> task.result,
                )
              #([dropped, ..given_up], dropped)
            }
            False -> #(
              given_up,
              Task(..task, status: Doing, runs: task.runs + 1, touched: now),
            )
          }
      }
    })
  #(Ledger(..ledger, tasks: tasks), list.reverse(given_up))
}

// --- Text for the model ------------------------------------------------------

/// The pending tasks as the watcher's prompt shows them, or "" when there
/// are none.
pub fn render_pending(ledger: Ledger) -> String {
  case pending(ledger) {
    [] -> ""
    tasks ->
      "Your unfinished tasks from earlier runs (continue the first one; close each with watch_task_done or watch_task_drop, or record progress with watch_task_progress):\n"
      <> string.join(list.map(tasks, line), "\n")
  }
}

pub fn line(task: Task) -> String {
  let base =
    "- "
    <> task.id
    <> " ["
    <> task.kind
    <> ", "
    <> status_name(task.status)
    <> "] "
    <> task.title
  let detail = case task.detail {
    "" -> ""
    text -> "\n    background: " <> text
  }
  let from = case task.from {
    "" -> ""
    id -> "\n    from: " <> id
  }
  let outcome = case task.result {
    "" -> ""
    text -> "\n    so far: " <> text
  }
  base <> detail <> from <> outcome
}

pub fn status_name(status: Status) -> String {
  case status {
    Open -> "open"
    Doing -> "doing"
    Done -> "done"
    Dropped -> "dropped"
  }
}

fn status_of(name: String) -> Status {
  case name {
    "open" -> Open
    "done" -> Done
    "dropped" -> Dropped
    _ -> Doing
  }
}

// --- Persistence -------------------------------------------------------------

pub fn encode(ledger: Ledger) -> String {
  json.object([
    #("seq", json.int(ledger.seq)),
    #(
      "tasks",
      json.array(ledger.tasks, fn(t) {
        json.object([
          #("id", json.string(t.id)),
          #("kind", json.string(t.kind)),
          #("title", json.string(t.title)),
          #("detail", json.string(t.detail)),
          #("from", json.string(t.from)),
          #("status", json.string(status_name(t.status))),
          #("created", json.int(t.created)),
          #("touched", json.int(t.touched)),
          #("runs", json.int(t.runs)),
          #("result", json.string(t.result)),
        ])
      }),
    ),
  ])
  |> json.to_string
}

/// An unreadable ledger is an empty one: losing the list beats a watcher that
/// cannot start.
pub fn decode(text: String) -> Ledger {
  let task = {
    use id <- decode.field("id", decode.string)
    use kind <- decode.optional_field("kind", "note", decode.string)
    use title <- decode.optional_field("title", "", decode.string)
    use detail <- decode.optional_field("detail", "", decode.string)
    use from <- decode.optional_field("from", "", decode.string)
    use status <- decode.optional_field("status", "doing", decode.string)
    use created <- decode.optional_field("created", 0, decode.int)
    use touched <- decode.optional_field("touched", 0, decode.int)
    use runs <- decode.optional_field("runs", 0, decode.int)
    use outcome <- decode.optional_field("result", "", decode.string)
    decode.success(Task(
      id:,
      kind:,
      title:,
      detail:,
      from:,
      status: status_of(status),
      created:,
      touched:,
      runs:,
      result: outcome,
    ))
  }
  let ledger = {
    use seq <- decode.optional_field("seq", 0, decode.int)
    use tasks <- decode.optional_field("tasks", [], decode.list(task))
    decode.success(Ledger(seq:, tasks:))
  }
  json.parse(text, ledger) |> result.unwrap(new())
}

pub fn path() -> String {
  settings.history_directory() <> "/watch/tasks.json"
}

pub fn load() -> Ledger {
  simplifile.read(path())
  |> result.map(decode)
  |> result.unwrap(new())
}

pub fn save(ledger: Ledger) -> Result(Nil, String) {
  let _created =
    simplifile.create_directory_all(settings.history_directory() <> "/watch")
  let temporary = path() <> ".tmp"
  simplifile.write(temporary, encode(ledger))
  |> result.try(fn(_) { simplifile.rename(temporary, path()) })
  |> result.map_error(simplifile.describe_error)
}

/// Whether this run is the watcher's (`GLANTY_WATCH=1`).
pub fn watching() -> Bool {
  case string.lowercase(string.trim(host.getenv("GLANTY_WATCH"))) {
    "1" | "true" | "yes" -> True
    _ -> False
  }
}

/// `GLANTY_WATCH_TASK_RUNS`, or the default.
pub fn max_runs() -> Int {
  settings.int_or(host.getenv("GLANTY_WATCH_TASK_RUNS"), default_max_runs)
}

// --- Tools -------------------------------------------------------------------

/// The ledger tools, for a watching run; none otherwise.
pub fn tools() -> List(runtime.Tool) {
  case watching() {
    False -> []
    True -> tools_at(now(), load, save, now)
  }
}

/// The tools over an injected ledger, so a test can run them without a disk
/// or a clock. `started` is when this run started.
pub fn tools_at(
  started: Int,
  read: fn() -> Ledger,
  write: fn(Ledger) -> Result(Nil, String),
  clock: fn() -> Int,
) -> List(runtime.Tool) {
  let store = fn(ledger: Ledger, said: String) {
    write(ledger)
    |> result.map(fn(_) { said })
    |> result.map_error(fn(reason) {
      core.ToolFailed("could not save the task list: " <> reason)
    })
  }
  let refused = fn(reason: String) { core.InvalidArguments(reason) }
  [
    tool(
      "watch_task_add",
      "Make a task from something the watcher saw that is worth real work, and start on it now. At most one per run, and never a second one from the same observation. Chat, impressions and small talk are not tasks; when unsure, do not make one. kind is one of: "
        <> string.join(
        list.map(kinds, fn(k) { k.0 <> " (" <> k.1 <> ")" }),
        "; ",
      )
        <> ". title says the work with a verb. from is the observation id it came from.",
      "{\"type\":\"object\",\"properties\":{\"kind\":{\"type\":\"string\",\"enum\":["
        <> string.join(list.map(kinds, fn(k) { "\"" <> k.0 <> "\"" }), ",")
        <> "]},\"title\":{\"type\":\"string\"},\"detail\":{\"type\":\"string\"},\"from\":{\"type\":\"string\"},\"again\":{\"type\":\"boolean\"}},\"required\":[\"kind\",\"title\",\"from\"]}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use kind <- result.try(text(args, "kind"))
        use title <- result.try(text(args, "title"))
        use from <- result.try(text(args, "from"))
        let detail = option.unwrap(optional_text(args, "detail"), "")
        let again = optional_bool(args, "again")
        use #(ledger, task) <- result.try(
          add(
            read(),
            kind:,
            title:,
            detail:,
            from:,
            again:,
            now: clock(),
            started:,
          )
          |> result.map_error(refused),
        )
        store(ledger, "made " <> line(task))
      },
    ),
    tool(
      "watch_task_list",
      "List the watcher's tasks: the pending ones, or all of them with all set to true.",
      "{\"type\":\"object\",\"properties\":{\"all\":{\"type\":\"boolean\"}}}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        let ledger = read()
        let shown = case optional_bool(args, "all") {
          True -> ledger.tasks
          False -> pending(ledger)
        }
        case shown {
          [] -> Ok("no tasks")
          tasks -> Ok(string.join(list.map(tasks, line), "\n"))
        }
      },
    ),
    tool(
      "watch_task_progress",
      "Record how far a pending task got and what the next run should do, when it cannot be finished in this run. The task stays pending.",
      "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"},\"note\":{\"type\":\"string\"}},\"required\":[\"id\",\"note\"]}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use id <- result.try(text(args, "id"))
        use note <- result.try(text(args, "note"))
        use ledger <- result.try(
          progress(read(), id, note, clock()) |> result.map_error(refused),
        )
        store(ledger, "noted progress on " <> id)
      },
    ),
    close_tool(
      "watch_task_done",
      "Close a task as done, with what you did and what you found (paths of anything you made).",
      "result",
      Done,
      read,
      clock,
      store,
      refused,
    ),
    close_tool(
      "watch_task_drop",
      "Close a task without doing it, with why.",
      "why",
      Dropped,
      read,
      clock,
      store,
      refused,
    ),
  ]
}

fn close_tool(
  name: String,
  description: String,
  field: String,
  status: Status,
  read: fn() -> Ledger,
  clock: fn() -> Int,
  store: fn(Ledger, String) -> Result(String, core.ToolFailure),
  refused: fn(String) -> core.ToolFailure,
) -> runtime.Tool {
  tool(
    name,
    description,
    "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"},\""
      <> field
      <> "\":{\"type\":\"string\"}},\"required\":[\"id\",\""
      <> field
      <> "\"]}",
    fn(arguments) {
      use args <- result.try(parse(arguments))
      use id <- result.try(text(args, "id"))
      use outcome <- result.try(text(args, field))
      use ledger <- result.try(
        close(read(), id, status, outcome, clock()) |> result.map_error(refused),
      )
      store(ledger, id <> " is " <> status_name(status))
    },
  )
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

fn optional_bool(args: glanty_value.Value, name: String) -> Bool {
  case entry(args, name) {
    Some(glanty_value.Boolean(value)) -> value
    _ -> False
  }
}

/// Seconds since the epoch.
pub fn now() -> Int {
  wall_ms() / 1000
}

@external(erlang, "glanty_agent_ffi", "wall_ms")
@external(javascript, "./ffi.mjs", "wallMs")
fn wall_ms() -> Int
