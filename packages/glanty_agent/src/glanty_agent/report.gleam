//// Rendering a finished run for a terminal.
////
//// Presentation is the program's business, not the loop's, so it lives here
//// rather than in `glanty`.

import glanty/core
import glanty/runtime
import gleam/list
import gleam/string

/// The whole run as lines: one per message, then the outcome.
pub fn lines(run: core.Run) -> List(String) {
  list.append(list.map(run.history, message), [runtime.summary(run)])
}

fn message(message: core.Message) -> String {
  case message {
    core.SystemMessage(content) -> "system:    " <> content
    core.UserMessage(content) -> "user:      " <> content
    core.AssistantMessage(content, []) -> "assistant: " <> content
    core.AssistantMessage(_, calls) -> "assistant: calls " <> named(calls)
    core.ToolResultMessage(tool_call_id:, content:, failed: True, ..) ->
      "tool!      " <> tool_call_id <> " " <> content
    core.ToolResultMessage(tool_call_id:, content:, ..) ->
      "tool:      " <> tool_call_id <> " " <> content
  }
}

fn named(calls: List(core.ToolCall)) -> String {
  calls
  |> list.map(fn(call) { call.name <> "#" <> call.id })
  |> string.join(", ")
}
