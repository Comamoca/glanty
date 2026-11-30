//// Spotify: what the user listened to.
////
//// This is `Low` by construction — a played track never needs action — and it
//// exists to give the agent taste to work from: "you have played this artist
//// all week, they announced a tour" is something it can only say if it knows.
//// `after` is a cursor that limits the payload; the digest dedupes by
//// `played_at`, so a repeated window is harmless.

import glanty_connectors.{
  type Observation, type Poll, Event, Low, Observation, Poll,
}
import glanty_connectors/time
import glanty_connectors/web
import glanty_llm.{type HttpRequest, type HttpResponse, HttpRequest}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn poll(token: String, after: Option(Int)) -> Poll {
  let cursor = case after {
    Some(seconds) -> [#("after", int.to_string(seconds * 1000))]
    None -> []
  }
  Poll(
    source: "spotify",
    request: web.get(
      "https://api.spotify.com/v1/me/player/recently-played",
      [#("limit", "50"), ..cursor],
      token,
      [],
    ),
    read: fn(response) {
      web.read(response, {
        use items <- decode.field("items", decode.list(recent_play()))
        decode.success(items)
      })
    },
  )
}

fn recent_play() -> decode.Decoder(Observation) {
  use played_at <- decode.field("played_at", decode.string)
  use track_id <- decode.subfield(
    ["track", "id"],
    decode.optional(decode.string),
  )
  use name <- decode.subfield(["track", "name"], decode.string)
  use artists <- decode.subfield(
    ["track", "artists"],
    decode.list({
      use name <- decode.field("name", decode.string)
      decode.success(name)
    }),
  )
  use link <- decode.then(decode.optionally_at(
    ["track", "external_urls", "spotify"],
    "",
    decode.string,
  ))
  decode.success(Observation(
    source: "spotify",
    id: played_at <> "/" <> option.unwrap(track_id, name),
    title: name,
    detail: string.join(artists, ", "),
    url: link,
    at: option.from_result(time.parse(played_at)),
    urgency: Low,
    mode: Event,
  ))
}

// --- Playback ----------------------------------------------------------------
//
// Opt-in, like Nature Remo's `control`: with a `control` object in the
// `spotify` section the model is given tools to look at and steer playback.
// What it may do is held to a fence in code, not by asking it to behave: a
// volume above `max_volume`, or something that is not a Spotify URI, is refused
// before any request is built. Playback control needs a Premium account, and a
// refresh token granted `user-read-playback-state` and
// `user-modify-playback-state` as well as `user-read-recently-played`.

pub type Control {
  Control(
    /// The loudest the model may set, in percent.
    max_volume: Int,
  )
}

pub type Direction {
  Next
  Previous
}

/// A Spotify URI that has been looked at: `kind` is `track`, `album` and so on.
pub type Uri {
  Uri(kind: String, text: String)
}

const kinds = ["track", "album", "playlist", "artist", "episode", "show"]

const base62 = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

/// `spotify:<kind>:<22 characters>`, and the kind must be one of `allowed`.
/// Anything else is refused, so what reaches a request is never free text.
pub fn check_uri(text: String, allowed: List(String)) -> Result(Uri, String) {
  let text = string.trim(text)
  case string.split(text, ":") {
    ["spotify", kind, id] ->
      case
        list.contains(kinds, kind)
        && string.length(id) == 22
        && list.all(string.to_graphemes(id), string.contains(base62, _))
      {
        False -> Error(text <> " is not a Spotify URI")
        True ->
          case list.contains(allowed, kind) {
            True -> Ok(Uri(kind, text))
            False ->
              Error(
                "a "
                <> kind
                <> " is not allowed here, give a "
                <> string.join(allowed, " or ")
                <> " URI",
              )
          }
      }
    _ -> Error(text <> " is not a Spotify URI (spotify:track:<id>)")
  }
}

/// A volume inside what the configuration allows.
pub fn check_volume(control: Control, percent: Int) -> Result(Int, String) {
  case percent >= 0 && percent <= control.max_volume {
    True -> Ok(percent)
    False ->
      Error(
        "volume "
        <> int.to_string(percent)
        <> " is outside the allowed 0-"
        <> int.to_string(control.max_volume),
      )
  }
}

const api = "https://api.spotify.com/v1"

fn send(
  method: String,
  token: String,
  path: String,
  params: List(#(String, String)),
  body: String,
) -> HttpRequest {
  HttpRequest(
    method: method,
    url: web.with_query(api <> path, params),
    headers: [
      #("authorization", "Bearer " <> token),
      #("user-agent", "glanty-connectors"),
      #("content-type", "application/json"),
    ],
    body: body,
  )
}

/// What is playing, and where.
pub fn state(token: String) -> HttpRequest {
  web.get(api <> "/me/player", [], token, [])
}

pub fn search(token: String, query: String, limit: Int) -> HttpRequest {
  web.get(
    api <> "/search",
    [
      #("q", query),
      #("type", "track"),
      #("limit", int.to_string(int.clamp(limit, 1, 10))),
    ],
    token,
    [],
  )
}

/// Resume, or start `uri`. A track or an episode plays by itself; an album, a
/// playlist, an artist or a show is a context to play from the top.
pub fn play(token: String, uri: Option(Uri)) -> HttpRequest {
  let body = case uri {
    None -> ""
    Some(Uri(kind, text)) ->
      case kind {
        "track" | "episode" ->
          json.to_string(
            json.object([#("uris", json.array([text], json.string))]),
          )
        _ -> json.to_string(json.object([#("context_uri", json.string(text))]))
      }
  }
  send("PUT", token, "/me/player/play", [], body)
}

pub fn pause(token: String) -> HttpRequest {
  send("PUT", token, "/me/player/pause", [], "")
}

pub fn skip(token: String, direction: Direction) -> HttpRequest {
  case direction {
    Next -> send("POST", token, "/me/player/next", [], "")
    Previous -> send("POST", token, "/me/player/previous", [], "")
  }
}

pub fn volume(token: String, percent: Int) -> HttpRequest {
  send(
    "PUT",
    token,
    "/me/player/volume",
    [#("volume_percent", int.to_string(percent))],
    "",
  )
}

pub fn queue(token: String, uri: Uri) -> HttpRequest {
  send("POST", token, "/me/player/queue", [#("uri", uri.text)], "")
}

/// The answer to a command. Spotify says nothing on success (204), so what the
/// model is told is `done`; a refusal is explained, because the usual causes
/// (no open device, no Premium, a token without the scope) are things the user
/// can fix and the model can say so.
pub fn read_done(
  response: HttpResponse,
  done: String,
) -> Result(String, String) {
  case response.status {
    status if status >= 200 && status < 300 -> Ok(done)
    401 -> Error("Spotify rejected the access token (401)")
    403 ->
      Error(
        "Spotify refused (403): playback control needs Premium and a token granted user-modify-playback-state. "
        <> web.clip(web.one_line(response.body), 200),
      )
    404 ->
      Error(
        "no active Spotify device: open Spotify on a phone or computer and play something there once. "
        <> web.clip(web.one_line(response.body), 200),
      )
    429 -> Error("Spotify rate limited the request (429)")
    status ->
      Error(
        "Spotify answered "
        <> int.to_string(status)
        <> ": "
        <> web.clip(web.one_line(response.body), 200),
      )
  }
}

/// What `state` answered, as a few lines for the model.
pub fn read_state(response: HttpResponse) -> Result(String, String) {
  case response.status {
    204 ->
      Ok(
        "no active device: nothing is playing. Spotify has to be open on a device.",
      )
    status if status >= 200 && status < 300 ->
      web.read(response, {
        use playing <- decode.optional_field("is_playing", False, decode.bool)
        use device <- decode.optional_field(
          "device",
          None,
          decode.optional(device()),
        )
        use item <- decode.optional_field(
          "item",
          None,
          decode.optional(track_line()),
        )
        decode.success(string.join(
          [
            case playing {
              True -> "playing: "
              False -> "paused: "
            }
              <> option.unwrap(item, "(nothing loaded)"),
            "device: " <> option.unwrap(device, "(unknown)"),
          ],
          "\n",
        ))
      })
    _ -> read_done(response, "")
  }
}

fn device() -> decode.Decoder(String) {
  use name <- decode.field("name", decode.string)
  use kind <- decode.optional_field("type", "", decode.string)
  use volume <- decode.optional_field(
    "volume_percent",
    None,
    decode.optional(decode.int),
  )
  decode.success(
    name
    <> case kind {
      "" -> ""
      kind -> " (" <> kind <> ")"
    }
    <> case volume {
      Some(percent) -> ", volume " <> int.to_string(percent) <> "%"
      None -> ""
    },
  )
}

fn track_line() -> decode.Decoder(String) {
  use name <- decode.field("name", decode.string)
  use uri <- decode.optional_field("uri", "", decode.string)
  use artists <- decode.optional_field(
    "artists",
    [],
    decode.list({
      use name <- decode.field("name", decode.string)
      decode.success(name)
    }),
  )
  decode.success(
    name
    <> case artists {
      [] -> ""
      artists -> " — " <> string.join(artists, ", ")
    }
    <> case uri {
      "" -> ""
      uri -> " <" <> uri <> ">"
    },
  )
}

/// What `search` answered: one line per track, with the URI to play it by.
pub fn read_search(response: HttpResponse) -> Result(String, String) {
  use lines <- result.try(
    web.read(response, {
      use items <- decode.subfield(
        ["tracks", "items"],
        decode.list(track_line()),
      )
      decode.success(items)
    }),
  )
  case lines {
    [] -> Ok("no tracks found")
    lines -> Ok(string.join(list.map(lines, fn(line) { "- " <> line }), "\n"))
  }
}
