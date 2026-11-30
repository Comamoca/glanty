//// What the connectors saw last, kept where the agent can look it up.
////
//// The watcher polls every few minutes whether or not it wakes the model. Each
//// poll is written here, so a model that needs to know "what is on the calendar
//// now" or "what is playing" reads a file instead of calling a service, and the
//// answer is as fresh as the last tick. The age travels with the data: a
//// reading is only useful if the model can tell how old it is.
////
//// A source that fails keeps its last good observations, marked with the error
//// and its old time. Dropping them would turn "Twitter is down" into "nobody
//// tweeted", which is a different thing to tell the user.
////
//// Pure: the file's text goes in and out of `encode` and `decode`, and `now` is
//// passed in.

import glanty_connectors.{
  type Mode, type Observation, type Urgency, Event, High, Low, Normal,
  Observation, State,
}
import glanty_connectors/digest
import glanty_connectors/tick.{type Collected}
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Entry {
  Entry(
    /// When `observations` were read, in seconds since the epoch.
    fetched_at: Int,
    observations: List(Observation),
    /// Why the latest attempt failed. Present means the data is older than it
    /// looks: it is from `fetched_at`, not from the latest tick.
    error: Option(String),
  )
}

pub type Snapshot =
  Dict(String, Entry)

pub fn new() -> Snapshot {
  dict.new()
}

/// Fold one tick into the snapshot. A source the tick did not try (a token was
/// missing, say) is left exactly as it was.
pub fn merge(old: Snapshot, collected: Collected, now: Int) -> Snapshot {
  list.fold(collected.attempted, old, fn(snapshot, source) {
    case list.contains(collected.failed, source) {
      True -> {
        let reason = problem(collected.problems, source)
        let entry = case dict.get(snapshot, source) {
          Ok(previous) -> Entry(..previous, error: Some(reason))
          Error(_) ->
            Entry(fetched_at: now, observations: [], error: Some(reason))
        }
        dict.insert(snapshot, source, entry)
      }
      False ->
        dict.insert(
          snapshot,
          source,
          Entry(
            fetched_at: now,
            observations: list.filter(collected.observations, fn(o) {
              o.source == source
            }),
            error: None,
          ),
        )
    }
  })
}

fn problem(problems: List(String), source: String) -> String {
  list.find(problems, string.starts_with(_, source <> ":"))
  |> result.unwrap(source <> ": failed")
}

/// A reading older than this is called stale even with no error: the watcher
/// has stopped, or is running much less often than it should.
pub const stale_after_seconds = 900

/// The snapshot as the model reads it. `only` narrows it to one source.
pub fn render(
  snapshot: Snapshot,
  only: Option(String),
  now: Int,
  budget: Int,
) -> String {
  let sources =
    dict.keys(snapshot)
    |> list.sort(string.compare)
    |> list.filter(fn(source) {
      case only {
        Some(wanted) -> wanted == source
        None -> True
      }
    })
  case sources {
    [] ->
      case only {
        Some(wanted) ->
          "nothing has been recorded for "
          <> wanted
          <> ". It is not configured, or the watcher has not polled it yet."
        None ->
          "nothing has been recorded yet. The watcher has not run, or no source is configured."
      }
    _ -> {
      let share = int.max(800, budget / list.length(sources))
      list.map(sources, fn(source) {
        let assert Ok(entry) = dict.get(snapshot, source)
        heading(source, entry, now) <> "\n" <> body(entry, now, share)
      })
      |> string.join("\n\n")
    }
  }
}

fn heading(source: String, entry: Entry, now: Int) -> String {
  let age = int.max(0, now - entry.fetched_at)
  let base = "## " <> source <> " — read " <> ago(age)
  case entry.error {
    Some(reason) ->
      base <> " [STALE: the latest attempt failed — " <> reason <> "]"
    None ->
      case age > stale_after_seconds {
        True -> base <> " [STALE: the watcher has not polled since]"
        False -> base
      }
  }
}

fn body(entry: Entry, now: Int, budget: Int) -> String {
  case entry.observations {
    [] -> "(nothing)"
    observations -> digest.render(digest.rank(observations), now, budget)
  }
}

fn ago(seconds: Int) -> String {
  case seconds {
    s if s < 60 -> "just now"
    s if s < 5400 -> int.to_string(s / 60) <> " min ago"
    s -> int.to_string(s / 3600) <> " h ago"
  }
}

// --- Persistence -------------------------------------------------------------

pub fn encode(snapshot: Snapshot) -> String {
  dict.to_list(snapshot)
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> list.map(fn(pair) {
    let #(source, entry) = pair
    #(
      source,
      json.object([
        #("fetched_at", json.int(entry.fetched_at)),
        #("error", json.nullable(entry.error, json.string)),
        #("observations", json.array(entry.observations, observation_json)),
      ]),
    )
  })
  |> json.object
  |> json.to_string
}

fn observation_json(o: Observation) -> json.Json {
  json.object([
    #("id", json.string(o.id)),
    #("title", json.string(o.title)),
    #("detail", json.string(o.detail)),
    #("url", json.string(o.url)),
    #("at", json.nullable(o.at, json.int)),
    #("urgency", json.string(digest.urgency_name(o.urgency))),
    #("mode", json.string(digest.mode_name(o.mode))),
  ])
}

/// An unreadable file is an empty snapshot: the next tick writes a good one,
/// and until then the model is told nothing has been recorded.
pub fn decode(text: String) -> Snapshot {
  json.parse(text, decode.dict(decode.string, entry()))
  |> result.unwrap(dict.new())
  |> dict.map_values(fn(source, entry) {
    Entry(
      ..entry,
      observations: list.map(entry.observations, fn(o) {
        Observation(..o, source: source)
      }),
    )
  })
}

fn entry() -> decode.Decoder(Entry) {
  use fetched_at <- decode.field("fetched_at", decode.int)
  use error <- decode.optional_field(
    "error",
    None,
    decode.optional(decode.string),
  )
  use observations <- decode.field("observations", decode.list(observation()))
  decode.success(Entry(fetched_at, observations, error))
}

fn observation() -> decode.Decoder(Observation) {
  use id <- decode.field("id", decode.string)
  use title <- decode.field("title", decode.string)
  use detail <- decode.field("detail", decode.string)
  use url <- decode.field("url", decode.string)
  use at <- decode.optional_field("at", None, decode.optional(decode.int))
  use urgency <- decode.field("urgency", decode.string)
  use mode <- decode.field("mode", decode.string)
  decode.success(Observation(
    source: "",
    id: id,
    title: title,
    detail: detail,
    url: url,
    at: at,
    urgency: urgency_of(urgency),
    mode: mode_of(mode),
  ))
}

fn urgency_of(name: String) -> Urgency {
  case name {
    "high" -> High
    "low" -> Low
    _ -> Normal
  }
}

fn mode_of(name: String) -> Mode {
  case name {
    "event" -> Event
    _ -> State
  }
}
