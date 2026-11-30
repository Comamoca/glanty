//// A driver for glanty's loop where every request runs in its own process.
////
//// `glanty/runtime` is a pure state machine, so this is not a second loop: it
//// is a second way of performing what the machine asks for. What the processes
//// buy over the synchronous driver is threefold.
////
//// - **A deadline the driver owns.** A transport that hangs, or a tool that
////   loops forever, cannot hang the agent.
//// - **Crash isolation.** A tool that panics becomes a failed tool result the
////   model can read, instead of taking the run down with it.
//// - **Cancellation.** The run has a pid, so it can be stopped from outside.
////
//// The loop runs in its own process too, so `start` returns at once and the
//// caller waits on a `Subject` alongside its own messages.
////
//// Erlang only: this package declares `target = "erlang"`, which is why nothing
//// here needs a `@target` annotation.

import glanty/core
import glanty/runtime
import glanty_otp/task
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// A run in progress.
///
/// The monitor is set up by `start`, so `await` notices a loop that died before
/// it was asked for the outcome.
pub type Handle {
  Handle(
    loop: process.Pid,
    done: process.Subject(core.Run),
    monitor: process.Monitor,
  )
}

/// What to run, and how long any single request may take.
///
/// `deadline` is in milliseconds and applies to one model call or one tool call,
/// not to the run as a whole. Cap the run with `max_turns`, or with the timeout
/// given to `await`.
pub type Config {
  Config(
    model: runtime.Model,
    tools: List(runtime.Tool),
    agents: List(runtime.Agent),
    max_turns: Int,
    deadline: Int,
  )
}

/// A `Config` that delegates to nobody.
pub fn solo(
  model model: runtime.Model,
  tools tools: List(runtime.Tool),
  max_turns max_turns: Int,
  deadline deadline: Int,
) -> Config {
  Config(
    model: model,
    tools: tools,
    agents: [],
    max_turns: max_turns,
    deadline: deadline,
  )
}

/// The same tools, agents and model as the synchronous driver, with a deadline
/// added. The deadline applies at every level of the tree: a child is run with
/// the parent's, so a stuck grandchild cannot outlive it.
pub fn from_sync(config: runtime.Config, deadline deadline: Int) -> Config {
  Config(
    model: config.model,
    tools: config.tools,
    agents: config.agents,
    max_turns: config.max_turns,
    deadline: deadline,
  )
}

/// Start a run in its own process and return at once.
pub fn start(config: Config, history: List(core.Message)) -> Handle {
  let done = process.new_subject()
  // Unlinked, so that a crash inside the run cannot take the caller with it.
  // The monitor below is how the caller notices instead.
  let loop =
    process.spawn_unlinked(fn() {
      // Children are linked to this process, so `trap_exits` is what keeps a
      // child's crash from taking the run down: it arrives as a message that
      // `child` turns into a tool failure. The link is still what matters in
      // the other direction — killing this loop kills the subtree with it,
      // rather than leaving orphans behind.
      process.trap_exits(True)
      let #(session, want) =
        runtime.begin_with_agents(
          runtime.definitions(config.tools),
          runtime.agent_definitions(config.agents),
          config.max_turns,
          history,
        )
      process.send(done, drive(config, session, want))
    })
  Handle(loop: loop, done: done, monitor: process.monitor(loop))
}

/// Wait for a run to finish.
///
/// Selects on the outcome and on the loop's monitor at once, so a loop that
/// crashed is reported rather than waited for. `timeout` is in milliseconds and
/// caps the whole run; on expiry the run is killed.
pub fn await(handle: Handle, timeout timeout: Int) -> Result(core.Run, String) {
  let selector =
    process.new_selector()
    |> process.select_map(handle.done, Ok)
    |> process.select_specific_monitor(handle.monitor, fn(down) {
      Error(crashed("the run", down))
    })

  let outcome = case process.selector_receive(selector, timeout) {
    Ok(outcome) -> outcome
    Error(Nil) -> {
      cancel(handle)
      Error("the run did not finish within " <> milliseconds(timeout))
    }
  }
  process.demonitor_process(handle.monitor)
  outcome
}

/// Stop a run. Any request already in flight is abandoned; see the note in the
/// README about what that does and does not cancel on the transport side.
pub fn cancel(handle: Handle) -> Nil {
  process.kill(handle.loop)
}

/// Start several runs at once, each in a process of its own.
///
/// This is the fan-out a root process does, and it is not delegation: no model
/// decided it, the caller named the agents. Each one is independent — its own
/// loop, its own history, its own deadline — and `start` is already unlinked,
/// so one of them crashing leaves the others and the caller running.
///
/// Delegation nests underneath: each agent started here spawns its own
/// children as its model asks for them, so the process tree takes the shape of
/// root → agents → their children.
pub fn start_all(runs: List(#(Config, List(core.Message)))) -> List(Handle) {
  list.map(runs, fn(run) { start(run.0, run.1) })
}

/// Wait for several runs, in the order they were started.
///
/// The runs are gathered as they finish, not one after another: a single
/// selector covers every outcome and every monitor, so the wall clock is the
/// slowest run rather than the sum of them. `timeout` is how long to wait for
/// the next run to finish; a run that misses it is killed and reported, and the
/// others still get their answer.
pub fn await_all(
  handles: List(Handle),
  timeout timeout: Int,
) -> List(Result(core.Run, String)) {
  let selector =
    handles
    |> list.index_map(fn(handle, index) { #(index, handle) })
    |> list.fold(process.new_selector(), fn(selector, entry) {
      let #(index, handle) = entry
      selector
      |> process.select_map(handle.done, fn(run) { #(index, Ok(run)) })
      |> process.select_specific_monitor(handle.monitor, fn(down) {
        #(index, Error(crashed("the run", down)))
      })
    })

  let collected = gather(selector, list.length(handles), timeout, [])
  list.each(handles, fn(handle) { process.demonitor_process(handle.monitor) })

  list.index_map(handles, fn(handle, index) {
    case list.key_find(collected, index) {
      Ok(outcome) -> outcome
      Error(Nil) -> {
        cancel(handle)
        Error("the run did not finish within " <> milliseconds(timeout))
      }
    }
  })
}

/// Stop several runs. Each kill travels down that run's tree, because a
/// delegated child is linked to the loop that delegated to it.
pub fn cancel_all(handles: List(Handle)) -> Nil {
  list.each(handles, cancel)
}

/// Start several runs and wait for all of them.
pub fn run_all(
  runs: List(#(Config, List(core.Message))),
  timeout timeout: Int,
) -> List(Result(core.Run, String)) {
  await_all(start_all(runs), timeout: timeout)
}

/// Collect outcomes until every run has one, or until the wait runs dry.
fn gather(
  selector: process.Selector(#(Int, Result(core.Run, String))),
  remaining: Int,
  timeout: Int,
  collected: List(#(Int, Result(core.Run, String))),
) -> List(#(Int, Result(core.Run, String))) {
  use <- bool.guard(when: remaining <= 0, return: collected)
  case process.selector_receive(selector, timeout) {
    Error(Nil) -> collected
    Ok(#(index, outcome)) ->
      case list.key_find(collected, index) {
        // A loop exits as soon as it has sent its outcome, so its monitor
        // fires just after. That is this run answering twice, not another
        // run answering.
        Ok(_) -> gather(selector, remaining, timeout, collected)
        Error(Nil) ->
          gather(selector, remaining - 1, timeout, [
            #(index, outcome),
            ..collected
          ])
      }
  }
}

/// Start a run and wait for it: the convenience the synchronous driver offers,
/// with deadlines and crash isolation added.
pub fn run(
  config: Config,
  history: List(core.Message),
  timeout timeout: Int,
) -> Result(core.Run, String) {
  await(start(config, history), timeout: timeout)
}

fn drive(
  config: Config,
  session: runtime.Session,
  want: runtime.Want,
) -> core.Run {
  case want {
    runtime.Finished(run) -> run

    runtime.WantModel(history:, tools:) -> {
      // A crash or a timeout in the model is a model failure, which ends the
      // run — the loop cannot do better by asking again.
      let reply =
        worker(
          fn() { config.model(history, tools) },
          config.deadline,
          "the model",
        )
        |> result.flatten
      let #(session, want) = runtime.model_returned(session, reply)
      drive(config, session, want)
    }

    // Every call of the turn is started before any is awaited, so they run at
    // the same time, and all of them share one deadline counted from the
    // moment they were started. The results are then collected in the order
    // the calls were listed; that is not the order they finish in, but waiting
    // on a call that is already done costs nothing, so the turn takes as long
    // as its slowest call, not the sum of them.
    //
    // A crash or a timeout in a tool is a tool failure, which goes back to the
    // model like any other. A delegated run gets a process of its own, so the
    // process tree takes the shape of the agent tree and every level keeps its
    // deadline and its crash isolation; a child's failure goes back to the
    // model too. Either way the run carries on.
    runtime.WantCalls(calls) -> {
      let started = list.map(calls, start_call(config, _))
      let until = now() + config.deadline
      let results =
        list.map(started, fn(started) {
          #(started.call.id, finish_call(started, until, config.deadline))
        })
      let #(session, want) = runtime.calls_returned(session, results)
      drive(config, session, want)
    }
  }
}

/// One call of a turn, started and not yet collected.
type Started {
  /// A tool, running in a task of its own.
  StartedTool(
    call: core.ToolCall,
    task: task.Task(Result(String, core.ToolFailure)),
  )
  /// A delegated agent, running in a linked process of its own.
  StartedAgent(
    call: core.ToolCall,
    name: String,
    pid: process.Pid,
    done: process.Subject(core.Run),
    monitor: process.Monitor,
  )
  /// Nothing to run: the outcome was known when the call was started.
  Settled(call: core.ToolCall, result: Result(String, core.ToolFailure))
}

/// Start one call without waiting for it.
fn start_call(config: Config, dispatch: runtime.Dispatch) -> Started {
  case dispatch {
    runtime.CallTool(call) ->
      StartedTool(call, task.spawn(fn() { invoke(config.tools, call) }))
    runtime.CallAgent(call, definition) -> start_child(config, call, definition)
  }
}

/// Collect one started call, waiting no later than `until`. `deadline` is only
/// there to say how long the call was given.
fn finish_call(
  started: Started,
  until: Int,
  deadline: Int,
) -> Result(String, core.ToolFailure) {
  let remaining = int.max(until - now(), 0)
  case started {
    Settled(result:, ..) -> result
    StartedTool(call:, task:) ->
      settle(task, remaining, deadline, "tool " <> call.name)
      |> as_failure
    StartedAgent(name:, pid:, done:, monitor:, ..) ->
      await_child(name, pid, done, monitor, remaining, deadline)
  }
}

/// Start one delegated agent in a linked process.
///
/// The child is linked rather than monitored, so that killing this loop kills
/// the subtree too. The caller traps exits, which is what turns a crash into a
/// failure the model can read instead of a dead run.
fn start_child(
  config: Config,
  call: core.ToolCall,
  definition: core.AgentDefinition,
) -> Started {
  case
    list.find(config.agents, fn(agent) {
      agent.definition.name == definition.name
    })
  {
    // The machine only routes to declared agents, so this means the driver was
    // handed a declaration without a configuration.
    Error(Nil) ->
      Settled(
        call,
        Error(core.ToolFailed("no configuration for agent " <> definition.name)),
      )

    Ok(agent) -> {
      let nested = from_sync(agent.config, deadline: config.deadline)
      let done = process.new_subject()
      let pid =
        process.spawn(fn() {
          // Core does not interpret JSON, so what the model wrote is handed to
          // the child as its question, as it stands.
          let #(session, want) =
            runtime.begin_with_agents(
              runtime.definitions(nested.tools),
              runtime.agent_definitions(nested.agents),
              nested.max_turns,
              [core.UserMessage(call.arguments)],
            )
          process.send(done, drive(nested, session, want))
        })
      // The child's death is awaited through a monitor rather than through the
      // trapped exit. A monitor message carries its own reference, so it can
      // only be this child's — whereas the loop's mailbox still holds the
      // trapped `EXIT` of every child that came before, and selecting on those
      // would answer this call with another agent's exit.
      StartedAgent(call, definition.name, pid, done, process.monitor(pid))
    }
  }
}

/// Wait up to `remaining` milliseconds for a delegated agent and fold its
/// outcome.
fn await_child(
  name: String,
  pid: process.Pid,
  done: process.Subject(core.Run),
  monitor: process.Monitor,
  remaining: Int,
  deadline: Int,
) -> Result(String, core.ToolFailure) {
  let selector =
    process.new_selector()
    |> process.select_map(done, Ok)
    |> process.select_specific_monitor(monitor, fn(down) {
      Error(crashed("agent " <> name, down))
    })

  let outcome = case process.selector_receive(selector, remaining) {
    Ok(Ok(run)) -> runtime.collapse(run)
    Ok(Error(reason)) -> Error(core.ToolFailed(reason))
    Error(Nil) -> {
      // Unlink before killing, so this loop is not taken down by the exit of a
      // child it has already given up on.
      process.unlink(pid)
      process.kill(pid)
      Error(core.ToolFailed(
        "agent " <> name <> " did not answer within " <> milliseconds(deadline),
      ))
    }
  }
  process.demonitor_process(monitor)
  outcome
}

/// Run one piece of work in its own monitored process.
///
/// The outer `Error` is a failure of the process — a crash or the deadline —
/// rather than anything the work itself returned.
fn worker(work: fn() -> a, deadline: Int, what: String) -> Result(a, String) {
  settle(task.spawn(work), deadline, deadline, what)
}

/// Wait up to `remaining` milliseconds for a task. `deadline` is how long it
/// was given in all, which is what a timeout reports.
fn settle(
  task: task.Task(a),
  remaining: Int,
  deadline: Int,
  what: String,
) -> Result(a, String) {
  case task.await(task, timeout: remaining) {
    Ok(value) -> Ok(value)
    Error(task.TimedOut) ->
      Error(what <> " did not answer within " <> milliseconds(deadline))
    Error(task.Cancelled) -> Error(what <> " was cancelled")
    Error(task.Crashed(reason)) -> Error(what <> " crashed: " <> reason)
  }
}

fn invoke(
  tools: List(runtime.Tool),
  call: core.ToolCall,
) -> Result(String, core.ToolFailure) {
  case list.find(tools, fn(tool) { tool.definition.name == call.name }) {
    Ok(tool) -> tool.run(call.arguments)
    // The machine only asks for declared tools, so this means the driver was
    // handed a declaration without an implementation.
    Error(Nil) ->
      Error(core.ToolFailed("no implementation for tool " <> call.name))
  }
}

fn as_failure(
  outcome: Result(Result(String, core.ToolFailure), String),
) -> Result(String, core.ToolFailure) {
  case outcome {
    Ok(result) -> result
    Error(reason) -> Error(core.ToolFailed(reason))
  }
}

fn crashed(what: String, down: process.Down) -> String {
  case down {
    process.ProcessDown(reason:, ..) ->
      what <> " crashed: " <> string.inspect(reason)
    process.PortDown(..) -> what <> " crashed"
  }
}

type TimeUnit {
  Millisecond
}

@external(erlang, "erlang", "monotonic_time")
fn monotonic_time(unit: TimeUnit) -> Int

fn now() -> Int {
  monotonic_time(Millisecond)
}

fn milliseconds(amount: Int) -> String {
  int.to_string(amount) <> "ms"
}
