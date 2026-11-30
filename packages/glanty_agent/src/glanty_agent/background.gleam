//// Running tools in BEAM processes.
////
//// Two things live here. `Runner` is what `glanty_agent/serve` runs every tool
//// call through: each call of a turn starts in a process of its own the moment
//// the model asks for it, and the turn collects the results as the state
//// machine in `glanty_agent/jobs` decides. The `*_background_task` tools are
//// older and narrower: they let the model start a job by hand and poll it.
////
//// Both are Erlang only. On JavaScript a `Runner` launches nothing, so every
//// call is run in place, the way it always was there.

import glanty/core
import glanty/runtime
import glanty_agent/frontend.{type Incoming}
import glanty_agent/jobs
@target(erlang)
import glanty_value
@target(erlang)
import gleam/dict.{type Dict}
@target(erlang)
import gleam/erlang/process
@target(erlang)
import gleam/json
@target(erlang)
import gleam/list
@target(erlang)
import gleam/result
@target(erlang)
import gleam/string

/// The name a result that came back after its turn is recorded under. It looks
/// like a tool call in the history, because that is the shape that keeps every
/// call next to its result, but nothing can call it.
pub const late_tool = "background_result"

/// What the model is told when it tries to call `late_tool` anyway, which it
/// does because it saw the name in the history.
pub const late_tool_explained =
  "background_result is not a tool and cannot be called. It is how the result of a call that outlived its turn is recorded, and that result is already in this conversation: read it there instead of asking for it again. If it is not there yet, it will be added when the call finishes; do not poll for it."

/// What `get_background_task` and `cancel_background_task` say about a job id
/// they do not hold. The model most often asks with the id of a call that
/// outlived its turn, whose result reaches the conversation by itself.
pub const job_not_found =
  "No background job with this id is waiting to be collected: its result was already collected, or the id is not one start_background_task returned in this turn. A tool call that outlived its turn is not a job to poll; its result is added to this conversation automatically, as a background_result with this call_id, when it finishes. If that is already in the conversation, it is the result. Do not ask for this id again."

/// The tools whose jobs are kept by the process that runs them. They run in
/// the turn's own process rather than one of their own, because a job started
/// in one process cannot be found from another.
pub const manual_tools = [
  "start_background_task", "get_background_task", "cancel_background_task",
]

/// A tool under `late_tool` that only explains it cannot be called. It is
/// handed to the runtime so that a call to the name gets that explanation
/// instead of "unknown tool", and it is never declared to the model.
pub fn late_stub() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: late_tool,
      description: late_tool_explained,
      parameters: "{\"type\":\"object\"}",
    ),
    run: fn(_arguments) { Error(core.ToolFailed(late_tool_explained)) },
  )
}

/// How a tool call of a turn got its result.
pub type Claimed {
  /// The result, which the user has already been shown.
  Answered(outcome: jobs.Outcome)
  /// The wait ran out. The work goes on and its result joins later.
  StillRunning
  /// Nothing was launched for this call; the caller runs it in place.
  RunHere
}

@target(erlang)
pub opaque type Runner {
  Runner(subject: process.Subject(Message), wait: Int)
}

@target(javascript)
pub opaque type Runner {
  Runner
}

@target(erlang)
type Message {
  Launch(
    turn: Int,
    call: core.ToolCall,
    origin: Incoming,
    work: fn() -> jobs.Outcome,
  )
  Claim(
    turn: Int,
    name: String,
    arguments: String,
    reply: process.Subject(jobs.Answer),
  )
  Finished(key: Int, outcome: jobs.Outcome)
  Down(down: process.Down)
  Expired(key: Int)
  EndTurn(turn: Int)
  TakeLate(reply: process.Subject(List(jobs.Job(Incoming))))
  Outstanding(reply: process.Subject(Int))
  Stop
}

@target(erlang)
type State {
  State(
    subject: process.Subject(Message),
    registry: jobs.Registry(Incoming, process.Subject(jobs.Answer)),
    monitors: Dict(process.Monitor, Int),
    wait: Int,
    /// For each turn, the claim the registry is serving now. `jobs` serves
    /// one claim per turn at a time, so this is how the runner knows when
    /// the next one may go in.
    serving: Dict(Int, process.Subject(jobs.Answer)),
    /// For each turn, the claims that came in while another of the same turn
    /// was being served, oldest first. A driver that collects the calls of a
    /// turn at the same time sends them together.
    queued: Dict(Int, List(Queued)),
  )
}

@target(erlang)
type Queued {
  Queued(name: String, arguments: String, reply: process.Subject(jobs.Answer))
}

@target(erlang)
/// Start a runner. `wait` is how long, in milliseconds, a turn waits for one
/// call before it is detached.
///
/// The runner is linked to the caller, so it goes when the serving process
/// does. The work it starts is not: a job is unlinked, so a tool that crashes
/// becomes a failed result rather than a dead agent.
pub fn start(wait wait: Int) -> Runner {
  let ready = process.new_subject()
  process.spawn(fn() {
    let subject = process.new_subject()
    process.send(ready, subject)
    run_jobs(State(
      subject,
      jobs.new(),
      dict.new(),
      wait,
      dict.new(),
      dict.new(),
    ))
  })
  let assert Ok(subject) = process.receive(ready, 5000)
    as "the job runner did not start"
  Runner(subject, wait)
}

@target(javascript)
pub fn start(wait _wait: Int) -> Runner {
  Runner
}

@target(erlang)
/// Start a call the model asked for in `turn`. A call id that turn has already
/// started is not started again.
pub fn launch(
  runner: Runner,
  turn: Int,
  call: core.ToolCall,
  origin: Incoming,
  work: fn() -> jobs.Outcome,
) -> Nil {
  process.send(runner.subject, Launch(turn, call, origin, work))
}

@target(javascript)
pub fn launch(
  _runner: Runner,
  _turn: Int,
  _call: core.ToolCall,
  _origin: Incoming,
  _work: fn() -> jobs.Outcome,
) -> Nil {
  Nil
}

@target(erlang)
/// Wait for the result of a call `turn` launched. `show` is called for
/// every result that arrives in the meantime, this call's own included, in
/// the order they arrive, and never twice for one result.
pub fn claim(
  runner: Runner,
  turn: Int,
  name: String,
  arguments: String,
  show: fn(core.ToolCall, jobs.Outcome) -> Nil,
) -> Claimed {
  let reply = process.new_subject()
  process.send(runner.subject, Claim(turn, name, arguments, reply))
  await_claim(reply, runner.wait, show)
}

@target(javascript)
pub fn claim(
  _runner: Runner,
  _turn: Int,
  _name: String,
  _arguments: String,
  _show: fn(core.ToolCall, jobs.Outcome) -> Nil,
) -> Claimed {
  RunHere
}

@target(erlang)
fn await_claim(
  reply: process.Subject(jobs.Answer),
  wait: Int,
  show: fn(core.ToolCall, jobs.Outcome) -> Nil,
) -> Claimed {
  // The runner answers by the end of the wait. The margin is for a runner
  // that died, which would otherwise leave the turn waiting for ever.
  case process.receive(reply, wait + 5000) {
    Error(Nil) -> StillRunning
    Ok(jobs.Landed(call, outcome, yours)) -> {
      show(call, outcome)
      case yours {
        True -> Answered(outcome)
        False -> await_claim(reply, wait, show)
      }
    }
    Ok(jobs.Ready(outcome)) -> Answered(outcome)
    Ok(jobs.StillRunning) -> StillRunning
    Ok(jobs.NotLaunched) -> RunHere
  }
}

@target(erlang)
/// `turn` is over: what it did not collect will join later.
pub fn end_turn(runner: Runner, turn: Int) -> Nil {
  process.send(runner.subject, EndTurn(turn))
}

@target(javascript)
pub fn end_turn(_runner: Runner, _turn: Int) -> Nil {
  Nil
}

@target(erlang)
/// Every result that came back after its turn ended, oldest first, each
/// handed out once.
pub fn take_late(runner: Runner) -> List(jobs.Job(Incoming)) {
  let reply = process.new_subject()
  process.send(runner.subject, TakeLate(reply))
  process.receive(reply, 5000) |> result.unwrap([])
}

@target(javascript)
pub fn take_late(_runner: Runner) -> List(jobs.Job(Incoming)) {
  []
}

@target(erlang)
/// How many results have still to join, the running ones included.
pub fn outstanding(runner: Runner) -> Int {
  let reply = process.new_subject()
  process.send(runner.subject, Outstanding(reply))
  process.receive(reply, 5000) |> result.unwrap(0)
}

@target(javascript)
pub fn outstanding(_runner: Runner) -> Int {
  0
}

@target(erlang)
pub fn stop(runner: Runner) -> Nil {
  process.send(runner.subject, Stop)
}

@target(javascript)
pub fn stop(_runner: Runner) -> Nil {
  Nil
}

@target(erlang)
fn run_jobs(state: State) -> Nil {
  let selector =
    process.new_selector()
    |> process.select(state.subject)
    |> process.select_monitors(Down)
  case process.selector_receive_forever(selector) {
    Stop -> Nil
    Launch(turn, call, origin, work) -> {
      let #(registry, effects) = jobs.launch(state.registry, turn, call, origin)
      run_jobs(perform(State(..state, registry: registry), effects, work))
    }
    Claim(turn, name, arguments, reply) ->
      case dict.has_key(state.serving, turn) {
        True -> {
          let waiting = dict.get(state.queued, turn) |> result.unwrap([])
          let queued = list.append(waiting, [Queued(name, arguments, reply)])
          run_jobs(
            State(..state, queued: dict.insert(state.queued, turn, queued)),
          )
        }
        False ->
          run_jobs(serve_claim(state, turn, Queued(name, arguments, reply)))
      }
    Finished(key, outcome) -> {
      let #(registry, effects) = jobs.finished(state.registry, key, outcome)
      run_jobs(perform(State(..state, registry: registry), effects, idle))
    }
    Expired(key) -> {
      let #(registry, effects) = jobs.expired(state.registry, key)
      run_jobs(perform(State(..state, registry: registry), effects, idle))
    }
    Down(process.ProcessDown(monitor:, reason:, ..)) ->
      case dict.get(state.monitors, monitor) {
        Error(Nil) -> run_jobs(state)
        Ok(key) -> {
          let state =
            State(..state, monitors: dict.delete(state.monitors, monitor))
          run_jobs(job_exited(state, key, reason))
        }
      }
    Down(process.PortDown(..)) -> run_jobs(state)
    EndTurn(turn) ->
      run_jobs(
        State(
          ..state,
          registry: jobs.end_turn(state.registry, turn),
          serving: dict.delete(state.serving, turn),
          queued: dict.delete(state.queued, turn),
        ),
      )
    TakeLate(reply) -> {
      let #(registry, late) = jobs.take_late(state.registry)
      process.send(reply, late)
      run_jobs(State(..state, registry: registry))
    }
    Outstanding(reply) -> {
      process.send(reply, jobs.outstanding(state.registry))
      run_jobs(state)
    }
  }
}

@target(erlang)
fn job_exited(state: State, key: Int, reason: process.ExitReason) -> State {
  case reason {
    // The result was sent before the process ended, and messages
    // from one process arrive in order, so it is already counted.
    process.Normal -> state
    _ -> {
      let failure =
        Error(core.ToolFailed("tool crashed: " <> string.inspect(reason)))
      let #(registry, effects) = jobs.finished(state.registry, key, failure)
      perform(State(..state, registry: registry), effects, idle)
    }
  }
}

@target(erlang)
/// Hand one claim of `turn` to the registry. Until its wait is over, the
/// turn's other claims queue behind it.
fn serve_claim(state: State, turn: Int, claim: Queued) -> State {
  let state =
    State(..state, serving: dict.insert(state.serving, turn, claim.reply))
  let #(registry, effects) =
    jobs.claim(state.registry, turn, claim.name, claim.arguments, claim.reply)
  perform(State(..state, registry: registry), effects, idle)
}

@target(erlang)
/// A claim got the answer that ends its wait. Its turn is free to serve the
/// next claim that queued behind it.
fn served(state: State, waiter: process.Subject(jobs.Answer)) -> State {
  let turn =
    dict.to_list(state.serving)
    |> list.find(fn(entry) { entry.1 == waiter })
  case turn {
    Error(Nil) -> state
    Ok(#(turn, _)) -> {
      let state = State(..state, serving: dict.delete(state.serving, turn))
      case dict.get(state.queued, turn) {
        Ok([next, ..rest]) ->
          serve_claim(
            State(..state, queued: dict.insert(state.queued, turn, rest)),
            turn,
            next,
          )
        _ -> State(..state, queued: dict.delete(state.queued, turn))
      }
    }
  }
}

@target(erlang)
/// Whether this answer ends the wait of the claim it is sent to.
fn ends_wait(answer: jobs.Answer) -> Bool {
  case answer {
    jobs.Landed(yours:, ..) -> yours
    jobs.Ready(_) | jobs.StillRunning | jobs.NotLaunched -> True
  }
}

@target(erlang)
fn idle() -> jobs.Outcome {
  Error(core.ToolFailed("no work was given for this job"))
}

@target(erlang)
fn perform(
  state: State,
  effects: List(jobs.Effect(process.Subject(jobs.Answer))),
  work: fn() -> jobs.Outcome,
) -> State {
  list.fold(effects, state, fn(state, effect) {
    case effect {
      jobs.Spawn(key) -> {
        let subject = state.subject
        let pid =
          process.spawn_unlinked(fn() {
            process.send(subject, Finished(key, work()))
          })
        State(
          ..state,
          monitors: dict.insert(state.monitors, process.monitor(pid), key),
        )
      }
      jobs.Tell(waiter, answer) -> {
        process.send(waiter, answer)
        case ends_wait(answer) {
          True -> served(state, waiter)
          False -> state
        }
      }
      jobs.Expire(key) -> {
        process.send_after(state.subject, state.wait, Expired(key))
        state
      }
    }
  })
}

@target(erlang)
pub fn all(available: List(runtime.Tool)) -> List(runtime.Tool) {
  [start_tool(available), get_tool(), cancel_tool()]
}

@target(javascript)
pub fn all(_available: List(runtime.Tool)) -> List(runtime.Tool) {
  []
}

@target(erlang)
fn start_tool(available: List(runtime.Tool)) -> runtime.Tool {
  // The names come from the tools themselves, so the description cannot drift
  // from what the call accepts.
  let names =
    string.join(list.map(available, fn(tool) { tool.definition.name }), ", ")
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "start_background_task",
      description: "Start one of the tools listed here in the background. `tool` is that tool's name, not a language or a program, and `arguments` are its normal JSON arguments. Returns a job_id; use get_background_task to collect the result. Available tools: "
        <> names
        <> ".",
      parameters: "{\"type\":\"object\",\"properties\":{\"tool\":{\"type\":\"string\"},\"arguments\":{\"type\":\"object\"}},\"required\":[\"tool\",\"arguments\"]}",
    ),
    run: fn(raw) {
      use arguments <- result.try(parse(raw))
      use name <- result.try(string_field(arguments, "tool"))
      use nested <- result.try(field(arguments, "arguments"))
      use nested <- result.try(case nested {
        glanty_value.Object(_) -> Ok(nested)
        _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
      })
      use tool <- result.try(
        list.find(available, fn(tool) { tool.definition.name == name })
        |> result.replace_error(
          core.InvalidArguments(unknown_tool(name, names)),
        ),
      )
      let args = glanty_value.to_string(nested)
      start_job(fn() { render_result(tool.run(args)) })
      |> result.map(fn(id) { json_result("job_id", id) })
      |> result.map_error(core.ToolFailed)
    },
  )
}

@target(erlang)
fn unknown_tool(name: String, names: String) -> String {
  case name == late_tool {
    True -> late_tool_explained <> " Available tools: " <> names
    False -> "unknown tool: " <> name <> "; available tools: " <> names
  }
}

@target(erlang)
fn get_tool() -> runtime.Tool {
  job_tool(
    "get_background_task",
    "Check a background job. Returns running, or returns and removes its completed result. A result can be collected once.",
    get,
  )
}

@target(erlang)
fn cancel_tool() -> runtime.Tool {
  job_tool(
    "cancel_background_task",
    "Stop a background job. Use get_background_task afterwards to collect its cancelled status.",
    cancel,
  )
}

@target(erlang)
fn job_tool(
  name: String,
  description: String,
  action: fn(String) -> #(String, String),
) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name:,
      description:,
      parameters: "{\"type\":\"object\",\"properties\":{\"job_id\":{\"type\":\"string\"}},\"required\":[\"job_id\"]}",
    ),
    run: fn(raw) {
      use arguments <- result.try(parse(raw))
      use id <- result.try(string_field(arguments, "job_id"))
      // An id nobody holds is answered rather than refused: a refusal reads
      // as arguments to fix, and the model asks again with the same id.
      let #(status, output) = case action(id) {
        #("unknown", _) -> #("not_found", job_not_found)
        found -> found
      }
      Ok(
        json.to_string(
          json.object([
            #("job_id", json.string(id)),
            #("status", json.string(status)),
            #("output", json.string(output)),
          ]),
        ),
      )
    },
  )
}

@target(erlang)
fn render_result(
  outcome: Result(String, core.ToolFailure),
) -> #(String, String) {
  case outcome {
    Ok(output) -> #("completed", output)
    Error(core.InvalidArguments(reason)) -> #(
      "failed",
      "invalid arguments: " <> reason,
    )
    Error(core.ToolFailed(reason)) -> #("failed", "tool failed: " <> reason)
  }
}

@target(erlang)
fn json_result(name: String, value: String) -> String {
  json.to_string(json.object([#(name, json.string(value))]))
}

@target(erlang)
fn parse(raw: String) -> Result(glanty_value.Value, core.ToolFailure) {
  glanty_value.parse(raw) |> result.map_error(core.InvalidArguments)
}

@target(erlang)
fn field(
  arguments: glanty_value.Value,
  name: String,
) -> Result(glanty_value.Value, core.ToolFailure) {
  case arguments {
    glanty_value.Object(entries) ->
      list.key_find(entries, name)
      |> result.replace_error(core.InvalidArguments("missing field " <> name))
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}

@target(erlang)
fn string_field(
  arguments: glanty_value.Value,
  name: String,
) -> Result(String, core.ToolFailure) {
  use value <- result.try(field(arguments, name))
  case value {
    glanty_value.Text(text) -> Ok(text)
    _ -> Error(core.InvalidArguments(name <> " must be a string"))
  }
}

@target(erlang)
@external(erlang, "glanty_agent_ffi", "start_background")
fn start_job(work: fn() -> #(String, String)) -> Result(String, String)

@target(erlang)
@external(erlang, "glanty_agent_ffi", "get_background")
fn get(id: String) -> #(String, String)

@target(erlang)
@external(erlang, "glanty_agent_ffi", "cancel_background")
fn cancel(id: String) -> #(String, String)

@target(erlang)
@external(erlang, "glanty_agent_ffi", "clear_background")
pub fn clear() -> Nil

@target(javascript)
pub fn clear() -> Nil {
  Nil
}
