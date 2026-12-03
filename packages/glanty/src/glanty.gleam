//// An example of glanty in use.
////
//// With a mock model and one naive tool, a single run walks through
//// "wrong arguments -> the failure goes back to the model -> the model retries
//// -> completion". Both the model and the tool are pure, so the two targets
//// produce the same result.
////
//// Gleam has no conditional imports, so this one module keeps importing the
//// adapter of the other target as well (which costs one unused import warning
//// per build). It goes away once the runtimes are split into an Erlang and a
//// JavaScript package.
////
//// Run it with:
////   gleam run --target erlang
////   gleam run --target javascript

import glanty/core
import glanty/runtime
@target(erlang)
import glanty/runtime/erlang
@target(javascript)
import glanty/runtime/javascript
import gleam/list
import gleam/result
import gleam/string

@target(erlang)
pub fn main() -> Nil {
  let run = erlang.run(example(), [core.UserMessage("shout gleam")])
  list.each(transcript(run), erlang.trace)
}

@target(javascript)
pub fn main() -> Nil {
  let run = javascript.run(example(), [core.UserMessage("shout gleam")])
  list.each(transcript(run), javascript.trace)
}

/// The configuration used by the example.
pub fn example() -> runtime.Config {
  runtime.solo(model: mock_model, tools: [upcase_tool()], max_turns: 4)
}

/// Renders the history as one readable line per message.
pub fn transcript(run: core.Run) -> List(String) {
  list.map(run.history, fn(message) {
    case message {
      core.SystemMessage(content) -> "system:    " <> content
      core.UserMessage(content) -> "user:      " <> content
      core.AssistantMessage(content, []) -> "assistant: " <> content
      core.AssistantMessage(_, calls) ->
        "assistant: calls "
        <> string.join(
          list.map(calls, fn(call) { call.name <> "#" <> call.id }),
          ", ",
        )
      core.ToolResultMessage(tool_call_id:, content:, failed: True, ..) ->
        "tool!      " <> tool_call_id <> " " <> content
      core.ToolResultMessage(tool_call_id:, content:, ..) ->
        "tool:      " <> tool_call_id <> " " <> content
    }
  })
}

/// A mock model that decides its next response from the last message alone.
fn mock_model(
  history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  case list.last(history) {
    // First turn: call the tool with a deliberately wrong key.
    Ok(core.UserMessage(_)) ->
      Ok(core.ModelOutput(
        "",
        [core.ToolCall("call_1", "upcase", "{\"txt\":\"gleam\"}", True)],
        core.ToolUse,
      ))
    // The failure came back, so fix the arguments and call again.
    Ok(core.ToolResultMessage(failed: True, ..)) ->
      Ok(core.ModelOutput(
        "",
        [core.ToolCall("call_2", "upcase", "{\"text\":\"gleam\"}", True)],
        core.ToolUse,
      ))
    // Turn the tool's result into the completion as is.
    Ok(core.ToolResultMessage(content:, failed: False, ..)) ->
      Ok(core.ModelOutput(content, [], core.EndTurn))
    _ -> Error("unexpected history")
  }
}

fn upcase_tool() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "upcase",
      description: "Returns text in upper case",
      parameters: "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}",
    ),
    run: fn(arguments) {
      text_field(arguments)
      |> result.map(string.uppercase)
    },
  )
}

/// Core does not interpret JSON, so the tool peels the arguments itself. This
/// one stays naive because it is an example; a real tool should use a JSON
/// decoder.
fn text_field(arguments: String) -> Result(String, core.ToolFailure) {
  case string.split(arguments, "\"text\":\"") {
    [_, rest] ->
      case string.split(rest, "\"") {
        [value, ..] -> Ok(value)
        [] -> Error(core.InvalidArguments("unterminated text field"))
      }
    _ ->
      Error(core.InvalidArguments("expected a text field, got " <> arguments))
  }
}
