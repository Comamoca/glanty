//// Tests for `search_history`: looking up what compaction summarized away.

import glanty/core
import glanty/runtime
import glanty_agent/frontend
import glanty_agent/history
import glanty_agent/history_search
import glanty_agent/serve
import gleam/list
import gleam/string

fn past() -> List(core.Message) {
  [
    core.SystemMessage("ignore me: canary"),
    core.UserMessage("Deploy to staging with --Canary-7 please"),
    core.AssistantMessage("", [
      core.ToolCall("c1", "run_shell", "{\"command\":\"make deploy\"}", True),
    ]),
    core.ToolResultMessage("c1", "run_shell", "deployed build 4821", False),
    core.AssistantMessage("Done, staging is on build 4821.", []),
    core.UserMessage("thanks, and the canary flag is --canary-7 again"),
  ]
}

fn run(
  tool: runtime.Tool,
  arguments: String,
) -> Result(String, core.ToolFailure) {
  tool.run(arguments)
}

pub fn finds_a_message_ignoring_case_test() {
  let assert Ok(found) =
    run(history_search.tool(past()), "{\"query\":\"CANARY-7\"}")
  assert string.contains(found, "2 matches, showing 2 (newest first)")
  assert string.contains(found, "#1 user: Deploy to staging with --Canary-7")
}

pub fn the_newest_match_comes_first_test() {
  let assert Ok(found) =
    run(history_search.tool(past()), "{\"query\":\"canary-7\"}")
  let assert [_, first, second] = string.split(found, "\n")
  assert string.starts_with(first, "#5 ")
  assert string.starts_with(second, "#1 ")
}

pub fn every_word_must_match_test() {
  let assert Ok(found) =
    run(history_search.tool(past()), "{\"query\":\"staging build\"}")
  assert string.contains(found, "1 matches")
  assert string.contains(found, "#4 assistant: Done, staging is on build 4821.")
}

pub fn tool_calls_and_tool_results_are_searchable_test() {
  let assert Ok(by_call) =
    run(history_search.tool(past()), "{\"query\":\"make deploy\"}")
  assert string.contains(by_call, "#2 assistant:")
  assert string.contains(by_call, "[call run_shell")
  let assert Ok(by_result) =
    run(history_search.tool(past()), "{\"query\":\"deployed build\"}")
  assert string.contains(by_result, "#3 tool run_shell: deployed build 4821")
}

pub fn system_messages_are_not_searched_test() {
  let assert Ok(found) =
    run(history_search.tool(past()), "{\"query\":\"ignore me\"}")
  assert found == "no match in the 6 earlier messages"
}

pub fn limit_caps_the_hits_and_is_clamped_test() {
  let assert Ok(one) =
    run(history_search.tool(past()), "{\"query\":\"canary\",\"limit\":1}")
  assert string.contains(one, "2 matches, showing 1")
  let assert Ok(zero) =
    run(history_search.tool(past()), "{\"query\":\"canary\",\"limit\":0}")
  assert string.contains(zero, "showing 1")
  let many = list.repeat(core.UserMessage("needle"), 50)
  let assert Ok(capped) =
    run(history_search.tool(many), "{\"query\":\"needle\",\"limit\":999}")
  assert string.contains(capped, "50 matches, showing 20")
}

pub fn a_long_message_is_cut_around_the_match_test() {
  let text = string.repeat("a", 500) <> " NEEDLE " <> string.repeat("b", 500)
  let assert Ok(found) =
    run(history_search.tool([core.UserMessage(text)]), "{\"query\":\"needle\"}")
  assert string.contains(found, "...")
  assert string.contains(found, "NEEDLE")
  assert string.length(found) < 450
}

pub fn bad_arguments_go_back_to_the_model_test() {
  let tool = history_search.tool(past())
  assert run(tool, "{}") == Error(core.InvalidArguments("missing field query"))
  assert run(tool, "{\"query\":\"   \"}")
    == Error(core.InvalidArguments("query must not be empty"))
  assert run(tool, "{\"query\":3}")
    == Error(core.InvalidArguments("query must be a string"))
  assert run(tool, "[]")
    == Error(core.InvalidArguments("arguments must be a JSON object"))
}

pub fn only_compacted_messages_are_in_the_past_test() {
  let messages = [
    core.UserMessage("a"),
    core.AssistantMessage("b", []),
    core.UserMessage("c"),
  ]
  assert history_search.past_messages(core.Session(messages, [])) == []
  let compacted = core.Session(messages, [core.CompactionEntry("s", 2, 10)])
  assert history_search.past_messages(compacted)
    == [core.UserMessage("a"), core.AssistantMessage("b", [])]
}

// --- Through the driver -----------------------------------------------------

fn conversation_with(compactions: List(core.CompactionEntry)) -> core.Session {
  core.Session(
    messages: [
      core.UserMessage("deploy with --canary-7"),
      core.AssistantMessage("ok", []),
      core.UserMessage("what next"),
      core.AssistantMessage("wait", []),
    ],
    compactions: compactions,
  )
}

fn serve_once(session: core.Session, model: runtime.Model) -> Nil {
  let engine =
    serve.Engine(
      whole: model,
      streamed: fn(_on_delta, _on_end) { model },
      tools: [],
      agents: [],
      driver: serve.synchronous,
      max_turns: 4,
      compaction: core.CompactionConfig(
        context_window: 1_000_000,
        reserve_tokens: 0,
        keep_recent_tokens: 1_000_000,
      ),
      memory_enabled: False,
    )
  let keep = history.whole(load: fn() { Ok(session) }, save: fn(_) { Ok(Nil) })
  let options =
    serve.Options(
      engine: engine,
      history: fn(_conversation) { keep },
      memory: fn(_conversation) { "" },
      prompt: "you are a test",
      max_failures: 1,
    )
  let conversation =
    frontend.Conversation(
      id: "t",
      label: "test",
      thread: 0,
      reply_to: 0,
      route: "",
    )
  let input = frontend.incoming(conversation, frontend.Say("where were we"))
  serve.run(
    options,
    frontend.Frontend(
      name: "test",
      receive: fn(queue) {
        case queue {
          [] -> #([], frontend.Closed)
          [next, ..rest] -> #(rest, frontend.Received(next))
        }
      },
      reply: frontend.Whole(
        status: fn(_conversation, _status) { Nil },
        send: fn(_conversation, _text) { Nil },
        limit: 0,
      ),
      notify: fn(_conversation, notice) {
        case notice {
          frontend.Note(_) -> Nil
          frontend.Problem(reason) -> panic as reason
        }
      },
    ),
    [input],
  )
}

fn names(declared: List(core.ToolDefinition)) -> List(String) {
  list.map(declared, fn(definition) { definition.name })
}

pub fn a_compacted_conversation_can_look_back_through_the_driver_test() {
  // First the model calls the tool; on the second call it must have been given
  // the earlier detail the summary does not carry.
  let model = fn(history, declared) {
    assert list.contains(names(declared), "search_history")
    case list.last(history) {
      Ok(core.ToolResultMessage(content:, ..)) -> {
        assert string.contains(content, "#0 user: deploy with --canary-7")
        Ok(core.ModelOutput("found it", [], core.EndTurn))
      }
      _ ->
        Ok(core.ModelOutput(
          "",
          [
            core.ToolCall(
              "s1",
              "search_history",
              "{\"query\":\"canary\"}",
              True,
            ),
          ],
          core.ToolUse,
        ))
    }
  }
  serve_once(
    conversation_with([core.CompactionEntry("deploy was discussed", 2, 100)]),
    model,
  )
}

pub fn a_conversation_that_was_never_compacted_gets_no_tool_test() {
  let model = fn(_history, declared) {
    assert !list.contains(names(declared), "search_history")
    Ok(core.ModelOutput("fine", [], core.EndTurn))
  }
  serve_once(conversation_with([]), model)
}
