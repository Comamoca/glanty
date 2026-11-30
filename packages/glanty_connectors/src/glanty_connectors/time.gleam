//// Instants as seconds since the Unix epoch, without a clock.
////
//// Connectors need to say "this starts in forty minutes", and the sources
//// speak ISO 8601 in a dozen shapes. The agent is handed `now` by whoever
//// drives it, so nothing here reads a clock, and a test pins any instant.

import gleam/bool
import gleam/int
import gleam/result
import gleam/string

/// Parse `2026-11-12`, `2026-11-12T09:30:00Z`, `...T09:30:00.123+09:00`.
/// A date alone is midnight UTC; a time without an offset is UTC.
pub fn parse(text: String) -> Result(Int, Nil) {
  let text = string.trim(text)
  use year <- result.try(number(text, 0, 4))
  use month <- result.try(number(text, 5, 2))
  use day <- result.try(number(text, 8, 2))
  use <- guard(
    string.slice(text, 4, 1) == "-" && string.slice(text, 7, 1) == "-",
  )
  use <- guard(month >= 1 && month <= 12 && day >= 1 && day <= 31)
  let days = days_from_civil(year, month, day)
  case string.length(text) {
    10 -> Ok(days * 86_400)
    _ -> {
      use hour <- result.try(number(text, 11, 2))
      use minute <- result.try(number(text, 14, 2))
      let second = number(text, 17, 2) |> result.unwrap(0)
      use offset <- result.try(offset_seconds(string.drop_start(text, 19)))
      Ok(days * 86_400 + hour * 3600 + minute * 60 + second - offset)
    }
  }
}

/// Render an instant as `2026-11-12T09:30:00Z`.
pub fn format(instant: Int) -> String {
  let days = floor_div(instant, 86_400)
  let rest = instant - days * 86_400
  let #(year, month, day) = civil_from_days(days)
  pad(year, 4)
  <> "-"
  <> pad(month, 2)
  <> "-"
  <> pad(day, 2)
  <> "T"
  <> pad(rest / 3600, 2)
  <> ":"
  <> pad(rest % 3600 / 60, 2)
  <> ":"
  <> pad(rest % 60, 2)
  <> "Z"
}

/// Whole minutes from `now` to `instant`; negative once it has passed.
pub fn minutes_until(instant: Int, now: Int) -> Int {
  floor_div(instant - now, 60)
}

fn offset_seconds(tail: String) -> Result(Int, Nil) {
  // Skip fractional seconds: ".123" and then the zone.
  let tail = case string.starts_with(tail, ".") {
    True -> string.drop_start(tail, 1) |> drop_digits
    False -> tail
  }
  case tail {
    "" | "Z" | "z" -> Ok(0)
    _ -> {
      let sign = string.slice(tail, 0, 1)
      use hours <- result.try(number(tail, 1, 2))
      let minutes = number(tail, 4, 2) |> result.unwrap(0)
      let seconds = hours * 3600 + minutes * 60
      case sign {
        "+" -> Ok(seconds)
        "-" -> Ok(-seconds)
        _ -> Error(Nil)
      }
    }
  }
}

fn drop_digits(text: String) -> String {
  string.pop_grapheme(text)
  |> result.try(fn(popped) {
    let #(grapheme, rest) = popped
    int.parse(grapheme) |> result.map(fn(_digit) { drop_digits(rest) })
  })
  |> result.unwrap(text)
}

fn number(text: String, from: Int, length: Int) -> Result(Int, Nil) {
  let part = string.slice(text, from, length)
  use <- bool.guard(when: string.length(part) != length, return: Error(Nil))
  int.parse(part)
}

fn guard(ok: Bool, next: fn() -> Result(a, Nil)) -> Result(a, Nil) {
  bool.guard(when: !ok, return: Error(Nil), otherwise: next)
}

fn pad(value: Int, width: Int) -> String {
  string.pad_start(int.to_string(value), width, "0")
}

fn floor_div(a: Int, b: Int) -> Int {
  case a >= 0 || a % b == 0 {
    True -> a / b
    False -> a / b - 1
  }
}

// Howard Hinnant's algorithms; valid for the proleptic Gregorian calendar.
fn days_from_civil(year: Int, month: Int, day: Int) -> Int {
  let adjusted = case month <= 2 {
    True -> year - 1
    False -> year
  }
  let era = floor_div(adjusted, 400)
  let yoe = adjusted - era * 400
  let shifted = case month > 2 {
    True -> month - 3
    False -> month + 9
  }
  let doy = { 153 * shifted + 2 } / 5 + day - 1
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146_097 + doe - 719_468
}

fn civil_from_days(days: Int) -> #(Int, Int, Int) {
  let shifted_days = days + 719_468
  let era = floor_div(shifted_days, 146_097)
  let doe = shifted_days - era * 146_097
  let yoe = { doe - doe / 1460 + doe / 36_524 - doe / 146_096 } / 365
  let doy = doe - { 365 * yoe + yoe / 4 - yoe / 100 }
  let mp = { 5 * doy + 2 } / 153
  let day = doy - { 153 * mp + 2 } / 5 + 1
  let month = case mp < 10 {
    True -> mp + 3
    False -> mp - 9
  }
  let year = yoe + era * 400
  #(
    case month <= 2 {
      True -> year + 1
      False -> year
    },
    month,
    day,
  )
}
