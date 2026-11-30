//// Google Tasks: what the user said they would do.
////
//// A `State` like the calendar. A task past its due day is the one thing here
//// that wakes the model unprompted; the rest is background for a message that
//// something else caused. Google stores a due date as midnight UTC of that
//// day and drops the time, so "due" is the whole day, not an instant.

import glanty_connectors.{
  type Observation, type Poll, High, Low, Normal, Observation, Poll, State,
}
import glanty_connectors/time
import glanty_connectors/web
import glanty_llm
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/string

pub fn poll(token: String, list_id: String, now: Int) -> Poll {
  Poll(
    source: "tasks",
    request: web.get(
      "https://tasks.googleapis.com/tasks/v1/lists/" <> list_id <> "/tasks",
      [
        #("showCompleted", "false"),
        #("showHidden", "false"),
        #("maxResults", "100"),
      ],
      token,
      [],
    ),
    read: reader(now),
  )
}

/// Read an answer to this request without sending it, for a host that got the
/// same JSON some other way (the `gws` CLI prints the API's body as it is).
pub fn reader(
  now: Int,
) -> fn(glanty_llm.HttpResponse) -> Result(List(Observation), String) {
  fn(response) { web.read(response, tasks(now)) }
}

fn tasks(now: Int) -> decode.Decoder(List(Observation)) {
  use items <- decode.optional_field("items", [], decode.list(task(now)))
  decode.success(option.values(items))
}

fn task(now: Int) -> decode.Decoder(Option(Observation)) {
  use id <- decode.field("id", decode.string)
  use title <- decode.optional_field("title", "", decode.string)
  use status <- decode.optional_field("status", "needsAction", decode.string)
  use notes <- decode.optional_field("notes", "", decode.string)
  use due <- decode.optional_field("due", "", decode.string)
  use link <- decode.optional_field("webViewLink", "", decode.string)
  let due_at = option.from_result(time.parse(due))
  case status, title {
    "completed", _ -> decode.success(None)
    _, "" -> decode.success(None)
    _, _ ->
      decode.success(
        Some(Observation(
          source: "tasks",
          id: id,
          title: title,
          detail: detail(due_at, now, notes),
          url: link,
          at: due_at,
          urgency: urgency(due_at, now),
          mode: State,
        )),
      )
  }
}

fn detail(due: Option(Int), now: Int, notes: String) -> String {
  let state = case due {
    None -> "no due date"
    Some(at) ->
      case urgency(due, now) {
        High -> "overdue"
        _ -> "due " <> string_date(at)
      }
  }
  case web.one_line(notes) {
    "" -> state
    note -> state <> "; " <> web.clip(note, 120)
  }
}

fn string_date(at: Int) -> String {
  string.slice(time.format(at), 0, 10)
}

/// Overdue once the due day has ended; the soonest two days are worth a line.
pub fn urgency(due: Option(Int), now: Int) -> glanty_connectors.Urgency {
  case due {
    None -> Low
    Some(at) ->
      case at + 86_400 <= now {
        True -> High
        False ->
          case at <= now + 2 * 86_400 {
            True -> Normal
            False -> Low
          }
      }
  }
}
