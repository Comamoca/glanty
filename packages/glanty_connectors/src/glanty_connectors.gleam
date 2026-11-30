//// What a connector hands the agent, and the one seam they all share.
////
//// A connector never performs IO. It builds a `Poll` — the request to send and
//// the function that reads the answer — and `run` joins the two with whatever
//// transport the caller has. That keeps the whole protocol of each service
//// testable from a string, on both targets, and keeps the credentials out of
//// everything except the request headers.
////
//// What comes back is a list of `Observation`s: one thing that happened or one
//// thing that is true right now, already reduced to the words the model needs.
//// The services disagree on everything, so the reducing happens here, where it
//// is cheap, rather than in the context window, where it is not.

import glanty_llm.{type HttpRequest, type HttpResponse}
import gleam/int
import gleam/option.{type Option}
import gleam/result

/// How much the user would mind not hearing about it. Connectors judge this
/// from what they can see (an event in forty minutes, a review request); the
/// model never has to guess it from raw JSON.
pub type Urgency {
  Low
  Normal
  High
}

/// Whether an observation is something that happened or something that is so.
///
/// An `Event` (a new tweet, a track played, a notification) is worth mentioning
/// once, so it is remembered after it was shown. A `State` (the calendar for
/// today, a task that is overdue, the room is 31°C) is true until it stops
/// being true, so it is shown every time it matters and never remembered.
pub type Mode {
  Event
  State
}

pub type Observation {
  Observation(
    /// Which connector saw it: "github", "calendar", ...
    source: String,
    /// Stable within its source. For an `Event` it is the key it is deduplicated
    /// by, so it must not change between polls.
    id: String,
    title: String,
    detail: String,
    url: String,
    /// When it happened or starts, as seconds since the epoch, if it has a time.
    at: Option(Int),
    urgency: Urgency,
    mode: Mode,
  )
}

pub type Error {
  /// The credential was refused (HTTP 401 or 403). Retrying will not help.
  Unauthorized(source: String)
  /// The service asked to be left alone for a while (HTTP 429).
  RateLimited(source: String)
  /// Any other non-success status.
  Rejected(source: String, status: Int)
  /// The transport failed before a response arrived.
  Unreachable(source: String, reason: String)
  /// A response arrived but was not the shape the service documents.
  Malformed(source: String, reason: String)
}

/// A request and the reading of its answer.
pub type Poll {
  Poll(
    source: String,
    request: HttpRequest,
    read: fn(HttpResponse) -> Result(List(Observation), String),
  )
}

/// Send a poll with `send` and read the answer. `send` is the only impure
/// thing, so a test passes a function returning a canned response.
pub fn run(
  poll: Poll,
  send: fn(HttpRequest) -> Result(HttpResponse, String),
) -> Result(List(Observation), Error) {
  use response <- result.try(
    send(poll.request)
    |> result.map_error(fn(reason) { Unreachable(poll.source, reason) }),
  )
  case response.status {
    status if status >= 200 && status < 300 ->
      poll.read(response)
      |> result.map_error(fn(reason) { Malformed(poll.source, reason) })
    401 | 403 -> Error(Unauthorized(poll.source))
    429 -> Error(RateLimited(poll.source))
    status -> Error(Rejected(poll.source, status))
  }
}

/// One line saying what went wrong, for a log or the briefing.
pub fn describe(error: Error) -> String {
  case error {
    Unauthorized(source) -> source <> ": credential refused (401/403)"
    RateLimited(source) -> source <> ": rate limited (429)"
    Rejected(source, status) ->
      source <> ": unexpected status " <> int.to_string(status)
    Unreachable(source, reason) -> source <> ": unreachable: " <> reason
    Malformed(source, reason) -> source <> ": unreadable response: " <> reason
  }
}

/// Order for sorting: `High` first.
pub fn urgency_rank(urgency: Urgency) -> Int {
  case urgency {
    High -> 2
    Normal -> 1
    Low -> 0
  }
}

/// Something to fetch. Most services are a request; Money Forward has no API
/// for individuals and is read from a file the user exports, so a job may also
/// be a path and the reading of its text.
pub type Job {
  Fetch(Poll)
  ReadFile(
    source: String,
    path: String,
    read: fn(String) -> Result(List(Observation), String),
  )
}

/// Which source a job belongs to, for error messages.
pub fn job_source(job: Job) -> String {
  case job {
    Fetch(poll) -> poll.source
    ReadFile(source, ..) -> source
  }
}

/// The source an error is about.
pub fn error_source(error: Error) -> String {
  case error {
    Unauthorized(source) -> source
    RateLimited(source) -> source
    Rejected(source, _) -> source
    Unreachable(source, _) -> source
    Malformed(source, _) -> source
  }
}
