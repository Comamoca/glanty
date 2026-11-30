//// A periodic nudge into the main conversation, in the manner of OpenClaw's
//// heartbeat.
////
//// `schedule` and `watch` already wake the agent on a timer, but each in a
//// conversation of its own, so the agent wakes up without knowing what was
//// said today. A heartbeat is a message put into the conversation the user
//// actually talks in, so the agent looks at its checklist with that context in
//// hand.
////
//// The message is made up, not typed: `serve` hands it to `dispatch` with the
//// `Heartbeat` origin, which is what keeps it out of sight. It shows no typing
//// indicator, announces no tool, and when the model answers only with the
//// acknowledgement token (`HEARTBEAT_OK`) nothing is sent and nothing is kept,
//// so a quiet day does not fill the history with check-ins.
////
//// Everything that decides — when a beat is due, whether the active hours
//// allow it, whether the checklist is empty, whether an answer is only an
//// acknowledgement — is a pure function here. Reading the clock and the file is
//// left to `incoming`, `now` and `minutes`.

import glanty_agent/frontend.{type Incoming}
import glanty_llm/host
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

/// What the model answers when there is nothing to tell the user.
pub const default_ack = "HEARTBEAT_OK"

/// Where the checklist is read from, relative to the working directory.
pub const default_file = "HEARTBEAT.md"

/// How much an answer may say besides the token and still count as nothing.
/// A model often adds a word or two ("HEARTBEAT_OK, all quiet"), and that is
/// not worth a message.
pub const default_ack_max = 300

/// How soon to look again when a beat could not go out — the conversation was
/// busy, or the active hours had not begun.
pub const recheck = 60_000

pub type Config {
  Config(
    /// Milliseconds between beats.
    every: Int,
    /// The local time span, in minutes after midnight, in which beats go out:
    /// `[start, end)`. A span whose end is before its start runs past
    /// midnight. `None` is all day.
    active: Option(#(Int, Int)),
    /// The conversation the beat is put into: a chat id.
    target: String,
    file: String,
    ack: String,
    ack_max: Int,
  )
}

/// Read the heartbeat from the environment.
///
///   GLANTY_HEARTBEAT          interval: `30m`, `1h`, `90s`. Unset disables it
///   GLANTY_HEARTBEAT_ACTIVE   `08:00-23:30`. Unset is all day
///   GLANTY_HEARTBEAT_FILE     default `HEARTBEAT.md`
///   GLANTY_HEARTBEAT_TARGET   chat id; `fallback` when unset
///   GLANTY_HEARTBEAT_ACK_MAX  default 300
///
/// `Ok(None)` is a heartbeat that is switched off, which is the usual case. A
/// value that is set but cannot be read is an error, so a typo does not
/// silently leave it off.
pub fn from_environment(
  fallback: Option(String),
) -> Result(Option(Config), String) {
  case string.trim(host.getenv("GLANTY_HEARTBEAT")) {
    "" -> Ok(None)
    given -> {
      use every <- result.try(
        interval(given)
        |> result.replace_error(
          "GLANTY_HEARTBEAT must be an interval such as 30m, 1h or 90s, not "
          <> given,
        ),
      )
      use active <- result.try(
        case string.trim(host.getenv("GLANTY_HEARTBEAT_ACTIVE")) {
          "" -> Ok(None)
          span ->
            window(span)
            |> result.map(Some)
            |> result.replace_error(
              "GLANTY_HEARTBEAT_ACTIVE must look like 08:00-23:30, not " <> span,
            )
        },
      )
      use target <- result.try(
        case string.trim(host.getenv("GLANTY_HEARTBEAT_TARGET")), fallback {
          "", Some(chat) -> Ok(chat)
          "", None ->
            Error(
              "GLANTY_HEARTBEAT is set but there is no chat to send it to; set GLANTY_HEARTBEAT_TARGET",
            )
          chat, _ -> Ok(chat)
        },
      )
      Ok(
        Some(
          Config(
            every: every,
            active: active,
            target: target,
            file: case string.trim(host.getenv("GLANTY_HEARTBEAT_FILE")) {
              "" -> default_file
              path -> path
            },
            ack: default_ack,
            ack_max: case int.parse(host.getenv("GLANTY_HEARTBEAT_ACK_MAX")) {
              Ok(limit) if limit >= 0 -> limit
              _ -> default_ack_max
            },
          ),
        ),
      )
    }
  }
}

/// An interval as milliseconds: `30m`, `1h`, `90s`, or bare minutes. Anything
/// under a minute is refused: a heartbeat that fast is a mistake and a bill.
pub fn interval(text: String) -> Result(Int, Nil) {
  let text = string.lowercase(string.trim(text))
  let #(digits, unit) = case string.last(text) {
    Ok("h") -> #(string.drop_end(text, 1), 3_600_000)
    Ok("m") -> #(string.drop_end(text, 1), 60_000)
    Ok("s") -> #(string.drop_end(text, 1), 1000)
    _ -> #(text, 60_000)
  }
  case int.parse(string.trim(digits)) {
    Ok(count) if count * unit >= 60_000 -> Ok(count * unit)
    _ -> Error(Nil)
  }
}

/// A span of the day, `HH:MM-HH:MM`, as minutes after midnight.
pub fn window(text: String) -> Result(#(Int, Int), Nil) {
  use #(from, to) <- result.try(string.split_once(string.trim(text), "-"))
  use from <- result.try(clock(from))
  use to <- result.try(clock(to))
  case from == to {
    True -> Error(Nil)
    False -> Ok(#(from, to))
  }
}

fn clock(text: String) -> Result(Int, Nil) {
  use #(hours, minutes) <- result.try(string.split_once(string.trim(text), ":"))
  use hours <- result.try(int.parse(hours))
  use minutes <- result.try(int.parse(minutes))
  case hours >= 0 && hours <= 24 && minutes >= 0 && minutes < 60 {
    True -> Ok(int.min(hours * 60 + minutes, 1440))
    False -> Error(Nil)
  }
}

/// Whether `minutes` after midnight falls inside the active hours.
pub fn within(active: Option(#(Int, Int)), minutes: Int) -> Bool {
  case active {
    None -> True
    Some(#(from, to)) if from < to -> minutes >= from && minutes < to
    // Past midnight: 22:00-06:00 is from ten until the end of the day, and
    // from the start of the day until six.
    Some(#(from, to)) -> minutes >= from || minutes < to
  }
}

/// What the serving loop should do about the heartbeat on this pass.
pub type Plan {
  /// Nothing yet; look again at `due`.
  Idle(due: Int)
  /// Put a beat into the conversation now; the one after it is at `due`.
  Beat(due: Int)
}

/// Decide whether a beat goes out now.
///
/// `busy` is whether a turn of the target conversation is running. A beat in
/// the middle of one would be answered from a history that is about to change,
/// so it waits a minute instead, and so does a beat outside the active hours:
/// it goes out shortly after they begin rather than one whole interval later.
pub fn plan(
  config: Config,
  now now: Int,
  due due: Int,
  minutes minutes: Int,
  busy busy: Bool,
) -> Plan {
  case now < due, within(config.active, minutes), busy {
    True, _, _ -> Idle(due)
    False, False, _ | False, True, True -> Idle(now + recheck)
    False, True, False -> Beat(now + config.every)
  }
}

/// The checklist, or `Error(Nil)` when there is nothing in it to check.
///
/// A file with only blank lines and headings is a template nobody filled in,
/// and asking a model about it costs a call to hear `HEARTBEAT_OK`.
pub fn checklist(contents: String) -> Result(String, Nil) {
  let meaningful =
    string.split(contents, "\n")
    |> list.any(fn(line) {
      let line = string.trim(line)
      line != "" && !string.starts_with(line, "#")
    })
  case meaningful {
    True -> Ok(string.trim(contents))
    False -> Error(Nil)
  }
}

/// What the model is told on a beat.
pub fn prompt(config: Config, stamp: String, checklist: String) -> String {
  "[Heartbeat "
  <> stamp
  <> "]\n"
  <> "This is a scheduled check, not something the user said. Go through the checklist below. If there is something the user should hear now, tell them briefly, in your usual voice. If there is nothing, answer with "
  <> config.ack
  <> " and nothing else.\n---\n"
  <> checklist
}

/// The sender of every beat.
pub const sender =
  frontend.Sender(
    id: "heartbeat",
    name: "heartbeat",
    origin: frontend.Heartbeat,
  )

/// The beat as an input to the conversation, given the checklist and the time.
pub fn beat(config: Config, stamp: String, checklist: String) -> Incoming {
  frontend.Incoming(
    conversation: frontend.conversation(id: config.target, label: "heartbeat"),
    body: frontend.Say(prompt(config, stamp, checklist)),
    sender: sender,
    audience: frontend.Direct,
  )
}

/// Why a beat that was due did not go out.
pub type Skip {
  /// There is no checklist file, or nothing in it.
  Empty
  /// The checklist could not be read.
  Unreadable(reason: String)
}

/// Read the checklist and build the beat. The file is read every time, so
/// editing it takes effect at the next beat without a restart.
pub fn incoming(config: Config) -> Result(Incoming, Skip) {
  case simplifile.read(config.file) {
    Error(simplifile.Enoent) -> Error(Empty)
    Error(error) -> Error(Unreadable(simplifile.describe_error(error)))
    Ok(contents) ->
      checklist(contents)
      |> result.replace_error(Empty)
      |> result.map(beat(config, stamp(), _))
  }
}

/// Whether an answer says only that there is nothing to say.
///
/// The token may open or close the answer, wrapped in markdown or quotes; what
/// is left besides it must be short. An empty answer is nothing to say too.
pub fn is_ack(config: Config, answer: String) -> Bool {
  let bare = unwrap(string.trim(answer))
  case
    bare == "",
    string.starts_with(bare, config.ack),
    string.ends_with(bare, config.ack)
  {
    True, _, _ -> True
    _, True, _ ->
      rest_is_short(config, string.drop_start(bare, string.length(config.ack)))
    _, _, True ->
      rest_is_short(config, string.drop_end(bare, string.length(config.ack)))
    _, False, False -> False
  }
}

fn rest_is_short(config: Config, rest: String) -> Bool {
  string.length(string.trim(rest)) <= config.ack_max
}

/// Marks a model puts around a token: emphasis, code, quotes, a full stop.
const wrapping = ["*", "_", "`", "\"", "'", ".", "。", "「", "」", "!", "！"]

fn unwrap(text: String) -> String {
  let stripped =
    list.fold(wrapping, text, fn(text, mark) {
      let text = case string.starts_with(text, mark) {
        True -> string.drop_start(text, string.length(mark))
        False -> text
      }
      case string.ends_with(text, mark) {
        True -> string.drop_end(text, string.length(mark))
        False -> text
      }
    })
    |> string.trim
  case stripped == text {
    True -> text
    False -> unwrap(stripped)
  }
}

/// Milliseconds since the epoch.
@external(erlang, "glanty_agent_ffi", "wall_ms")
@external(javascript, "./ffi.mjs", "wallMs")
pub fn now() -> Int

/// Minutes since local midnight.
@external(erlang, "glanty_agent_ffi", "local_minutes")
@external(javascript, "./ffi.mjs", "localMinutes")
pub fn minutes() -> Int

/// The local date and time as `YYYY-MM-DD HH:MM`.
@external(erlang, "glanty_agent_ffi", "local_stamp")
@external(javascript, "./ffi.mjs", "localStamp")
pub fn stamp() -> String
