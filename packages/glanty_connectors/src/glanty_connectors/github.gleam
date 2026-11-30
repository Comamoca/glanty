//// GitHub notifications: what is waiting on the user.
////
//// The notifications API already does the sorting a person would do — review
//// requests, assignments, mentions — and records why each one arrived, so the
//// reason is the urgency. `since` keeps the payload to what changed after the
//// last poll; the digest's memory is what actually prevents repeats.

import glanty_connectors.{
  type Observation, type Poll, High, Low, Normal, Observation, Poll,
}
import glanty_connectors/time
import glanty_connectors/web
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/string

pub fn poll(token: String, since: Option(Int)) -> Poll {
  let params = case since {
    Some(at) -> [#("since", time.format(at))]
    None -> []
  }
  Poll(
    source: "github",
    request: web.get(
      "https://api.github.com/notifications",
      [#("all", "false"), #("per_page", "50"), ..params],
      token,
      [
        #("accept", "application/vnd.github+json"),
        #("x-github-api-version", "2022-11-28"),
      ],
    ),
    read: fn(response) { web.read(response, decode.list(notification())) },
  )
}

fn notification() -> decode.Decoder(Observation) {
  use id <- decode.field("id", decode.string)
  use reason <- decode.field("reason", decode.string)
  use updated <- decode.field("updated_at", decode.string)
  use title <- decode.subfield(["subject", "title"], decode.string)
  use kind <- decode.subfield(["subject", "type"], decode.string)
  use api_url <- decode.subfield(
    ["subject", "url"],
    decode.optional(decode.string),
  )
  use repo <- decode.subfield(["repository", "full_name"], decode.string)
  decode.success(Observation(
    source: "github",
    // The notification id is stable while the thread lives; the timestamp makes
    // new activity on the same thread a new event.
    id: id <> "@" <> updated,
    title: repo <> ": " <> title,
    detail: kind <> ", " <> describe_reason(reason),
    url: html_url(option.unwrap(api_url, "")),
    at: option.from_result(time.parse(updated)),
    urgency: urgency(reason),
    mode: glanty_connectors.Event,
  ))
}

pub fn urgency(reason: String) -> glanty_connectors.Urgency {
  case reason {
    "review_requested"
    | "assign"
    | "mention"
    | "team_mention"
    | "security_alert"
    | "approval_requested" -> High
    "author" | "comment" | "state_change" | "manual" -> Normal
    _ -> Low
  }
}

fn describe_reason(reason: String) -> String {
  case reason {
    "review_requested" -> "your review was requested"
    "assign" -> "assigned to you"
    "mention" | "team_mention" -> "you were mentioned"
    "author" -> "activity on your thread"
    "ci_activity" -> "CI activity"
    "security_alert" -> "security alert"
    other -> string.replace(other, "_", " ")
  }
}

/// `https://api.github.com/repos/o/r/pulls/7` → `https://github.com/o/r/pull/7`.
/// Anything unrecognised comes back as it was: an API link still resolves to
/// something, which beats an invented page.
pub fn html_url(api_url: String) -> String {
  case string.replace(api_url, "https://api.github.com/repos/", "") {
    same if same == api_url -> api_url
    path ->
      "https://github.com/"
      <> path
      |> string.replace("/pulls/", "/pull/")
      |> string.replace("/commits/", "/commit/")
  }
}
