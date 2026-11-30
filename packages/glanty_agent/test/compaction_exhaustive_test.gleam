//// Bounded exhaustive check of `glanty_agent/compaction`.
////
//// The promise: compacting a conversation never leaves the model a context in
//// which a tool call has lost its result, a result has lost its call, or the
//// context starts mid-turn. The provider rejects such a context, and since the
//// stored session is append-only the conversation then cannot recover.
////
//// Not sampled: every conversation of 1 to 4 turns, where each turn is one of
//// 5 shapes in 2 content sizes, is compacted with 12 budget/tool settings, and
//// compacted again after every turn. See
//// `.claude/skills/verify-compaction/SKILL.md`.

import glanty/core
import glanty_agent/compaction
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// One turn: which shape, and whether its text is long.
type Turn =
  #(Int, Bool)

fn turn_messages(index: Int, turn: Turn) -> List(core.Message) {
  let #(shape, big) = turn
  let text = case big {
    True -> string.repeat("x", 300)
    False -> string.repeat("x", 3)
  }
  let id = fn(k) { "t" <> int.to_string(index) <> "c" <> int.to_string(k) }
  let call = fn(k) { core.ToolCall(id(k), "read_file", "{}", True) }
  let result = fn(k) { core.ToolResultMessage(id(k), "read_file", text, False) }
  let user = core.UserMessage(text)
  case shape {
    // A question nobody answered (the next turn starts right after it).
    0 -> [user]
    // Plain answer.
    1 -> [user, core.AssistantMessage(text, [])]
    // One tool call, then the answer.
    2 -> [
      user,
      core.AssistantMessage("", [call(1)]),
      result(1),
      core.AssistantMessage(text, []),
    ]
    // Two tool calls in one assistant message, then the answer.
    3 -> [
      user,
      core.AssistantMessage("", [call(1), call(2)]),
      result(1),
      result(2),
      core.AssistantMessage(text, []),
    ]
    // Stopped by the turn limit after the tool result (what /continue resumes).
    _ -> [user, core.AssistantMessage("", [call(1)]), result(1)]
  }
}

fn all_turns() -> List(Turn) {
  list.flat_map([0, 1, 2, 3, 4], fn(shape) { [#(shape, False), #(shape, True)] })
}

fn sequences(length: Int) -> List(List(Turn)) {
  case length {
    0 -> [[]]
    _ ->
      sequences(length - 1)
      |> list.flat_map(fn(prefix) {
        list.map(all_turns(), fn(turn) { list.append(prefix, [turn]) })
      })
  }
}

fn configs() -> List(#(core.CompactionConfig, List(core.ToolDefinition))) {
  let tool =
    core.ToolDefinition("t", string.repeat("d", 300), string.repeat("p", 30))
  list.flat_map([0, 30, 100, 300, 1000, 5000], fn(keep) {
    let config =
      core.CompactionConfig(
        context_window: 1,
        reserve_tokens: 0,
        keep_recent_tokens: keep,
      )
    [#(config, []), #(config, [tool])]
  })
}

/// A context the provider would accept: starts at a user message, and each
/// assistant tool call is answered by exactly its results before anything else.
fn well_formed(messages: List(core.Message)) -> Result(Nil, String) {
  case messages {
    [core.UserMessage(_), ..] -> walk(messages, [])
    _ -> Error("does not start with a user message")
  }
}

fn walk(
  messages: List(core.Message),
  pending: List(String),
) -> Result(Nil, String) {
  case messages, pending {
    [], [] -> Ok(Nil)
    [], _ -> Error("call without result: " <> string.join(pending, ","))
    [core.ToolResultMessage(tool_call_id: id, ..), ..rest], _ ->
      case list.contains(pending, id) {
        True -> walk(rest, list.filter(pending, fn(p) { p != id }))
        False -> Error("result without call: " <> id)
      }
    [_, ..], [_, ..] ->
      Error(
        "call without result before next message: " <> string.join(pending, ","),
      )
    [core.AssistantMessage(_, calls), ..rest], [] ->
      walk(rest, list.map(calls, fn(call) { call.id }))
    [_, ..rest], [] -> walk(rest, [])
  }
}

fn first_kept(session: core.Session) -> Int {
  case list.last(session.compactions) {
    Ok(entry) -> entry.first_kept_index
    Error(_) -> 0
  }
}

fn check_round(
  session: core.Session,
  config: core.CompactionConfig,
  tools: List(core.ToolDefinition),
) -> Result(core.Session, String) {
  case compaction.prepare(session, "p", tools, config) {
    None -> Ok(session)
    Some(request) -> {
      let start = first_kept(session)
      let cut = request.first_kept_index
      let rest = list.drop(session.messages, start)
      case cut > start {
        False -> Error("cut did not move forward: " <> int.to_string(cut))
        True ->
          case
            list.append(request.messages_to_summarize, request.messages_to_keep)
            == rest
          {
            False -> Error("summarize ++ keep is not the uncompacted tail")
            True ->
              case well_formed(request.messages_to_summarize) {
                Error(why) -> Error("summarized part: " <> why)
                Ok(_) ->
                  case well_formed(request.messages_to_keep) {
                    Error(why) -> Error("kept part: " <> why)
                    Ok(_) ->
                      case compaction.apply(session, request, "summary") {
                        Error(why) -> Error("apply refused: " <> why)
                        Ok(compacted) -> {
                          let projected = compaction.project(compacted, "p")
                          case
                            compacted.messages == session.messages
                            && list.drop(projected, 2)
                            == request.messages_to_keep
                          {
                            False ->
                              Error(
                                "session was rewritten or the projection is not summary + kept part",
                              )
                            True ->
                              case well_formed(list.drop(projected, 2)) {
                                Error(why) -> Error("projection: " <> why)
                                Ok(_) -> Ok(compacted)
                              }
                          }
                        }
                      }
                  }
              }
          }
      }
    }
  }
}

fn run_sequence(
  sequence: List(Turn),
  config: core.CompactionConfig,
  tools: List(core.ToolDefinition),
) -> Result(Nil, String) {
  let start = core.Session(messages: [], compactions: [])
  list.index_fold(sequence, Ok(start), fn(state, turn, index) {
    case state {
      Error(why) -> Error(why)
      Ok(session) ->
        check_round(
          core.Session(
            ..session,
            messages: list.append(session.messages, turn_messages(index, turn)),
          ),
          config,
          tools,
        )
    }
  })
  |> result_nil
}

fn result_nil(result: Result(core.Session, String)) -> Result(Nil, String) {
  case result {
    Ok(_) -> Ok(Nil)
    Error(why) -> Error(why)
  }
}

pub fn compaction_keeps_tool_transactions_whole_test() {
  let sequences = list.flat_map([1, 2, 3, 4], fn(length) { sequences(length) })
  let failures =
    list.flat_map(configs(), fn(setting) {
      let #(config, tools) = setting
      list.filter_map(sequences, fn(sequence) {
        case run_sequence(sequence, config, tools) {
          Ok(_) -> Error(Nil)
          Error(why) ->
            Ok(
              why
              <> "\n  turns (shape, long?): "
              <> string.inspect(sequence)
              <> "\n  keep_recent_tokens="
              <> int.to_string(config.keep_recent_tokens)
              <> " tools="
              <> int.to_string(list.length(tools)),
            )
        }
      })
    })
  case failures {
    [] -> Nil
    [first, ..] ->
      panic as {
        int.to_string(list.length(failures))
        <> " counterexamples; first:\n  "
        <> first
      }
  }
}
