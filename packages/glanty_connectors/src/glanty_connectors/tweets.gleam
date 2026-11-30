//// Tweets received as X Web Push notifications, from the JSONL file that
//// `angelic-angel` leaves.
////
//// angelic-angel registers as a browser's push subscriber and POSTs each
//// decrypted notification to a webhook; a small sink appends one JSON object
//// per line to a file. Nothing here talks to X: this only reads that file, so
//// there is no credential and no instance that can go away. Only accounts that
//// the listening account follows with the bell on arrive at all.
////
//// The payload is X's own and undocumented, so it is read tolerantly: the
//// title, body, tag and uri are looked for at the top level and under `data`,
//// and a line that is not JSON, or has neither title nor body, is skipped
//// rather than failing the whole file. The file only grows, so only the last
//// `max_lines` lines are read, and a notification that says when it was sent
//// is dropped once it is older than `max_age`.

import glanty_connectors.{type Observation, Event, Normal, Observation}
import glanty_connectors/web
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const max_lines = 50

const max_age = 86_400

type Push {
  Push(title: String, body: String, id: String, uri: String, sent: Int)
}

/// `handles` narrows to the accounts named (without `@`); empty keeps all.
pub fn observe(
  text: String,
  now: Int,
  handles: List(String),
) -> Result(List(Observation), String) {
  let lines =
    text
    |> string.split("\n")
    |> list.filter(fn(line) { string.trim(line) != "" })
  let recent = list.drop(lines, int.max(0, list.length(lines) - max_lines))
  recent
  |> list.filter_map(fn(line) { push(line) })
  |> list.filter(fresh(_, now))
  |> list.filter(wanted(_, handles))
  |> list.map(observation)
  |> Ok
}

fn push(line: String) -> Result(Push, Nil) {
  let decoder = {
    use title <- either(["title"], ["data", "title"])
    use body <- either(["body"], ["data", "body"])
    use tag <- either(["tag"], ["data", "tag"])
    use uri <- either(["data", "uri"], ["url"])
    use sent <- web.at(["timestamp"], 0, timestamp())
    decode.success(Push(title:, body:, id: tag, uri:, sent:))
  }
  case json.parse(line, decoder) {
    Ok(Push(title: "", body: "", ..)) -> Error(Nil)
    Ok(Push(id: "", uri: "", ..) as p) -> Ok(Push(..p, id: line))
    Ok(Push(id: "", ..) as p) -> Ok(Push(..p, id: p.uri))
    Ok(p) -> Ok(p)
    Error(_) -> Error(Nil)
  }
}

/// The first of two places that holds a non-empty string.
fn either(
  first: List(String),
  second: List(String),
  next: fn(String) -> decode.Decoder(b),
) -> decode.Decoder(b) {
  use a <- web.at(first, "", decode.string)
  use b <- web.at(second, "", decode.string)
  next(case a {
    "" -> b
    _ -> a
  })
}

/// Milliseconds or seconds, as a number or a string; 0 when absent.
fn timestamp() -> decode.Decoder(Int) {
  decode.one_of(decode.int |> decode.map(to_seconds), [
    decode.string
    |> decode.map(fn(text) {
      case int.parse(text) {
        Ok(n) -> to_seconds(n)
        Error(_) -> 0
      }
    }),
  ])
}

/// X sends milliseconds; anything that large cannot be seconds.
fn to_seconds(n: Int) -> Int {
  case n > 100_000_000_000 {
    True -> n / 1000
    False -> n
  }
}

fn fresh(p: Push, now: Int) -> Bool {
  p.sent == 0 || now - p.sent <= max_age
}

fn wanted(p: Push, handles: List(String)) -> Bool {
  case handles {
    [] -> True
    _ -> {
      let haystack = string.lowercase(p.title <> " " <> p.uri)
      list.any(handles, fn(handle) {
        string.contains(
          haystack,
          string.lowercase(string.replace(handle, "@", "")),
        )
      })
    }
  }
}

fn observation(p: Push) -> Observation {
  Observation(
    source: "twitter",
    id: p.id,
    title: web.clip(web.one_line(p.title), 80),
    detail: web.clip(web.one_line(p.body), 280),
    url: absolute(p.uri),
    at: case p.sent {
      0 -> None
      sent -> Some(sent)
    },
    urgency: Normal,
    mode: Event,
  )
}

fn absolute(uri: String) -> String {
  case string.starts_with(uri, "/") {
    True -> "https://x.com" <> uri
    False -> uri
  }
}
