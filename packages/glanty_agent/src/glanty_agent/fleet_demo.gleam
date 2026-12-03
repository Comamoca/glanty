//// Three agents started by the root process, each managing a sub agent.
////
////     root process (main)
////     |
////     -- planner ----- researcher
////     -- reviewer ---- critic
////     -- archivist --- indexer
////
//// The root process is not an agent and runs no loop: it starts the three and
//// waits for them. They are independent — their own loop, their own history,
//// their own deadline — and they run at the same time, which the timings below
//// show: each sub agent sleeps `work`, so three agents in sequence would take
//// three times as long as one.
////
//// The sub agents are delegations, decided by their parent's model, so they are
//// started by the agent and not by the root.
////
//// No network: every model here is a function. The process driver is Erlang
//// only, which is why every definition below is too.
////
//// Run it with:
////   gleam run -m glanty_agent/fleet_demo

@target(erlang)
import glanty/core

@target(erlang)
import glanty/runtime

@target(erlang)
import glanty_otp

@target(erlang)
import gleam/erlang/process

@target(erlang)
import gleam/int

@target(erlang)
import gleam/io

@target(erlang)
import gleam/list

@target(erlang)
import gleam/string

@target(erlang)
/// How long each sub agent pretends to work.
const work = 300

@target(erlang)
pub fn main() -> Nil {
  io.println("root process: " <> string.inspect(process.self()))
  io.println(
    "starting " <> int.to_string(list.length(fleet())) <> " agents at once\n",
  )

  let started = now()
  let handles =
    glanty_otp.start_all(
      list.map(fleet(), fn(agent) {
        #(agent.1, [core.UserMessage("report in")])
      }),
    )
  // The root holds one handle per agent, so it can wait on them, cancel them,
  // or walk away from them individually.
  list.each(list.zip(fleet(), handles), fn(pair) {
    let #(#(name, _config), handle) = pair
    io.println(pad(name) <> "loop " <> string.inspect(handle.loop))
  })

  let outcomes = glanty_otp.await_all(handles, timeout: 5000)
  let elapsed = now() - started

  io.println("\n-- what each agent answered -----------------------------")
  list.each(list.zip(fleet(), outcomes), fn(pair) {
    let #(#(name, _config), outcome) = pair
    io.println(case outcome {
      Error(reason) -> pad(name) <> "failed: " <> reason
      Ok(run) -> pad(name) <> runtime.summary(run)
    })
  })

  io.println("\n-- the timing -------------------------------------------")
  io.println("each sub agent slept " <> millis(work))
  io.println("three agents in sequence would take " <> millis(3 * work))
  io.println("all three together took " <> millis(elapsed))
}

@target(erlang)
/// The agents the root starts. Each one manages a sub agent of its own.
fn fleet() -> List(#(String, glanty_otp.Config)) {
  [
    #("planner", manager("planner", "researcher")),
    #("reviewer", manager("reviewer", "critic")),
    #("archivist", manager("archivist", "indexer")),
  ]
}

@target(erlang)
/// An agent that delegates once, to the one sub agent it was given, and reports
/// what came back along with the process it ran in itself.
fn manager(name: String, child: String) -> glanty_otp.Config {
  glanty_otp.from_sync(
    runtime.Config(
      model: manager_model(name, child),
      tools: [],
      agents: [
        runtime.Agent(
          definition: core.AgentDefinition(
            name: child,
            description: "subcontractor",
            parameters: "{\"type\":\"object\"}",
          ),
          config: runtime.solo(model: worker_model, tools: [], max_turns: 2),
        ),
      ],
      max_turns: 4,
    ),
    deadline: 4000,
  )
}

@target(erlang)
fn manager_model(
  name: String,
  child: String,
) -> fn(List(core.Message), List(core.ToolDefinition)) ->
  Result(core.ModelOutput, String) {
  fn(history, _declared) {
    case list.last(history) {
      // First turn: hand the whole job to the sub agent.
      Ok(core.UserMessage(_)) ->
        Ok(core.ModelOutput(
          "",
          [core.ToolCall(name <> "_1", child, "{}", True)],
          core.ToolUse,
        ))
      // The sub agent answered; say where each model call ran. These are the
      // workers the driver gives a model call, one level below the loops: a
      // model that hangs is killed without touching the loop that asked it.
      Ok(core.ToolResultMessage(content:, ..)) ->
        Ok(core.ModelOutput(
          "my model ran in "
            <> string.inspect(process.self())
            <> ", "
            <> child
            <> "'s in "
            <> content,
          [],
          core.EndTurn,
        ))
      _ -> Error("unexpected history")
    }
  }
}

@target(erlang)
/// A sub agent: does its work, then reports the process it did it in.
fn worker_model(
  _history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  process.sleep(work)
  Ok(core.ModelOutput(string.inspect(process.self()), [], core.EndTurn))
}

@target(erlang)
fn pad(name: String) -> String {
  name <> ":" <> string.repeat(" ", 12 - string.length(name))
}

@target(erlang)
fn millis(amount: Int) -> String {
  int.to_string(amount) <> "ms"
}

@target(erlang)
/// Milliseconds since an arbitrary point, for the timings only.
///
/// A bare constructor is an atom on Erlang, which is how the unit reaches
/// `erlang:monotonic_time/1`.
type TimeUnit {
  Millisecond
}

@target(erlang)
@external(erlang, "erlang", "monotonic_time")
fn monotonic_time(unit: TimeUnit) -> Int

@target(erlang)
fn now() -> Int {
  monotonic_time(Millisecond)
}
