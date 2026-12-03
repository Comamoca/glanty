//// What the process driver buys over the synchronous one: a deadline, crash
//// isolation, and cancellation. None of these tests touch the network.
////
//// The crashing cases print an Erlang crash report to stderr. That is the
//// runtime reporting a process that died, not a failing test.

import glanty/core
import glanty/runtime
import glanty_otp
import gleam/erlang/process
import gleam/list
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

// --- Fixtures ----------------------------------------------------------------

/// A model with one response per turn; which turn it is follows from the number
/// of assistant messages already in the history.
fn scripted(outputs: List(Result(core.ModelOutput, String))) -> runtime.Model {
  fn(history, _declared) {
    let turn =
      list.count(history, fn(message) {
        case message {
          core.AssistantMessage(..) -> True
          _ -> False
        }
      })
    case list.drop(outputs, turn) {
      [output, ..] -> output
      [] -> Error("script exhausted")
    }
  }
}

fn tool(name: String, run: runtime.ToolImpl) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(name, "for tests", "{}"),
    run: run,
  )
}

fn calls(name: String) -> Result(core.ModelOutput, String) {
  Ok(core.ModelOutput(
    "",
    [core.ToolCall("call_1", name, "{}", True)],
    core.ToolUse,
  ))
}

fn says(content: String) -> Result(core.ModelOutput, String) {
  Ok(core.ModelOutput(content, [], core.EndTurn))
}

fn ask() -> List(core.Message) {
  [core.UserMessage("go")]
}

fn config(
  outputs: List(Result(core.ModelOutput, String)),
  tools: List(runtime.Tool),
  deadline: Int,
) -> glanty_otp.Config {
  glanty_otp.solo(
    model: scripted(outputs),
    tools: tools,
    max_turns: 4,
    deadline: deadline,
  )
}

fn results(run: core.Run) -> List(String) {
  list.filter_map(run.history, fn(message) {
    case message {
      core.ToolResultMessage(content:, ..) -> Ok(content)
      _ -> Error(Nil)
    }
  })
}

// --- The same loop as the synchronous driver ---------------------------------

// --- Crash isolation ---------------------------------------------------------

pub fn a_crashing_tool_becomes_a_failed_result_test() {
  let tools = [tool("boom", fn(_arguments) { panic as "tool exploded" })]

  let assert Ok(run) =
    glanty_otp.run(
      config([calls("boom"), says("recovered")], tools, 1000),
      ask(),
      timeout: 5000,
    )

  // the run carried on and the model got to see what happened
  assert run.stop == core.Completed("recovered")
  let assert [result] = results(run)
  assert string.contains(result, "tool failed: tool boom crashed")
  assert string.contains(result, "tool exploded")
}

pub fn a_crashing_model_ends_the_run_test() {
  let assert Ok(run) =
    glanty_otp.run(
      glanty_otp.solo(
        model: fn(_history, _declared) { panic as "model exploded" },
        tools: [],
        max_turns: 4,
        deadline: 1000,
      ),
      ask(),
      timeout: 5000,
    )

  let assert core.ModelFailed(reason) = run.stop
  assert string.contains(reason, "the model crashed")
  assert string.contains(reason, "model exploded")
  // the failed turn left nothing in the history
  assert run.history == ask()
}

// --- Deadlines ---------------------------------------------------------------

pub fn a_hanging_tool_hits_the_deadline_test() {
  let tools = [
    tool("slow", fn(_arguments) {
      process.sleep(5000)
      Ok("too late")
    }),
  ]

  let assert Ok(run) =
    glanty_otp.run(
      config([calls("slow"), says("gave up on it")], tools, 100),
      ask(),
      timeout: 5000,
    )

  assert run.stop == core.Completed("gave up on it")
  assert results(run) == ["tool failed: tool slow did not answer within 100ms"]
}

pub fn a_hanging_model_hits_the_deadline_test() {
  let assert Ok(run) =
    glanty_otp.run(
      glanty_otp.solo(
        model: fn(_history, _declared) {
          process.sleep(5000)
          says("too late")
        },
        tools: [],
        max_turns: 4,
        deadline: 100,
      ),
      ask(),
      timeout: 5000,
    )

  assert run.stop == core.ModelFailed("the model did not answer within 100ms")
}

// --- Cancellation and the run's own timeout ---------------------------------

pub fn a_run_can_be_cancelled_test() {
  let handle =
    glanty_otp.start(
      glanty_otp.solo(
        model: fn(_history, _declared) {
          process.sleep(5000)
          says("never")
        },
        tools: [],
        max_turns: 4,
        deadline: 10_000,
      ),
      ask(),
    )

  glanty_otp.cancel(handle)

  let assert Error(reason) = glanty_otp.await(handle, timeout: 5000)
  assert string.contains(reason, "the run crashed")
}

pub fn awaiting_too_briefly_reports_the_timeout_test() {
  let handle =
    glanty_otp.start(
      glanty_otp.solo(
        model: fn(_history, _declared) {
          process.sleep(5000)
          says("never")
        },
        tools: [],
        max_turns: 4,
        deadline: 10_000,
      ),
      ask(),
    )

  assert glanty_otp.await(handle, timeout: 100)
    == Error("the run did not finish within 100ms")
}

// --- Delegation, with a process per agent ------------------------------------
//
// What the processes buy here is the same three things, now applying at every
// level of the tree: a deadline, crash isolation, and cancellation.

fn researcher() -> core.AgentDefinition {
  core.AgentDefinition("researcher", "Delegate research", "{}")
}

fn delegates_to(child: glanty_otp.Config) -> glanty_otp.Config {
  glanty_otp.Config(
    model: scripted([calls("researcher"), says("done")]),
    tools: [],
    agents: [
      runtime.Agent(
        researcher(),
        runtime.Config(
          model: child.model,
          tools: child.tools,
          agents: child.agents,
          max_turns: child.max_turns,
        ),
      ),
    ],
    max_turns: 4,
    deadline: 1000,
  )
}

pub fn a_crashing_child_is_a_tool_failure_not_a_dead_run_test() {
  let parent =
    delegates_to(
      config([Error("unused")], [], 1000)
      |> with_model(fn(_history, _declared) { panic as "child exploded" }),
    )

  let assert Ok(run) = glanty_otp.run(parent, ask(), timeout: 5000)

  // The parent survives and answers; the crash came back as a failure.
  assert run.stop == core.Completed("done")
  let assert [reason] = results(run)
  assert string.contains(reason, "child exploded")
}

pub fn a_child_that_hangs_hits_the_deadline_test() {
  let parent =
    delegates_to(
      config([Error("unused")], [], 1000)
      |> with_model(fn(_history, _declared) {
        process.sleep(5000)
        says("too late")
      }),
    )

  let assert Ok(run) = glanty_otp.run(parent, ask(), timeout: 5000)

  assert run.stop == core.Completed("done")
  let assert [reason] = results(run)
  assert string.contains(reason, "did not answer within")
}

/// Replace a config's model, keeping everything else.
fn with_model(
  config: glanty_otp.Config,
  model: runtime.Model,
) -> glanty_otp.Config {
  glanty_otp.Config(..config, model: model)
}

// --- The root process starting several agents at once ------------------------
//
// This is fan-out, not delegation: the caller names the agents, so no model
// decided it. What these assert is that the agents are independent of each
// other and of the root.

pub fn one_agent_crashing_leaves_the_others_alone_test() {
  let outcomes =
    glanty_otp.run_all(
      [
        #(config([says("fine")], [], 1000), ask()),
        #(
          glanty_otp.solo(
            model: fn(_history, _declared) { panic as "agent exploded" },
            tools: [],
            max_turns: 2,
            deadline: 1000,
          ),
          ask(),
        ),
        #(config([says("also fine")], [], 1000), ask()),
      ],
      timeout: 5000,
    )

  // The crash is one entry's failure, in its own position; the root survives
  // it, because a started run is unlinked from the process that started it.
  let assert [Ok(first), Ok(crashed), Ok(third)] = outcomes
  assert first.stop == core.Completed("fine")
  assert third.stop == core.Completed("also fine")
  // The model crashed inside its own worker, so the loop lived to report it.
  let assert core.ModelFailed(reason) = crashed.stop
  assert string.contains(reason, "agent exploded")
}

pub fn a_run_that_misses_the_wait_is_reported_in_its_own_place_test() {
  let outcomes =
    glanty_otp.run_all(
      [
        #(config([says("quick")], [], 1000), ask()),
        #(
          glanty_otp.solo(
            model: fn(_history, _declared) {
              process.sleep(5000)
              says("never")
            },
            tools: [],
            max_turns: 2,
            deadline: 10_000,
          ),
          ask(),
        ),
      ],
      timeout: 300,
    )

  let assert [Ok(quick), Error(reason)] = outcomes
  assert quick.stop == core.Completed("quick")
  assert reason == "the run did not finish within 300ms"
}

pub fn each_agent_of_the_fleet_starts_its_own_children_test() {
  // root -> two agents -> one child each. The children report the process they
  // ran in, and no two of them share it.
  let fleet =
    ["one", "two"]
    |> list.map(fn(name) {
      #(
        delegates_to(
          config([Error("unused")], [], 1000)
          |> with_model(fn(_history, _declared) {
            says(name <> " " <> string.inspect(process.self()))
          }),
        ),
        ask(),
      )
    })

  let assert [Ok(first), Ok(second)] = glanty_otp.run_all(fleet, timeout: 5000)

  let assert [one] = results(first)
  let assert [two] = results(second)
  assert string.starts_with(one, "one ")
  assert string.starts_with(two, "two ")
  // Four processes in all: two loops, each with a child of its own.
  assert one != two
  assert first.stop == core.Completed("done")
  assert second.stop == core.Completed("done")
}

// --- The calls of one turn run at once ---------------------------------------

fn calls_all(names: List(String)) -> Result(core.ModelOutput, String) {
  Ok(core.ModelOutput(
    "",
    list.index_map(names, fn(name, index) {
      core.ToolCall("call_" <> string.inspect(index), name, "{}", True)
    }),
    core.ToolUse,
  ))
}

fn sleeper(name: String, milliseconds: Int) -> runtime.Tool {
  tool(name, fn(_arguments) {
    process.sleep(milliseconds)
    Ok(name <> " done")
  })
}

@external(erlang, "erlang", "monotonic_time")
fn monotonic_time(unit: TimeUnit) -> Int

type TimeUnit {
  Millisecond
}

pub fn a_turns_tools_run_at_the_same_time_test() {
  let tools = [sleeper("a", 300), sleeper("b", 300), sleeper("c", 300)]
  let started = monotonic_time(Millisecond)

  let assert Ok(run) =
    glanty_otp.run(
      config([calls_all(["a", "b", "c"]), says("all back")], tools, 1000),
      ask(),
      timeout: 5000,
    )

  // one after another this would take 900ms
  assert monotonic_time(Millisecond) - started < 700
  assert run.stop == core.Completed("all back")
  // recorded in the order the model listed them
  assert results(run) == ["a done", "b done", "c done"]
}

pub fn the_results_keep_the_models_order_whatever_finishes_first_test() {
  let tools = [sleeper("slow", 200), sleeper("fast", 0)]

  let assert Ok(run) =
    glanty_otp.run(
      config([calls_all(["slow", "fast"]), says("ok")], tools, 1000),
      ask(),
      timeout: 5000,
    )

  assert results(run) == ["slow done", "fast done"]
}

pub fn the_calls_of_a_turn_share_one_deadline_test() {
  let tools = [sleeper("stuck", 5000), sleeper("also_stuck", 5000)]
  let started = monotonic_time(Millisecond)

  let assert Ok(run) =
    glanty_otp.run(
      config([calls_all(["stuck", "also_stuck"]), says("moved on")], tools, 200),
      ask(),
      timeout: 5000,
    )

  // each waiting a deadline of its own would take 400ms
  assert monotonic_time(Millisecond) - started < 350
  assert run.stop == core.Completed("moved on")
  assert results(run)
    == [
      "tool failed: tool stuck did not answer within 200ms",
      "tool failed: tool also_stuck did not answer within 200ms",
    ]
}

pub fn a_crash_among_parallel_calls_leaves_the_others_alone_test() {
  let tools = [
    sleeper("fine", 100),
    tool("boom", fn(_arguments) { panic as "tool exploded" }),
  ]

  let assert Ok(run) =
    glanty_otp.run(
      config([calls_all(["fine", "boom"]), says("ok")], tools, 1000),
      ask(),
      timeout: 5000,
    )

  let assert ["fine done", crashed] = results(run)
  assert string.contains(crashed, "tool boom crashed")
}

pub fn delegated_agents_run_at_the_same_time_test() {
  let child = fn(name) {
    runtime.Agent(
      core.AgentDefinition(name, "for tests", "{}"),
      runtime.solo(
        model: fn(_history, _declared) {
          process.sleep(300)
          says(name <> " answered")
        },
        tools: [],
        max_turns: 2,
      ),
    )
  }
  let parent =
    glanty_otp.Config(
      model: scripted([calls_all(["left", "right"]), says("both back")]),
      tools: [],
      agents: [child("left"), child("right")],
      max_turns: 4,
      deadline: 1000,
    )
  let started = monotonic_time(Millisecond)

  let assert Ok(run) = glanty_otp.run(parent, ask(), timeout: 5000)

  assert monotonic_time(Millisecond) - started < 550
  assert results(run) == ["left answered", "right answered"]
}
