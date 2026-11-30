//// Incremental decoder for Chat Completions server-sent events.

import glanty/core
import glanty_value.{type Value}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Stream {
  Stream(
    pending: String,
    data_rev: List(String),
    content: String,
    calls: Dict(Int, Call),
    finish: String,
    done: Bool,
    seen: Bool,
    error: Option(String),
  )
}

pub type Call {
  Call(id: String, name: String, arguments: String)
}

pub fn new() -> Stream {
  Stream("", [], "", dict.new(), "", False, False, None)
}

/// Feed any text fragment. Returns only the newly arrived assistant text.
pub fn feed(stream: Stream, chunk: String) -> #(Stream, List(String)) {
  let parts = string.split(stream.pending <> chunk, "\n") |> list.reverse
  case parts {
    [] -> #(stream, [])
    [pending, ..complete_rev] -> {
      let stream = Stream(..stream, pending: pending)
      list.fold(list.reverse(complete_rev), #(stream, []), fn(acc, line) {
        let #(current, deltas) = acc
        let #(next, delta) = line_received(current, line)
        case delta {
          Some(text) -> #(next, list.append(deltas, [text]))
          None -> #(next, deltas)
        }
      })
    }
  }
}

/// Flush a final unterminated line or event, then produce a complete model turn.
pub fn finish(stream: Stream) -> Result(core.ModelOutput, String) {
  let #(stream, _) =
    line_received(Stream(..stream, pending: ""), stream.pending)
  let #(stream, _) = dispatch(Stream(..stream, data_rev: []), stream.data_rev)
  case stream.error {
    Some(reason) -> Error(reason)
    None ->
      case stream.seen && { terminated(stream) || !has_partial_call(stream) } {
        False -> Error("stream ended before a complete model response")
        True -> {
          let calls =
            dict.to_list(stream.calls)
            |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
            |> list.map(fn(entry) {
              let Call(id:, name:, arguments:) = entry.1
              core.ToolCall(
                id,
                name,
                arguments,
                glanty_value.is_json(arguments),
              )
            })
          let stop_reason = case stream.finish, calls {
            "length", _ | "max_tokens", _ -> core.OutputTruncated
            _, [] -> core.EndTurn
            _, _ -> core.ToolUse
          }
          Ok(core.ModelOutput(stream.content, calls, stop_reason))
        }
      }
  }
}

fn terminated(stream: Stream) -> Bool {
  stream.done || stream.finish != ""
}

/// Some providers close the stream after a short answer without sending
/// `finish_reason` or `[DONE]`. That is a normal end for text, but a tool call
/// whose arguments are not yet valid JSON can only be a cut-off stream.
fn has_partial_call(stream: Stream) -> Bool {
  dict.values(stream.calls)
  |> list.any(fn(call) { !glanty_value.is_json(call.arguments) })
}

fn line_received(
  stream: Stream,
  raw_line: String,
) -> #(Stream, Option(String)) {
  let line = case string.ends_with(raw_line, "\r") {
    True -> string.drop_end(raw_line, 1)
    False -> raw_line
  }
  case line {
    "" -> dispatch(Stream(..stream, data_rev: []), stream.data_rev)
    _ ->
      case string.starts_with(line, "data:") {
        True -> {
          let data = string.drop_start(line, 5)
          let data = case string.starts_with(data, " ") {
            True -> string.drop_start(data, 1)
            False -> data
          }
          #(Stream(..stream, data_rev: [data, ..stream.data_rev]), None)
        }
        False -> #(stream, None)
      }
  }
}

fn dispatch(
  stream: Stream,
  data_rev: List(String),
) -> #(Stream, Option(String)) {
  case data_rev {
    [] -> #(stream, None)
    _ -> {
      let data = string.join(list.reverse(data_rev), "\n")
      case data {
        "[DONE]" -> #(Stream(..stream, done: True), None)
        _ ->
          case glanty_value.parse(data) {
            Error(reason) -> #(
              Stream(..stream, error: Some("invalid stream event: " <> reason)),
              None,
            )
            Ok(document) -> event_received(stream, document)
          }
      }
    }
  }
}

fn event_received(
  stream: Stream,
  document: Value,
) -> #(Stream, Option(String)) {
  case field(document, "error") {
    glanty_value.Object(_) -> #(
      Stream(
        ..stream,
        error: Some(
          "provider error: " <> text(field(field(document, "error"), "message")),
        ),
      ),
      None,
    )
    _ ->
      case field(document, "choices") {
        glanty_value.Array([choice, ..]) -> {
          let delta = field(choice, "delta")
          let content = text(field(delta, "content"))
          let calls = case field(delta, "tool_calls") {
            glanty_value.Array(parts) ->
              list.fold(parts, stream.calls, add_call)
            _ -> stream.calls
          }
          let finish = case text(field(choice, "finish_reason")) {
            "" -> stream.finish
            reason -> reason
          }
          let stream =
            Stream(
              ..stream,
              seen: True,
              content: stream.content <> content,
              calls: calls,
              finish: finish,
            )
          case content {
            "" -> #(stream, None)
            _ -> #(stream, Some(content))
          }
        }
        _ -> #(stream, None)
      }
  }
}

fn add_call(calls: Dict(Int, Call), part: Value) -> Dict(Int, Call) {
  let index = case field(part, "index") {
    glanty_value.Integer(index) -> index
    _ -> 0
  }
  let previous = case dict.get(calls, index) {
    Ok(call) -> call
    Error(Nil) -> Call("", "", "")
  }
  let id = text(field(part, "id"))
  let name = text(field(field(part, "function"), "name"))
  let arguments = text(field(field(part, "function"), "arguments"))
  dict.insert(
    calls,
    index,
    Call(
      id: previous.id <> id,
      name: previous.name <> name,
      arguments: previous.arguments <> arguments,
    ),
  )
}

fn field(document: Value, name: String) -> Value {
  case document {
    glanty_value.Object(entries) ->
      case list.key_find(entries, name) {
        Ok(found) -> found
        Error(Nil) -> glanty_value.Null
      }
    _ -> glanty_value.Null
  }
}

fn text(document: Value) -> String {
  case document {
    glanty_value.Text(content) -> content
    _ -> ""
  }
}
