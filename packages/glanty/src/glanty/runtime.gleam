//// The agent loop, as a pure state machine with a synchronous driver on top.
////
//// The loop never calls a model or a tool itself. It answers one question —
//// "what has to happen next?" — as data (`Want`), and a driver performs it and
//// hands the outcome back. That is what lets one loop serve a synchronous
//// caller on Erlang and a `Promise` based caller on JavaScript: only the driver
//// differs, while history updates, the failure taxonomy and every termination
//// rule live here once.
////
//// Model invocation, tool execution, history updates and the termination
//// decision are all runtime concerns, which is why they are in this module and
//// not in `glanty/core`. Nothing here performs IO.
////
//// Scope of v1: complete model turns only. A transport may display text while
//// receiving it, then hand the assembled turn to this state machine.
////
//// The tool calls of one turn are handed out together, so a driver may run
//// them at once. Their results are recorded in the order the model listed the
//// calls, whatever order they finish in.
////
//// The synchronous driver is `run`. For an asynchronous one, drive the machine
//// yourself:
////
//// ```gleam
//// let #(session, want) = runtime.begin(declared, max_turns, history)
//// // then, until `want` is `Finished`:
//// //   WantModel(history, tools) -> runtime.model_returned(session, reply)
//// //   WantCalls(calls)          -> runtime.calls_returned(session, results)
//// ```

import glanty/core.{
  type AgentDefinition, type Message, type ModelOutput, type Run, type Stop,
  type ToolCall, type ToolDefinition, type ToolFailure,
}
import gleam/bool
import gleam/int
import gleam/list

/// A model invocation: takes the history and the declared tools, returns one
/// response. Used by the synchronous driver.
///
/// An asynchronous driver declares its own seam — for instance one returning a
/// `Promise` — and drives the state machine with it. That is why the machine
/// itself holds no function values.
pub type Model =
  fn(List(Message), List(ToolDefinition)) -> Result(ModelOutput, String)

/// A tool implementation: takes the raw argument string, returns the text to
/// hand back to the model.
pub type ToolImpl =
  fn(String) -> Result(String, ToolFailure)

/// Pairs what is declared to the model (`core.ToolDefinition`) with the
/// implementation (`ToolImpl`).
///
/// Only the declaration is a core type; the implementation appears nowhere
/// outside the runtime.
pub type Tool {
  Tool(definition: ToolDefinition, run: ToolImpl)
}

/// Pairs what is declared to the model (`core.AgentDefinition`) with the
/// configuration the delegated run is performed with.
///
/// `Config` holds `List(Agent)` and `Agent` holds a `Config`, so an agent tree
/// is one recursive value. Gleam cannot build a cycle out of immutable values,
/// which is what makes the tree finite by construction — no depth limit is
/// needed at run time. Looking children up by name in a registry would allow
/// a cycle, which is why there is none.
///
/// Each child carries its own model, its own subset of tools and its own turn
/// limit. That is the point of delegation: a researcher gets the read-only
/// tools, a writer gets the ones that write.
pub type Agent {
  Agent(definition: AgentDefinition, config: Config)
}

/// Settings for one run of the synchronous driver.
///
/// `max_turns` caps the number of model invocations. At `0` or below, no model
/// call is made at all.
///
/// `tools` is a List rather than a Dict, so that the traversal order is the
/// same on both targets. When two tools share a name, the first one wins.
///
/// `agents` are the agents this one may delegate to. The model sees them in the
/// same flat list as the tools, so nothing new has to be explained to it. When
/// an agent and a tool share a name, the agent wins.
pub type Config {
  Config(model: Model, tools: List(Tool), agents: List(Agent), max_turns: Int)
}

/// A `Config` with no agents: the shape every caller used before delegation
/// existed.
pub fn solo(
  model model: Model,
  tools tools: List(Tool),
  max_turns max_turns: Int,
) -> Config {
  Config(model: model, tools: tools, agents: [], max_turns: max_turns)
}

/// The state of a loop that has been started but has not finished.
///
/// It holds data only: the history so far, the turn count, the tools that were
/// declared, and the tool calls of the current turn whose results are still to
/// be recorded.
pub opaque type Session {
  Session(
    declared: List(ToolDefinition),
    delegates: List(AgentDefinition),
    max_turns: Int,
    turns: Int,
    reversed: List(Message),
    pending: List(Slot),
  )
}

/// One tool call of the current turn, in the position the model listed it.
///
/// A call the loop answers itself is answered as soon as the turn is read, but
/// it is recorded only together with the others, so that the history keeps the
/// model's order.
type Slot {
  Answered(message: Message)
  Awaiting(call: ToolCall)
}

/// One call the driver has to perform.
pub type Dispatch {
  /// A declared tool whose arguments arrived whole.
  CallTool(call: ToolCall)
  /// A delegated run. `call.arguments` is the raw JSON the model produced, and
  /// `agent` is the declaration it matched, so the driver can find the
  /// configuration to run it with.
  ///
  /// The outcome goes back through `calls_returned`, like any tool's:
  /// delegation is a tool call as far as the protocol and the history are
  /// concerned. Use `collapse` to turn the child's `Run` into the result that
  /// expects.
  CallAgent(call: ToolCall, agent: AgentDefinition)
}

/// What the driver has to do next.
pub type Want {
  WantModel(history: List(Message), tools: List(ToolDefinition))
  /// Every call of the turn that the driver has to perform, in the order the
  /// model listed them. They do not depend on each other, so the driver may run
  /// them one after another or all at once.
  ///
  /// It is never empty. Only declared tools and agents whose arguments arrived
  /// whole are in it; everything else is answered by the loop itself.
  WantCalls(calls: List(Dispatch))
  Finished(run: Run)
}

/// Start a loop. The `tools` are the declarations to put in front of the model;
/// the implementations stay with the driver.
pub fn begin(
  tools: List(ToolDefinition),
  max_turns: Int,
  history: List(Message),
) -> #(Session, Want) {
  begin_with_agents(tools, [], max_turns, history)
}

/// Start a loop that may delegate. `agents` are the agent declarations; the
/// configurations they are run with stay with the driver, exactly as tool
/// implementations do.
///
/// Both lists are declared to the model together, so `WantModel` carries them
/// already merged.
pub fn begin_with_agents(
  tools: List(ToolDefinition),
  agents: List(AgentDefinition),
  max_turns: Int,
  history: List(Message),
) -> #(Session, Want) {
  next_turn(
    Session(
      declared: tools,
      delegates: agents,
      max_turns: max_turns,
      turns: 0,
      reversed: list.reverse(history),
      pending: [],
    ),
  )
}

/// Feed back what the model answered.
///
/// - a completion ends the run (`core.Completed`)
/// - a cut off output ends the run (`core.Truncated`) and its tool calls are
///   neither executed nor kept in the history
/// - a failure ends the run (`core.ModelFailed`)
/// - requested tool calls are handed out together, as one `WantCalls`
pub fn model_returned(
  session: Session,
  reply: Result(ModelOutput, String),
) -> #(Session, Want) {
  case reply {
    Error(reason) -> halt(session, core.ModelFailed(reason))
    Ok(output) ->
      case output.stop_reason, output.tool_calls {
        // The output was cut off. The arguments of these calls cannot be
        // trusted, so they are neither executed nor kept in the history
        // (keeping them would leave tool calls without a result behind).
        core.OutputTruncated, dropped ->
          case output.content {
            "" -> halt(session, core.Truncated(dropped))
            content ->
              halt(
                record(session, core.AssistantMessage(content, [])),
                core.Truncated(dropped),
              )
          }

        // A completion. Even when tool calls come along with it, they were not
        // requested, so they are not executed.
        core.EndTurn, _ | core.ToolUse, [] ->
          halt(
            record(session, core.AssistantMessage(output.content, [])),
            core.Completed(output.content),
          )

        // Tool calls, in the order the model listed them.
        core.ToolUse, calls -> {
          let session =
            record(session, core.AssistantMessage(output.content, calls))
          dispatch(
            Session(
              ..session,
              pending: list.map(calls, fn(call) { slot(session, call) }),
            ),
          )
        }
      }
  }
}

/// Feed back what the calls of `WantCalls` returned, each paired with the id
/// of its call. The pairs may come in any order — the order the work finished
/// in, say — because every result is recorded under its call's id, and the
/// results are recorded in the order the model listed the calls. That is what
/// keeps the history invariant: every call gets exactly one result.
///
/// - a call with no result among the pairs is recorded as a failure, so that it
///   is still answered
/// - a pair whose id names no call in flight is dropped
/// - when the model gave two calls the same id, the first pair with that id
///   answers both; the id is all there is to tell them apart by
///
/// Calling this with no calls in flight means the driver did not follow the
/// `Want` it was given; there is nothing to record the results against, so
/// they are dropped and the next turn starts.
pub fn calls_returned(
  session: Session,
  results: List(#(String, Result(String, ToolFailure))),
) -> #(Session, Want) {
  let session =
    list.fold(session.pending, session, fn(session, slot) {
      record(session, case slot {
        Answered(message) -> message
        Awaiting(call) ->
          case list.key_find(results, call.id) {
            Ok(result) -> returned(call, result)
            Error(Nil) -> failed(call, "the driver returned no result")
          }
      })
    })
  next_turn(Session(..session, pending: []))
}

/// The tool call a dispatch performs.
pub fn dispatched(dispatch: Dispatch) -> ToolCall {
  dispatch.call
}

/// The tools as declared to the model.
pub fn definitions(tools: List(Tool)) -> List(ToolDefinition) {
  list.map(tools, fn(tool) { tool.definition })
}

/// The agents as declared to the model.
pub fn agent_definitions(agents: List(Agent)) -> List(AgentDefinition) {
  list.map(agents, fn(agent) { agent.definition })
}

/// An agent declaration seen as the tool the model is shown. Delegation is a
/// tool call on the wire, so the two carry the same fields.
fn as_tools(agents: List(AgentDefinition)) -> List(ToolDefinition) {
  list.map(agents, fn(agent) {
    core.ToolDefinition(
      name: agent.name,
      description: agent.description,
      parameters: agent.parameters,
    )
  })
}

/// Fold a delegated run into the single result the calling model receives.
///
/// Every way a child can fail becomes a tool failure, which does not stop the
/// parent: the failure goes back to its model, so it can delegate elsewhere or
/// answer by itself. An empty completion is a failure too — handing the parent
/// a silent result would leave it with nothing to work from.
pub fn collapse(run: Run) -> Result(String, ToolFailure) {
  case run.stop {
    core.Completed("") -> Error(core.ToolFailed("the agent answered nothing"))
    core.Completed(content) -> Ok(content)
    core.Truncated(_) ->
      Error(core.ToolFailed("the agent's output was cut off"))
    core.ModelFailed(reason) ->
      Error(core.ToolFailed("the agent's model failed: " <> reason))
    core.TurnLimit(turns) ->
      Error(core.ToolFailed(
        "the agent reached its turn limit of " <> int.to_string(turns),
      ))
  }
}

/// Run the loop to the end, synchronously. Works on both targets.
///
/// There are only four ways to stop, and all of them show up in `Run.stop`:
///
/// - the model returned a completion (`core.Completed`)
/// - the output was cut off (`core.Truncated`) — tool calls are not executed
/// - the model invocation failed (`core.ModelFailed`)
/// - the turn limit was reached (`core.TurnLimit`)
///
/// Tool-side failures (unregistered tool, invalid arguments, execution failure)
/// do not stop the loop: they go back to the model as a failed
/// `ToolResultMessage`.
pub fn run(config: Config, history: List(Message)) -> Run {
  let #(session, want) =
    begin_with_agents(
      definitions(config.tools),
      agent_definitions(config.agents),
      config.max_turns,
      history,
    )
  drive(config, session, want)
}

/// Returns a config whose model invocations and tool executions are traced.
///
/// `emit` holds the only side effect, so the loop itself stays pure. Each
/// target's execution adapter passes in the output function of its own target.
pub fn traced(config: Config, emit: fn(String) -> Nil) -> Config {
  Config(
    ..config,
    model: fn(history, declared) {
      emit(
        "model <- "
        <> int.to_string(list.length(history))
        <> " messages, "
        <> int.to_string(list.length(declared))
        <> " tools",
      )
      let result = config.model(history, declared)
      emit("model -> " <> describe_output(result))
      result
    },
    tools: list.map(config.tools, fn(tool) {
      Tool(..tool, run: fn(arguments) {
        emit("tool  <- " <> tool.definition.name <> " " <> arguments)
        let result = tool.run(arguments)
        emit("tool  -> " <> describe_tool_result(result))
        result
      })
    }),
    // A child's own model calls and tools are traced too, so one `emit` covers
    // the whole tree.
    agents: list.map(config.agents, fn(agent) {
      let name = agent.definition.name
      Agent(
        ..agent,
        config: traced(agent.config, fn(line) { emit(name <> " | " <> line) }),
      )
    }),
  )
}

/// A one line rendering of the outcome, for traces and logs.
pub fn summary(run: Run) -> String {
  let turns = "turns=" <> int.to_string(run.turns)
  case run.stop {
    core.Completed(content) -> turns <> " completed: " <> content
    core.Truncated(dropped) ->
      turns
      <> " truncated, dropped "
      <> int.to_string(list.length(dropped))
      <> " tool calls"
    core.ModelFailed(reason) -> turns <> " model failed: " <> reason
    core.TurnLimit(limit) ->
      turns <> " turn limit reached: " <> int.to_string(limit)
  }
}

// --- The state machine -------------------------------------------------------

fn next_turn(session: Session) -> #(Session, Want) {
  case session.turns >= session.max_turns {
    True -> halt(session, core.TurnLimit(session.turns))
    False -> {
      let session = Session(..session, turns: session.turns + 1)
      // The model is shown one flat list: a delegate is just another tool to
      // it, which is why nothing about delegation has to be explained.
      let declared = list.append(session.declared, as_tools(session.delegates))
      #(session, WantModel(history(session), declared))
    }
  }
}

/// Hand the driver every call of the turn it has to perform. When the loop
/// answered all of them itself, there is nothing to hand out, and the turn is
/// recorded at once.
fn dispatch(session: Session) -> #(Session, Want) {
  let calls =
    list.filter_map(session.pending, fn(slot) {
      case slot {
        Answered(_) -> Error(Nil)
        Awaiting(call) -> Ok(routed(session, call))
      }
    })
  case calls {
    [] -> calls_returned(session, [])
    _ -> #(session, WantCalls(calls))
  }
}

/// Decide what to do with this call: answer it with a failure, or leave it to
/// the driver. Only declared tools and agents get through, and only with whole
/// arguments. The loop's own answers still go under the call's own id.
fn slot(session: Session, call: ToolCall) -> Slot {
  use <- bool.guard(
    when: !call.complete,
    return: Answered(failed(
      call,
      "arguments were truncated, tool was not executed",
    )),
  )
  let known =
    list.any(session.delegates, fn(agent) { agent.name == call.name })
    || list.any(session.declared, fn(tool) { tool.name == call.name })
  case known {
    True -> Awaiting(call)
    False -> Answered(failed(call, "unknown tool: " <> call.name))
  }
}

/// How the driver performs a call that got through. An agent takes precedence
/// over a tool of the same name.
fn routed(session: Session, call: ToolCall) -> Dispatch {
  case list.find(session.delegates, fn(agent) { agent.name == call.name }) {
    Ok(definition) -> CallAgent(call, definition)
    Error(Nil) -> CallTool(call)
  }
}

fn history(session: Session) -> List(Message) {
  list.reverse(session.reversed)
}

fn record(session: Session, message: Message) -> Session {
  Session(..session, reversed: [message, ..session.reversed])
}

fn halt(session: Session, stop: Stop) -> #(Session, Want) {
  #(session, Finished(core.Run(history(session), stop, session.turns)))
}

fn failed(call: ToolCall, reason: String) -> Message {
  core.ToolResultMessage(call.id, call.name, reason, True)
}

fn returned(call: ToolCall, result: Result(String, ToolFailure)) -> Message {
  case result {
    Ok(content) -> core.ToolResultMessage(call.id, call.name, content, False)
    Error(core.InvalidArguments(reason)) ->
      failed(call, "invalid arguments: " <> reason)
    Error(core.ToolFailed(reason)) -> failed(call, "tool failed: " <> reason)
  }
}

// --- The synchronous driver --------------------------------------------------

fn drive(config: Config, session: Session, want: Want) -> Run {
  case want {
    Finished(run) -> run
    WantModel(history, declared) -> {
      let #(session, want) =
        model_returned(session, config.model(history, declared))
      drive(config, session, want)
    }
    // Nothing here can run at the same time as anything else, so the calls are
    // performed one after another, in the order the model listed them. A
    // delegated child runs to completion in this same process, and its outcome
    // is recorded like a tool's. A driver with processes or promises runs the
    // calls at once instead; the routing above does not change with it.
    WantCalls(calls) -> {
      let results =
        list.map(calls, fn(dispatch) {
          case dispatch {
            CallTool(call) -> #(call.id, invoke(config.tools, call))
            CallAgent(call, definition) -> #(
              call.id,
              run_child(config.agents, call, definition),
            )
          }
        })
      let #(session, want) = calls_returned(session, results)
      drive(config, session, want)
    }
  }
}

/// Run a delegated agent synchronously and fold its outcome.
fn run_child(
  agents: List(Agent),
  call: ToolCall,
  definition: AgentDefinition,
) -> Result(String, ToolFailure) {
  case
    list.find(agents, fn(agent) { agent.definition.name == definition.name })
  {
    // The child is given the call's arguments as its question. Core does not
    // interpret JSON, so what the model wrote is handed over as it stands.
    Ok(agent) -> collapse(run(agent.config, [core.UserMessage(call.arguments)]))
    // The machine only routes to declared agents, so this means the driver was
    // handed a declaration without a configuration.
    Error(Nil) ->
      Error(core.ToolFailed("no configuration for agent " <> definition.name))
  }
}

fn invoke(tools: List(Tool), call: ToolCall) -> Result(String, ToolFailure) {
  case list.find(tools, fn(tool) { tool.definition.name == call.name }) {
    Ok(tool) -> tool.run(call.arguments)
    // The machine only asks for declared tools, so this means the driver was
    // handed a declaration without an implementation.
    Error(Nil) ->
      Error(core.ToolFailed("no implementation for tool " <> call.name))
  }
}

fn describe_output(result: Result(ModelOutput, String)) -> String {
  case result {
    Error(reason) -> "error: " <> reason
    Ok(output) -> {
      let reason = case output.stop_reason {
        core.EndTurn -> "end_turn"
        core.ToolUse -> "tool_use"
        core.OutputTruncated -> "output_truncated"
      }
      reason
      <> ", "
      <> int.to_string(list.length(output.tool_calls))
      <> " calls"
    }
  }
}

fn describe_tool_result(result: Result(String, ToolFailure)) -> String {
  case result {
    Ok(content) -> "ok: " <> content
    Error(core.InvalidArguments(reason)) -> "invalid arguments: " <> reason
    Error(core.ToolFailed(reason)) -> "failed: " <> reason
  }
}
