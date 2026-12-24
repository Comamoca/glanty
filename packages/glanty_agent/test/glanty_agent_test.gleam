import glanty/core
import glanty/runtime
import glanty_agent
import glanty_agent/agents
@target(erlang)
import glanty_agent/background
import glanty_agent/report
import glanty_agent/settings
import glanty_agent/tools
@target(erlang)
import glanty_agent/workspace
import glanty_llm
@target(erlang)
import glanty_value
import gleam/list
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

@target(erlang)
fn background_tool(name: String) -> runtime.Tool {
  let assert Ok(tool) =
    list.find(background.all(tools.base()), fn(tool) {
      tool.definition.name == name
    })
  tool
}

@target(erlang)
fn job_id(started: String) -> String {
  let assert Ok(glanty_value.Object(fields)) = glanty_value.parse(started)
  let assert Ok(glanty_value.Text(id)) = list.key_find(fields, "job_id")
  id
}

@target(erlang)
fn job_status(output: String) -> #(String, String) {
  let assert Ok(glanty_value.Object(fields)) = glanty_value.parse(output)
  let assert Ok(glanty_value.Text(status)) = list.key_find(fields, "status")
  let assert Ok(glanty_value.Text(contents)) = list.key_find(fields, "output")
  #(status, contents)
}

@target(erlang)
fn collect_job(id: String, remaining: Int) -> #(String, String) {
  let request = "{\"job_id\":\"" <> id <> "\"}"
  let assert Ok(response) = background_tool("get_background_task").run(request)
  let #(status, output) = job_status(response)
  case status, remaining {
    "running", 0 -> #(status, output)
    "running", _ -> {
      let _ = workspace.run_shell("sleep 0.02", 30_000)
      collect_job(id, remaining - 1)
    }
    _, _ -> #(status, output)
  }
}

@target(erlang)
pub fn an_agent_can_run_a_registered_tool_in_the_background_test() {
  let start = background_tool("start_background_task")
  let assert Ok(started) =
    start.run(
      "{\"tool\":\"run_shell\",\"arguments\":{\"command\":\"printf background\"}}",
    )
  let id = job_id(started)
  assert collect_job(id, 50) == #("completed", "background")
  background.clear()
}

@target(erlang)
pub fn a_background_job_can_be_cancelled_test() {
  let start = background_tool("start_background_task")
  let assert Ok(started) =
    start.run(
      "{\"tool\":\"run_shell\",\"arguments\":{\"command\":\"sleep 5\"}}",
    )
  let id = job_id(started)
  let request = "{\"job_id\":\"" <> id <> "\"}"
  let assert Ok(cancelled) =
    background_tool("cancel_background_task").run(request)
  assert job_status(cancelled) == #("cancelled", "job cancelled")
  assert collect_job(id, 1) == #("cancelled", "job cancelled")
  background.clear()
}

@target(erlang)
pub fn background_tool_rejects_unknown_tools_test() {
  let start = background_tool("start_background_task")
  assert start.run("{\"tool\":\"missing\",\"arguments\":{}}")
    == Error(core.InvalidArguments(
      "unknown tool: missing; available tools: "
      <> "sum, word_count, list_files, read_file, write_file, run_shell, "
      <> "knowledge_index, knowledge_find, knowledge_read",
    ))
}

// --- Settings ----------------------------------------------------------------
//
// `from_environment` needs a host; the parsing under it does not, so that is
// what the tests aim at.

// --- Tools -------------------------------------------------------------------

fn call(
  tool: runtime.Tool,
  arguments: String,
) -> Result(String, core.ToolFailure) {
  tool.run(arguments)
}

pub fn sum_adds_numbers_test() {
  assert call(tools.sum(), "{\"numbers\":[1,2,3,4]}") == Ok("10")
  assert call(tools.sum(), "{\"numbers\":[]}") == Ok("0")
  assert call(tools.sum(), "{\"numbers\":[1.5,2]}") == Ok("3.5")
}

pub fn sum_rejects_arguments_that_are_not_json_test() {
  let assert Error(core.InvalidArguments(_)) =
    call(tools.sum(), "{\"numbers\":[1,")
}

pub fn word_count_counts_words_and_characters_test() {
  assert call(tools.word_count(), "{\"text\":\"gleam runs on two targets\"}")
    == Ok("5 words, 25 characters")
  assert call(tools.word_count(), "{\"text\":\"\"}")
    == Ok("0 words, 0 characters")
  assert call(tools.word_count(), "{\"text\":42}")
    == Error(core.InvalidArguments("text must be a string"))
}

// --- The agent, with a stubbed model -----------------------------------------
//
// The real model needs a network; the loop and the tools do not. This is the
// whole agent except for the transport.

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

fn stubbed(outputs: List(Result(core.ModelOutput, String))) -> core.Run {
  runtime.run(
    runtime.solo(model: scripted(outputs), tools: tools.all(), max_turns: 4),
    glanty_agent.conversation("add one and two"),
  )
}

pub fn the_agent_answers_with_a_tool_test() {
  let run =
    stubbed([
      Ok(core.ModelOutput(
        "",
        [core.ToolCall("call_1", "sum", "{\"numbers\":[1,2]}", True)],
        core.ToolUse,
      )),
      Ok(core.ModelOutput("It is 3.", [], core.EndTurn)),
    ])

  assert run.stop == core.Completed("It is 3.")
  assert run.turns == 2
  assert report.lines(run)
    == [
      "system:    " <> settings.with_contract(glanty_agent.system_prompt),
      "user:      add one and two",
      "assistant: calls sum#call_1",
      "tool:      call_1 3",
      "assistant: It is 3.",
      "turns=2 completed: It is 3.",
    ]
}

pub fn a_tool_failure_goes_back_to_the_model_test() {
  let run =
    stubbed([
      Ok(core.ModelOutput(
        "",
        [core.ToolCall("call_1", "sum", "{\"numbers\":\"one\"}", True)],
        core.ToolUse,
      )),
      Ok(core.ModelOutput("Sorry.", [], core.EndTurn)),
    ])

  assert run.stop == core.Completed("Sorry.")
  assert list.contains(
    report.lines(run),
    "tool!      call_1 invalid arguments: numbers must be an array",
  )
}

pub fn a_turn_limit_can_resume_after_a_tool_result_test() {
  let first =
    runtime.run(
      runtime.solo(
        model: fn(_, _) {
          Ok(core.ModelOutput(
            "",
            [core.ToolCall("call_1", "sum", "{\"numbers\":[1,2]}", True)],
            core.ToolUse,
          ))
        },
        tools: tools.base(),
        max_turns: 1,
      ),
      glanty_agent.conversation("add one and two"),
    )
  assert first.stop == core.TurnLimit(1)
  assert glanty_agent.can_continue(core.Session(first.history, []))

  let resumed =
    runtime.run(
      runtime.solo(
        model: fn(_, _) { Ok(core.ModelOutput("It is 3.", [], core.EndTurn)) },
        tools: tools.base(),
        max_turns: 1,
      ),
      first.history,
    )
  assert resumed.stop == core.Completed("It is 3.")
  assert !glanty_agent.can_continue(core.Session(resumed.history, []))
}

// --- The agent tree ----------------------------------------------------------
//
// These assert the shape of the tree, not the model's behaviour: no endpoint is
// reached, because nothing here runs a loop.

fn test_settings() -> settings.Settings {
  settings.Settings(
    endpoint: glanty_llm.Endpoint(
      base_url: "http://nowhere.invalid",
      api_key: "none",
      model: "stub",
      max_tokens: 16,
      headers: [],
      steering: glanty_llm.no_steering,
    ),
    backups: [],
    max_turns: 4,
    sub_max_turns: 4,
    trace: False,
    compaction: core.CompactionConfig(
      context_window: 1000,
      reserve_tokens: 100,
      keep_recent_tokens: 100,
    ),
    memory_enabled: False,
  )
}

fn agent_named(name: String) -> runtime.Agent {
  let assert Ok(agent) =
    list.find(agents.all(test_settings()), fn(agent) {
      agent.definition.name == name
    })
  agent
}

fn tool_names(config: runtime.Config) -> List(String) {
  list.map(runtime.definitions(config.tools), fn(tool) { tool.name })
}

pub fn each_agent_gets_its_own_tools_test() {
  // The division of labour: the researcher reads, the scribe writes.
  assert tool_names(agent_named("researcher").config)
    == ["list_files", "read_file", "run_shell"]

  assert tool_names(agent_named("scribe").config)
    == ["read_file", "write_file", "sum", "word_count"]
}
