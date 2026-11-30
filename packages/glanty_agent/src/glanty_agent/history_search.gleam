//// Search the part of a conversation that compaction has taken out of the
//// model's context.
////
//// The stored session keeps every message (compaction only moves
//// `first_kept_index`), but the model sees a summary in place of everything
//// before it. This is the way back: a read-only tool over exactly those
//// earlier messages, so a detail the summary dropped can be looked up again.
////
//// It is built per turn from a snapshot of the session. Messages that are
//// still in the context are not searchable, since the model already has them.

import glanty/core
import glanty/runtime
import glanty_value
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// Hits returned when the model does not say how many it wants.
pub const default_limit = 5

/// The most hits one call returns, whatever the model asks for.
pub const max_limit = 20

/// How much text is shown around a match.
const snippet_length = 300

/// The messages compaction has replaced with a summary: everything before the
/// latest `first_kept_index`. Empty when the session was never compacted.
/// Positions in the list are positions in `Session.messages`.
pub fn past_messages(session: core.Session) -> List(core.Message) {
  case list.last(session.compactions) {
    Ok(entry) -> list.take(session.messages, entry.first_kept_index)
    Error(Nil) -> []
  }
}

/// The `search_history` tool over `past`.
pub fn tool(past: List(core.Message)) -> runtime.Tool {
  reading(fn() { Ok(past) })
}

/// The `search_history` tool over the first `stored` messages of the
/// conversation `load` reads, followed by `after`. The stored part is read
/// only when the model searches.
///
/// A turn's own copy of the conversation is hollow before the cut it started
/// with (`keeper.hollow`), so that part comes from the store: once per call,
/// in the tool's process, which is gone when the call is. What lies between
/// that cut and one the turn made itself is in the turn's copy, and may not be
/// stored yet, so it is passed as `after`.
pub fn from_store(
  load: fn() -> Result(core.Session, String),
  stored: Int,
  after: List(core.Message),
) -> runtime.Tool {
  reading(fn() {
    load()
    |> result.map(fn(session) {
      list.append(list.take(session.messages, stored), after)
    })
  })
}

fn reading(past: fn() -> Result(List(core.Message), String)) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "search_history",
      description: "Search the earlier part of this conversation that was summarized and is no longer in your context. Use it when the summary lacks a detail you need, such as an exact command, path, number or decision. All words in `query` must appear in a message (case-insensitive). Returns the newest matches first, each with its message number.",
      parameters: "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"query\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(
        glanty_value.parse(arguments)
        |> result.map_error(core.InvalidArguments),
      )
      use query <- result.try(query_of(arguments))
      use past <- result.try(past() |> result.map_error(core.ToolFailed))
      Ok(search(past, query, limit_of(arguments)))
    },
  )
}

/// Search `past` for messages containing every word of `query`.
pub fn search(past: List(core.Message), query: String, limit: Int) -> String {
  let terms = terms_of(query)
  let limit = int.clamp(limit, 1, max_limit)
  let hits =
    past
    |> list.index_map(fn(message, index) { #(index, message) })
    |> list.filter_map(fn(entry) { hit_of(entry, terms) })
    |> list.reverse
  case hits {
    [] ->
      "no match in the "
      <> int.to_string(list.length(past))
      <> " earlier messages"
    _ -> {
      let shown = list.take(hits, limit)
      let header =
        int.to_string(list.length(hits))
        <> " matches, showing "
        <> int.to_string(list.length(shown))
        <> " (newest first)"
      let lines =
        list.map(shown, fn(hit) {
          let #(index, role, text, lowered) = hit
          "#"
          <> int.to_string(index)
          <> " "
          <> role
          <> ": "
          <> snippet(text, lowered, terms)
        })
      string.join([header, ..lines], "\n")
    }
  }
}

/// The message at `index` as a hit, when it holds every term.
fn hit_of(
  entry: #(Int, core.Message),
  terms: List(String),
) -> Result(#(Int, String, String, String), Nil) {
  let #(index, message) = entry
  case searchable(message) {
    Error(Nil) -> Error(Nil)
    Ok(#(role, text)) -> {
      let lowered = string.lowercase(text)
      case list.all(terms, fn(term) { string.contains(lowered, term) }) {
        True -> Ok(#(index, role, text, lowered))
        False -> Error(Nil)
      }
    }
  }
}

fn terms_of(query: String) -> List(String) {
  query
  |> string.lowercase
  |> string.split(" ")
  |> list.filter(fn(term) { term != "" })
}

fn query_of(arguments: glanty_value.Value) -> Result(String, core.ToolFailure) {
  case arguments {
    glanty_value.Object(entries) ->
      case list.key_find(entries, "query") {
        Ok(glanty_value.Text(query)) ->
          case terms_of(query) {
            [] -> Error(core.InvalidArguments("query must not be empty"))
            _ -> Ok(query)
          }
        Ok(_) -> Error(core.InvalidArguments("query must be a string"))
        Error(_) -> Error(core.InvalidArguments("missing field query"))
      }
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}

fn limit_of(arguments: glanty_value.Value) -> Int {
  case arguments {
    glanty_value.Object(entries) ->
      case list.key_find(entries, "limit") {
        Ok(glanty_value.Integer(limit)) -> limit
        _ -> default_limit
      }
    _ -> default_limit
  }
}

/// The text of a message that can be searched, with the role to show it under.
/// System messages are not part of the conversation.
fn searchable(message: core.Message) -> Result(#(String, String), Nil) {
  case message {
    core.SystemMessage(_) -> Error(Nil)
    core.UserMessage(content) -> Ok(#("user", content))
    core.AssistantMessage(content, calls) ->
      Ok(#(
        "assistant",
        string.join(
          [
            content,
            ..list.map(calls, fn(call) {
              "[call " <> call.name <> " " <> call.arguments <> "]"
            })
          ],
          " ",
        ),
      ))
    core.ToolResultMessage(name:, content:, ..) ->
      Ok(#("tool " <> name, content))
  }
}

/// About `snippet_length` characters around the first term that matches, with
/// an ellipsis where text was cut.
fn snippet(text: String, lowered: String, terms: List(String)) -> String {
  let at = case terms {
    [term, ..] ->
      case string.split_once(lowered, term) {
        Ok(#(before, _)) -> string.length(before)
        Error(Nil) -> 0
      }
    [] -> 0
  }
  let start = int.max(0, at - snippet_length / 3)
  let piece = string.slice(text, start, snippet_length)
  let head = case start > 0 {
    True -> "..."
    False -> ""
  }
  let tail = case start + snippet_length < string.length(text) {
    True -> "..."
    False -> ""
  }
  head <> string.replace(piece, "\n", " ") <> tail
}
