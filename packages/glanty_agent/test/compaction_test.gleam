import glanty/core
import glanty_agent/compaction
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

fn sample() -> core.Session {
  core.Session(
    messages: [
      core.UserMessage("first task"),
      core.AssistantMessage("", [core.ToolCall("1", "read_file", "{}", True)]),
      core.ToolResultMessage("1", "read_file", "contents", False),
      core.AssistantMessage("done", []),
      core.UserMessage("second task"),
      core.AssistantMessage("second answer", []),
      core.UserMessage("third task"),
    ],
    compactions: [],
  )
}

fn low_budget() -> core.CompactionConfig {
  core.CompactionConfig(
    context_window: 1,
    reserve_tokens: 0,
    keep_recent_tokens: 50,
  )
}

pub fn preserves_complete_tool_transactions_test() {
  let session = sample()
  let assert Some(request) =
    compaction.prepare(session, "system", [], low_budget())
  assert request.first_kept_index == 4
  assert request.messages_to_summarize
    == [
      core.UserMessage("first task"),
      core.AssistantMessage("", [core.ToolCall("1", "read_file", "{}", True)]),
      core.ToolResultMessage("1", "read_file", "contents", False),
      core.AssistantMessage("done", []),
    ]
  assert request.messages_to_keep
    == [
      core.UserMessage("second task"),
      core.AssistantMessage("second answer", []),
      core.UserMessage("third task"),
    ]
  let assert Ok(compacted) = compaction.apply(session, request, "work done")
  assert compacted.messages == session.messages
  assert compaction.project(compacted, "system")
    == [
      core.SystemMessage("system"),
      core.SystemMessage("Conversation summary:\nwork done"),
      core.UserMessage("second task"),
      core.AssistantMessage("second answer", []),
      core.UserMessage("third task"),
    ]
}

pub fn carries_previous_summary_into_next_request_test() {
  let session = sample()
  let assert Some(first) =
    compaction.prepare(session, "system", [], low_budget())
  let assert Ok(compacted) = compaction.apply(session, first, "first summary")
  let extended =
    core.Session(
      ..compacted,
      messages: list.append(compacted.messages, [
        core.AssistantMessage("third answer", []),
        core.UserMessage("fourth task"),
      ]),
    )
  let assert Some(second) =
    compaction.prepare(extended, "system", [], low_budget())
  assert second.previous_summary == Some("first summary")
  assert second.first_kept_index > first.first_kept_index
  assert compaction.summary_messages(second)
    |> list.any(fn(message) {
      case message {
        core.UserMessage(content) -> string.contains(content, "first summary")
        _ -> False
      }
    })
}

pub fn below_threshold_does_not_compact_test() {
  let config = core.CompactionConfig(128_000, 16_384, 20_000)
  assert compaction.prepare(sample(), "system", [], config) == None
}
