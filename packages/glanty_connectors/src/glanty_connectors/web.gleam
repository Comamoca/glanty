//// The few things every connector does to build a request or read a body.

import glanty_llm.{type HttpRequest, type HttpResponse, HttpRequest}
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import gleam/uri

/// A GET with a bearer token. Every service here takes one.
pub fn get(
  url: String,
  params: List(#(String, String)),
  token: String,
  extra: List(#(String, String)),
) -> HttpRequest {
  HttpRequest(
    method: "GET",
    url: with_query(url, params),
    headers: [
      #("authorization", "Bearer " <> token),
      #("user-agent", "glanty-connectors"),
      ..extra
    ],
    body: "",
  )
}

pub fn with_query(url: String, params: List(#(String, String))) -> String {
  case params {
    [] -> url
    _ -> url <> "?" <> uri.query_to_string(params)
  }
}

/// Decode a response body, with the decode error flattened to text: a poll
/// reports `String` and `run` attaches the source.
pub fn read(
  response: HttpResponse,
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  json.parse(response.body, decoder)
  |> result.map_error(fn(error) { string.inspect(error) })
}

/// Cut text to `limit` characters, marking the cut.
pub fn clip(text: String, limit: Int) -> String {
  use <- bool.guard(when: string.length(text) <= limit, return: text)
  string.slice(text, 0, limit) <> "…"
}

/// Collapse every run of whitespace, so a note with newlines fits a line.
pub fn one_line(text: String) -> String {
  string.split(text, "\n")
  |> list.flat_map(string.split(_, " "))
  |> list.filter(fn(word) { string.trim(word) != "" })
  |> string.join(" ")
}

/// `decode.optionally_at` in the shape `use` wants.
pub fn at(
  path: List(String),
  default: a,
  decoder: decode.Decoder(a),
  next: fn(a) -> decode.Decoder(b),
) -> decode.Decoder(b) {
  decode.then(decode.optionally_at(path, default, decoder), next)
}
