import glanty
import glanty/core
import glanty/runtime
import glanty/runtime/erlang
import glanty/runtime/javascript
import gleam/list
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

// --- Mock model / mock tools -------------------------------------------------

/// A mock model holding one response per turn. Which turn it is follows from
/// the number of AssistantMessages already in the history.
fn scripted(outputs: List(Result(core.ModelOutput, String))) -> runtime.Model {
  fn(history, _declared) {
    case list.drop(outputs, assistant_turns(history)) {
      [output, ..] -> output
      [] -> Error("script exhausted")
    }
  }
}

fn assistant_turns(history: List(core.Message)) -> Int {
  list.count(history, fn(message) {
    case message {
      core.AssistantMessage(..) -> True
      _ -> False
    }
  })
}

fn tool_use(calls: List(core.ToolCall)) -> Result(core.ModelOutput, String) {
  Ok(core.ModelOutput("", calls, core.ToolUse))
}

fn end_turn(content: String) -> Result(core.ModelOutput, String) {
  Ok(core.ModelOutput(content, [], core.EndTurn))
}

fn call(id: String, name: String, arguments: String) -> core.ToolCall {
  core.ToolCall(id:, name:, arguments:, complete: True)
}

fn echo_tool() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "echo",
      description: "Returns its arguments unchanged",
      parameters: "{\"type\":\"object\"}",
    ),
    run: fn(arguments) { Ok("EXECUTED " <> arguments) },
  )
}

fn failing_tool(failure: core.ToolFailure) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition("boom", "Always fails", "{}"),
    run: fn(_arguments) { Error(failure) },
  )
}

fn config(
  outputs: List(Result(core.ModelOutput, String)),
  tools: List(runtime.Tool),
  max_turns: Int,
) -> runtime.Config {
  runtime.solo(model: scripted(outputs), tools:, max_turns:)
}

fn ask(question: String) -> List(core.Message) {
  [core.UserMessage(question)]
}

fn tool_results(history: List(core.Message)) -> List(core.Message) {
  list.filter(history, fn(message) {
    case message {
      core.ToolResultMessage(..) -> True
      _ -> False
    }
  })
}

// --- The happy path ---------------------------------------------------------

pub fn declares_tools_to_the_model_test() {
  assert runtime.definitions([echo_tool()])
    == [
      core.ToolDefinition(
        "echo",
        "Returns its arguments unchanged",
        "{\"type\":\"object\"}",
      ),
    ]
}

// --- Tool side failures go back to the model --------------------------------

pub fn tool_failure_is_reported_to_the_model_test() {
  let run =
    runtime.run(
      config(
        [tool_use([call("a1", "boom", "{}")]), end_turn("recovered")],
        [failing_tool(core.ToolFailed("network down"))],
        4,
      ),
      ask("run"),
    )

  assert run.stop == core.Completed("recovered")
  assert tool_results(run.history)
    == [core.ToolResultMessage("a1", "boom", "tool failed: network down", True)]
}

// --- What never gets executed ----------------------------------------------

pub fn incomplete_arguments_are_skipped_but_answered_test() {
  let partial = core.ToolCall("a2", "echo", "{\"n\":", False)
  let run =
    runtime.run(
      config(
        [
          tool_use([call("a1", "echo", "{}"), partial]),
          end_turn("done"),
        ],
        [echo_tool()],
        4,
      ),
      ask("run"),
    )

  assert run.stop == core.Completed("done")
  assert tool_results(run.history)
    == [
      core.ToolResultMessage("a1", "echo", "EXECUTED {}", False),
      core.ToolResultMessage(
        "a2",
        "echo",
        "arguments were truncated, tool was not executed",
        True,
      ),
    ]
}

// --- Stop conditions -------------------------------------------------------

// --- The example and the adapters ------------------------------------------

pub fn example_agent_recovers_from_invalid_arguments_test() {
  let run = runtime.run(glanty.example(), [core.UserMessage("shout gleam")])

  assert run.stop == core.Completed("GLEAM")
  assert run.turns == 3
  assert glanty.transcript(run)
    == [
      "user:      shout gleam",
      "assistant: calls upcase#call_1",
      "tool!      call_1 invalid arguments: expected a text field, got {\"txt\":\"gleam\"}",
      "assistant: calls upcase#call_2",
      "tool:      call_2 GLEAM",
      "assistant: GLEAM",
    ]
}

pub fn adapters_share_the_summary_format_test() {
  let run = core.Run([], core.TurnLimit(2), 2)

  assert erlang.summary_line(run, 7) == "turns=2 turn limit reached: 2 (7ms)"
  assert javascript.summary_line(run, 7) == erlang.summary_line(run, 7)
}

// --- The state machine on its own --------------------------------------------
//
// These drive the loop without any driver at all, which is the point of keeping
// it a pure state machine: what it wants next can be inspected, not just run.

fn declared() -> List(core.ToolDefinition) {
  runtime.definitions([echo_tool()])
}

pub fn an_undeclared_tool_never_reaches_the_driver_test() {
  let #(session, _want) = runtime.begin(declared(), 4, ask("hi"))
  let #(_session, want) =
    runtime.model_returned(session, tool_use([call("a1", "nope", "{}")]))

  // straight on to the next model call, with the failure already recorded
  let assert runtime.WantModel(history:, tools: _) = want
  assert list.last(history)
    == Ok(core.ToolResultMessage("a1", "nope", "unknown tool: nope", True))
}

// --- Delegation -------------------------------------------------------------
//
// A parent with one child, both driven by scripted models. No process, no
// transport: delegation is part of the state machine, so it is testable the
// same way everything else here is.

fn researcher_declaration() -> core.AgentDefinition {
  core.AgentDefinition(
    name: "researcher",
    description: "Delegate research",
    parameters: "{\"type\":\"object\",\"properties\":{\"task\":{\"type\":\"string\"}}}",
  )
}

/// A parent that delegates once and then answers with whatever came back.
fn delegating_parent(
  child: runtime.Config,
  then reply: String,
) -> runtime.Config {
  runtime.Config(
    model: scripted([
      tool_use([call("d1", "researcher", "{\"task\":\"why gleam?\"}")]),
      end_turn(reply),
    ]),
    tools: [echo_tool()],
    agents: [runtime.Agent(researcher_declaration(), child)],
    max_turns: 4,
  )
}

pub fn a_childs_answer_comes_back_as_a_tool_result_test() {
  let child = config([end_turn("because types")], [], 2)
  let run =
    runtime.run(delegating_parent(child, then: "it says: types"), ask("hi"))

  assert run.stop == core.Completed("it says: types")
  // The parent's history holds one message for the whole delegated run, under
  // the id of the call that asked for it.
  assert tool_results(run.history)
    == [core.ToolResultMessage("d1", "researcher", "because types", False)]
}

pub fn a_childs_turn_limit_is_a_tool_failure_for_the_parent_test() {
  // the child never gets to answer, so it stops on its own turn limit
  let child = config([tool_use([call("c1", "echo", "{}")])], [echo_tool()], 1)
  let run = runtime.run(delegating_parent(child, then: "gave up"), ask("hi"))

  // The parent is not taken down by it: the failure goes back to its model,
  // which is free to answer anyway.
  assert run.stop == core.Completed("gave up")
  assert tool_results(run.history)
    == [
      core.ToolResultMessage(
        "d1",
        "researcher",
        "tool failed: the agent reached its turn limit of 1",
        True,
      ),
    ]
}

pub fn a_childs_empty_answer_is_a_failure_test() {
  assert runtime.collapse(core.Run([], core.Completed(""), 1))
    == Error(core.ToolFailed("the agent answered nothing"))
}

pub fn a_childs_model_failure_reaches_the_parent_test() {
  let child = config([Error("no api key")], [], 2)
  let run = runtime.run(delegating_parent(child, then: "gave up"), ask("hi"))

  assert tool_results(run.history)
    == [
      core.ToolResultMessage(
        "d1",
        "researcher",
        "tool failed: the agent's model failed: no api key",
        True,
      ),
    ]
}

pub fn an_undeclared_agent_is_still_an_unknown_tool_test() {
  let run =
    runtime.run(
      config([tool_use([call("d1", "nobody", "{}")]), end_turn("fine")], [], 4),
      ask("hi"),
    )

  assert tool_results(run.history)
    == [
      core.ToolResultMessage("d1", "nobody", "unknown tool: nobody", True),
    ]
}

// --- One turn's calls are handed out together ------------------------------

pub fn a_turns_calls_are_handed_out_together_test() {
  let #(session, _want) = runtime.begin(declared(), 4, ask("hi"))
  let #(_session, want) =
    runtime.model_returned(
      session,
      tool_use([call("a1", "echo", "1"), call("a2", "echo", "2")]),
    )

  assert want
    == runtime.WantCalls([
      runtime.CallTool(call("a1", "echo", "1")),
      runtime.CallTool(call("a2", "echo", "2")),
    ])
}

pub fn results_are_recorded_in_the_models_order_test() {
  let #(session, _want) = runtime.begin(declared(), 4, ask("hi"))
  let #(session, _want) =
    runtime.model_returned(
      session,
      tool_use([
        call("a1", "echo", "1"),
        call("a2", "nope", "{}"),
        call("a3", "echo", "3"),
      ]),
    )
  // a3 finished first; the unknown tool between them is the loop's own answer
  let #(_session, want) =
    runtime.calls_returned(session, [#("a3", Ok("three")), #("a1", Ok("one"))])

  let assert runtime.WantModel(history:, tools: _) = want
  assert tool_results(history)
    == [
      core.ToolResultMessage("a1", "echo", "one", False),
      core.ToolResultMessage("a2", "nope", "unknown tool: nope", True),
      core.ToolResultMessage("a3", "echo", "three", False),
    ]
}

pub fn a_call_the_driver_left_unanswered_is_still_answered_test() {
  let #(session, _want) = runtime.begin(declared(), 4, ask("hi"))
  let #(session, _want) =
    runtime.model_returned(
      session,
      tool_use([call("a1", "echo", "1"), call("a2", "echo", "2")]),
    )
  let #(_session, want) =
    runtime.calls_returned(session, [
      #("a2", Error(core.ToolFailed("down"))),
      #("zz", Ok("stray")),
    ])

  let assert runtime.WantModel(history:, tools: _) = want
  assert tool_results(history)
    == [
      core.ToolResultMessage(
        "a1",
        "echo",
        "the driver returned no result",
        True,
      ),
      core.ToolResultMessage("a2", "echo", "tool failed: down", True),
    ]
}

pub fn a_tool_and_an_agent_go_out_in_the_same_turn_test() {
  let #(session, _want) =
    runtime.begin_with_agents(
      declared(),
      [researcher_declaration()],
      4,
      ask("hi"),
    )
  let #(_session, want) =
    runtime.model_returned(
      session,
      tool_use([call("d1", "researcher", "{}"), call("a1", "echo", "{}")]),
    )

  assert want
    == runtime.WantCalls([
      runtime.CallAgent(
        call("d1", "researcher", "{}"),
        researcher_declaration(),
      ),
      runtime.CallTool(call("a1", "echo", "{}")),
    ])
}

pub fn the_sync_driver_runs_every_call_of_a_turn_test() {
  let run =
    runtime.run(
      config(
        [
          tool_use([call("a1", "echo", "1"), call("a2", "echo", "2")]),
          end_turn("done"),
        ],
        [echo_tool()],
        4,
      ),
      ask("run"),
    )

  assert run.stop == core.Completed("done")
  assert run.turns == 2
  assert tool_results(run.history)
    == [
      core.ToolResultMessage("a1", "echo", "EXECUTED 1", False),
      core.ToolResultMessage("a2", "echo", "EXECUTED 2", False),
    ]
}
