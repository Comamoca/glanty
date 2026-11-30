//// Scheduled tasks run inside the resident VM instead of a VM of their own.
////
//// systemd still decides when a task runs, kills one that outlives its
//// timeout and keeps its output in the journal. What changes is what its unit
//// starts: the `glanty-agent` launcher, finding this server's socket, sends
//// the run here over a Unix socket and relays what comes back, instead of
//// booting a VM, reading the task's whole conversation from disk and throwing
//// both away a few seconds later. A run of a task that is two minutes apart
//// from the last one finds its conversation's keeper (`glanty_agent/keeper`)
//// still holding what it read.
////
//// A request carries the client's whole environment. Settings, the system
//// prompt, the task's own variables and the notification are read from it,
//// so a task runs with the model and prompt its unit gives it, not the bot's.
//// A few variables are read deeper down, straight from this VM's
//// environment; when the client's value of one of those differs from this
//// VM's, the request is refused and the launcher runs the task itself, the
//// way it always did. Refusing costs a cold start; running with the wrong
//// value would change what the task does without anyone noticing.
////
//// Tools that register schedules (`glanty_agent/schedule`) read
//// `GLANTY_AGENT_BIN`, `GLANTY_SCHEDULE_ENV_FILE` and `PATH` from this VM:
//// a task run here registers schedules the way the bot does.
////
//// `GLANTY_TASK_SERVER=0` turns the server off. `GLANTY_TASK_SOCKET` moves
//// the socket from `$XDG_RUNTIME_DIR/glanty-tasks.sock` (or
//// `/run/user/<uid>/glanty-tasks.sock`). `GLANTY_TASK_MAX_PARALLEL` bounds the
//// runs at once, apart from the bot's own turns. Erlang only.

@target(erlang)
import glanty_agent/history.{type HistoryStore}
@target(erlang)
import glanty_agent/keeper.{type Keeper}
@target(erlang)
import glanty_agent/settings
@target(erlang)
import glanty_agent/task
@target(erlang)
import glanty_agent/telemetry
@target(erlang)
import glanty_llm/host
import gleam/dict.{type Dict}
import gleam/dynamic/decode
@target(erlang)
import gleam/erlang/process
import gleam/json
import gleam/list
@target(erlang)
import gleam/option.{None, Some}
@target(erlang)
import gleam/otp/actor
@target(erlang)
import gleam/otp/factory_supervisor
@target(erlang)
import gleam/otp/static_supervisor
@target(erlang)
import gleam/otp/supervision
import gleam/result
import gleam/string

/// The status that tells the launcher to run the task itself.
pub const refused = 75

/// Runs at once when `GLANTY_TASK_MAX_PARALLEL` does not say.
pub const default_parallel = 4

/// Variables a task run reads from the VM's own environment rather than from
/// its request. The client must agree with this VM on each of them.
pub const must_match = [
  "GLANTY_SHELL_WRAPPER", "GLANTY_WATCH", "GLANTY_WATCH_TASK_RUNS",
  "GLANTY_PROVIDERS_CONFIG", "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME",
]

/// What a client asks for.
pub type Request {
  Request(
    environment: Dict(String, String),
    directory: String,
    arguments: List(String),
  )
}

/// Parse a request line.
pub fn parse(line: String) -> Result(Request, String) {
  let decoder = {
    use environment <- decode.field(
      "env",
      decode.dict(decode.string, decode.string),
    )
    use directory <- decode.field("cwd", decode.string)
    use arguments <- decode.field("args", decode.list(decode.string))
    decode.success(Request(environment:, directory:, arguments:))
  }
  json.parse(line, decoder)
  |> result.replace_error("the request is not one this server understands")
}

/// Whether this VM can run `request` the way its own VM would, given this
/// VM's working directory and environment.
pub fn admissible(
  request: Request,
  directory: String,
  own: fn(String) -> String,
) -> Result(Nil, String) {
  let theirs = lookup(request)
  case request.arguments, request.directory == directory {
    [_, ..], _ -> Error("the prompt came as arguments")
    _, False -> Error("the working directory differs: " <> request.directory)
    [], True ->
      case string.trim(theirs("GLANTY_WATCH")) {
        "" ->
          case list.filter(must_match, fn(name) { theirs(name) != own(name) }) {
            [] -> Ok(Nil)
            differing -> Error("these differ: " <> string.join(differing, ", "))
          }
        _ -> Error("a watcher tick runs on its own")
      }
  }
}

/// The request's environment as a `getenv`.
pub fn lookup(request: Request) -> fn(String) -> String {
  fn(name) { dict.get(request.environment, name) |> result.unwrap("") }
}

@target(erlang)
/// The name of the supervisor of task conversations' keepers.
pub type Keepers =
  process.Name(factory_supervisor.Message(#(HistoryStore, String), Keeper))

@target(erlang)
/// Whether `GLANTY_TASK_SERVER` leaves the server on.
pub fn enabled() -> Bool {
  case string.lowercase(string.trim(host.getenv("GLANTY_TASK_SERVER"))) {
    "0" | "off" | "false" | "no" -> False
    _ -> True
  }
}

@target(erlang)
/// The task server as part of a supervision tree: the supervisor of the task
/// conversations' keepers, and the listener. They are restarted together,
/// because the listener's table is how a run finds its keeper: a listener
/// restarted alone would start a second keeper for a conversation that
/// already has one. A keeper that dies is not restarted; the next run of its
/// task starts another.
pub fn supervised(
  keepers: Keepers,
) -> supervision.ChildSpecification(static_supervisor.Supervisor) {
  static_supervisor.new(static_supervisor.OneForAll)
  |> static_supervisor.restart_tolerance(intensity: 5, period: 60)
  |> static_supervisor.add(
    factory_supervisor.worker_child(start_keeper)
    |> factory_supervisor.restart_strategy(supervision.Temporary)
    |> factory_supervisor.named(keepers)
    |> factory_supervisor.supervised,
  )
  |> static_supervisor.add(supervision.worker(fn() { listen(keepers) }))
  |> static_supervisor.supervised
}

@target(erlang)
fn start_keeper(
  argument: #(HistoryStore, String),
) -> actor.StartResult(Keeper) {
  let #(store, name) = argument
  let started = keeper.start_named(store, "task " <> name)
  Ok(actor.Started(pid: keeper.pid(started), data: started))
}

@target(erlang)
/// Start the listener. One that cannot listen is reported, and a process that
/// does nothing takes its place: without the server, tasks run on their own
/// as they did before it, which is no reason to stop the bot.
fn listen(keepers: Keepers) -> actor.StartResult(Nil) {
  let path = socket_path(host.getenv, uid())
  let limit =
    settings.int_or(host.getenv("GLANTY_TASK_MAX_PARALLEL"), default_parallel)
  case
    serve(path, limit, fn(line, emit) { handle(keepers, line, emit) }, report)
  {
    Ok(pid) -> {
      log("task server: listening on " <> path)
      Ok(actor.Started(pid:, data: Nil))
    }
    Error(reason) -> {
      log("task server: not started: " <> reason)
      Ok(actor.Started(pid: process.spawn(process.sleep_forever), data: Nil))
    }
  }
}

/// Where the socket is, the way the launcher works it out too.
pub fn socket_path(getenv: fn(String) -> String, uid: String) -> String {
  case string.trim(getenv("GLANTY_TASK_SOCKET")) {
    "" -> {
      let directory = case string.trim(getenv("XDG_RUNTIME_DIR")) {
        "" -> "/run/user/" <> uid
        given -> given
      }
      directory <> "/glanty-tasks.sock"
    }
    given -> given
  }
}

@target(erlang)
fn handle(
  keepers: Keepers,
  line: String,
  emit: fn(String, String) -> Nil,
) -> Int {
  let output =
    task.Output(out: fn(text) { emit("o", text) }, err: fn(text) {
      emit("e", text)
    })
  let admitted = {
    use request <- result.try(parse(line))
    use Nil <- result.try(admissible(request, cwd(), host.getenv))
    let getenv = lookup(request)
    case settings.task_from_lookup(getenv) {
      Some(job) -> Ok(#(job, getenv))
      None -> Error("GLANTY_TASK is not set")
    }
  }
  case admitted {
    Error(reason) -> {
      telemetry.count("glanty_task_server_runs_total", [#("result", "refused")])
      log("task server: refused, the launcher runs it itself: " <> reason)
      refused
    }
    Ok(#(job, getenv)) -> {
      telemetry.count("glanty_task_server_runs_total", [#("result", "run")])
      emit("task", job.name)
      let key = settings.history_directory_from(getenv) <> "\n" <> job.name
      let question = case string.trim(getenv("GLANTY_PROMPT")) {
        "" -> None
        prompt -> Some(prompt)
      }
      task.run_in(
        job,
        question,
        getenv,
        output,
        Some(fn(store) { shared_keeper(keepers, key, store) }),
      )
    }
  }
}

@target(erlang)
/// A `task_run_stats` event: what one run cost inside this VM. Since the run
/// is no longer a process of its own, the CPU and memory systemd records for
/// the unit are the client's, and this is where the run's own are.
fn report(
  name: String,
  status: Int,
  abandoned: Bool,
  numbers: List(#(String, Int)),
) -> Nil {
  let task = case name {
    "" -> json.null()
    _ -> json.string(name)
  }
  telemetry.event("task_run_stats", [
    #("task", task),
    #("status", json.int(status)),
    #("abandoned", json.bool(abandoned)),
    ..list.map(numbers, fn(pair) { #(pair.0, json.int(pair.1)) })
  ])
}

@target(erlang)
/// The keeper of the conversation `key` names, started on first use and kept
/// for the runs after it. One that died is replaced. Two runs asking at once
/// get the same one: the table admits one keeper per conversation, so the
/// file never has two writers.
fn shared_keeper(keepers: Keepers, key: String, store: HistoryStore) -> Keeper {
  case registry_lookup(key) {
    Ok(found) ->
      case keeper.alive(found) {
        True -> found
        False -> {
          registry_delete(key)
          shared_keeper(keepers, key, store)
        }
      }
    Error(Nil) -> {
      let started = case
        factory_supervisor.start_child(
          factory_supervisor.get_by_name(keepers),
          #(store, name_of(key)),
        )
      {
        Ok(started) -> started.data
        // The supervisor of keepers is restarting: this run gets a keeper of
        // its own, which goes when the run does.
        Error(_) -> keeper.start_named(store, "task " <> name_of(key))
      }
      case registry_insert_new(key, started, keeper.pid(started)) {
        True -> started
        False -> {
          keeper.stop(started)
          shared_keeper(keepers, key, store)
        }
      }
    }
  }
}

/// The task's name, from the key `shared_keeper` files its keeper under.
fn name_of(key: String) -> String {
  case string.split(key, "\n") |> list.last {
    Ok(name) -> name
    Error(Nil) -> key
  }
}

@target(erlang)
fn log(text: String) -> Nil {
  host_stderr(text)
}

@target(erlang)
@external(erlang, "glanty_agent_task_ffi", "to_stderr")
fn host_stderr(text: String) -> Nil

@target(erlang)
@external(erlang, "glanty_agent_task_server_ffi", "serve")
fn serve(
  path: String,
  limit: Int,
  handle: fn(String, fn(String, String) -> Nil) -> Int,
  report: fn(String, Int, Bool, List(#(String, Int))) -> Nil,
) -> Result(process.Pid, String)

@target(erlang)
@external(erlang, "glanty_agent_task_server_ffi", "uid")
fn uid() -> String

@target(erlang)
@external(erlang, "glanty_agent_task_server_ffi", "cwd")
fn cwd() -> String

@target(erlang)
@external(erlang, "glanty_agent_task_server_ffi", "registry_lookup")
fn registry_lookup(key: String) -> Result(Keeper, Nil)

@target(erlang)
@external(erlang, "glanty_agent_task_server_ffi", "registry_insert_new")
fn registry_insert_new(key: String, keeper: Keeper, pid: process.Pid) -> Bool

@target(erlang)
@external(erlang, "glanty_agent_task_server_ffi", "registry_delete")
fn registry_delete(key: String) -> Nil
