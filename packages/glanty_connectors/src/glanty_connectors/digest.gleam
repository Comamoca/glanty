//// From a pile of observations to one decision: wake the model, or stay quiet.
////
//// Polling costs next to nothing and a model call does not, so the question
//// "is there anything to tell the user?" is answered here, in plain code,
//// before any model is involved. Most polls end at `Hold`, and that is the
//// intended outcome: an agent that speaks on every tick teaches its user to
//// ignore it.
////
//// Three things decide it:
////
//// - freshness: an `Event` already shown is dropped (`Seen`)
//// - urgency: in quiet hours only `High` gets through
//// - volume: the briefing is cut to a budget, `High` first

import glanty_connectors.{
  type Mode, type Observation, type Urgency, Event, High, Low, Normal, State,
}
import glanty_connectors/time
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/string

/// The ids of `Event`s already shown, with when. Kept per source so two
/// connectors may reuse an id.
pub type Seen =
  Dict(String, Int)

pub fn new_seen() -> Seen {
  dict.new()
}

fn key(observation: Observation) -> String {
  observation.source <> ":" <> observation.id
}

/// Drop the events that were already shown. States always stay.
pub fn fresh(observations: List(Observation), seen: Seen) -> List(Observation) {
  list.filter(observations, fn(o) {
    case o.mode {
      State -> True
      Event -> !dict.has_key(seen, key(o))
    }
  })
}

/// Remember the events that were shown, and forget those older than `keep`
/// seconds so the file does not grow for ever. Forgetting is safe because a
/// source stops returning an old event long before then.
pub fn remember(
  seen: Seen,
  shown: List(Observation),
  now: Int,
  keep: Int,
) -> Seen {
  list.fold(shown, seen, fn(seen, o) {
    case o.mode {
      Event -> dict.insert(seen, key(o), now)
      State -> seen
    }
  })
  |> dict.filter(fn(_, at) { now - at < keep })
}

/// When the user does not want to be spoken to, as hours of the local day.
/// `start > end` wraps midnight: 23 to 7 is the night.
pub type Quiet {
  Quiet(start_hour: Int, end_hour: Int, utc_offset_minutes: Int)
  NeverQuiet
}

pub fn is_quiet(quiet: Quiet, now: Int) -> Bool {
  case quiet {
    NeverQuiet -> False
    Quiet(start, end, offset) -> {
      let local = now + offset * 60
      let hour = { local % 86_400 + 86_400 } % 86_400 / 3600
      case start <= end {
        True -> hour >= start && hour < end
        False -> hour >= start || hour < end
      }
    }
  }
}

pub type Decision {
  /// Something is worth the model's time. The list is ranked and complete;
  /// `render` applies the budget.
  Wake(List(Observation))
  /// Nothing to say, and why, for the log.
  Hold(reason: String)
}

/// Decide. `observations` should already be `fresh`.
///
/// A `State` alone never wakes the model unless it is `High`: "your calendar
/// has a meeting at 15:00" is context for a message, not a reason to send one.
/// It rides along whenever something else wakes the model.
pub fn decide(
  observations: List(Observation),
  quiet: Quiet,
  now: Int,
) -> Decision {
  let ranked = rank(observations)
  let triggers =
    list.filter(ranked, fn(o) {
      case o.mode, o.urgency {
        _, High -> True
        Event, _ -> !is_quiet(quiet, now)
        State, _ -> False
      }
    })
  case triggers, ranked {
    [], [] -> Hold("nothing observed")
    [], _ ->
      case is_quiet(quiet, now) {
        True -> Hold("quiet hours and nothing urgent")
        False -> Hold("only background state, nothing new")
      }
    _, _ ->
      case is_quiet(quiet, now) {
        // At night the briefing is the urgent items only; the rest waits and,
        // being unseen, is still there in the morning.
        True -> Wake(list.filter(ranked, fn(o) { o.urgency == High }))
        False -> Wake(ranked)
      }
  }
}

/// `High` first, then the soonest, then source and id so the order is stable.
pub fn rank(observations: List(Observation)) -> List(Observation) {
  list.sort(observations, fn(a, b) {
    case int.compare(urgency(b), urgency(a)) {
      order.Eq ->
        case int.compare(at_or_max(a), at_or_max(b)) {
          order.Eq -> string.compare(key(a), key(b))
          other -> other
        }
      other -> other
    }
  })
}

fn urgency(o: Observation) -> Int {
  glanty_connectors.urgency_rank(o.urgency)
}

fn at_or_max(o: Observation) -> Int {
  option.unwrap(o.at, 9_999_999_999_999)
}

/// The briefing the model reads: ranked, grouped by nothing, cut to `budget`
/// characters. A cut says how much was left out, so the model knows there was
/// more instead of assuming there was none.
pub fn render(
  observations: List(Observation),
  now: Int,
  budget: Int,
) -> String {
  let #(kept, left) = fit(observations, now, budget)
  let text =
    list.map(kept, fn(o) { line(o, now) })
    |> string.join("\n")
  case left {
    0 -> text
    _ ->
      text
      <> "\n... and "
      <> int.to_string(left)
      <> " more not shown (they come back on a later tick)"
  }
}

/// The observations whose lines fit in `budget` characters, in order, and how
/// many were left out. The first one is always kept, however long.
///
/// The watcher remembers only what was kept: an event cut from the briefing
/// was never shown, so it stays unseen and comes back on a later tick instead
/// of being swallowed by the cut.
pub fn fit(
  observations: List(Observation),
  now: Int,
  budget: Int,
) -> #(List(Observation), Int) {
  take_within(observations, now, budget, [], 0, list.length(observations))
}

fn take_within(
  observations: List(Observation),
  now: Int,
  budget: Int,
  taken: List(Observation),
  used: Int,
  total: Int,
) -> #(List(Observation), Int) {
  case observations {
    [] -> #(list.reverse(taken), 0)
    [first, ..rest] -> {
      let cost = string.length(line(first, now)) + 1
      case used + cost > budget && taken != [] {
        True -> #(list.reverse(taken), total - list.length(taken))
        False ->
          take_within(rest, now, budget, [first, ..taken], used + cost, total)
      }
    }
  }
}

fn line(o: Observation, now: Int) -> String {
  let mark = case o.urgency {
    High -> "[!] "
    Normal -> "- "
    Low -> "· "
  }
  let when = case o.at {
    Some(at) -> " (" <> relative(at, now) <> ")"
    None -> ""
  }
  let detail = case string.trim(o.detail) {
    "" -> ""
    text -> " — " <> text
  }
  let url = case o.url {
    "" -> ""
    link -> " <" <> link <> ">"
  }
  mark <> "[" <> o.source <> "] " <> o.title <> when <> detail <> url
}

fn relative(at: Int, now: Int) -> String {
  let minutes = time.minutes_until(at, now)
  case minutes {
    m if m >= 0 && m < 90 -> "in " <> int.to_string(m) <> " min"
    m if m >= 90 && m < 2880 -> "in " <> int.to_string(m / 60) <> " h"
    m if m < 0 && m > -90 -> int.to_string(-m) <> " min ago"
    m if m <= -90 && m > -2880 -> int.to_string(-m / 60) <> " h ago"
    _ -> time.format(at)
  }
}

/// The prompt a woken agent runs. It says what the agent is for — acting ahead
/// of the user, not narrating — and gives it a way to say it has nothing to do.
pub fn brief(observations: List(Observation), now: Int, budget: Int) -> String {
  "You are watching the user's accounts on their behalf. The time is "
  <> time.format(now)
  <> ". Below is what changed or matters now ([!] is urgent).

"
  <> render(observations, now, budget)
  <> "

Decide for yourself what, if anything, the user would want done before they ask. Do that work with your tools — draft, look up, prepare — but do not change anything outside the workspace, spend money, or send messages to other people; propose those instead. The one exception is a device tool you were given (such as Nature Remo): use it only when the briefing clearly calls for it, and say what you did. Then reply with a short report: what you noticed, what you did, and what needs the user's decision. This is a periodic check, and every message interrupts the user. Report only a significant change: something new that is urgent, needs their decision, or that you finished for them. Routine, minor or unchanged state, small talk, and \"nothing much happened\" are not worth a message. When in doubt, reply with exactly NOTHING."
}

/// Whether an answer is the agent saying there is nothing to report.
pub fn is_nothing(answer: String) -> Bool {
  string.trim(answer) == "NOTHING"
}

// --- Persistence ------------------------------------------------------------

pub fn encode_seen(seen: Seen) -> String {
  dict.to_list(seen)
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> list.map(fn(entry) { #(entry.0, json.int(entry.1)) })
  |> json.object
  |> json.to_string
}

/// An unreadable file is an empty memory, not an error: the worst outcome is
/// that an event is shown twice, which beats an agent that cannot start.
pub fn decode_seen(text: String) -> Seen {
  json.parse(text, decode.dict(decode.string, decode.int))
  |> result.unwrap(dict.new())
}

/// Used by tests and callers that want the mode name.
pub fn mode_name(mode: Mode) -> String {
  case mode {
    Event -> "event"
    State -> "state"
  }
}

/// The name of an urgency, for logs.
pub fn urgency_name(urgency: Urgency) -> String {
  case urgency {
    High -> "high"
    Normal -> "normal"
    Low -> "low"
  }
}
