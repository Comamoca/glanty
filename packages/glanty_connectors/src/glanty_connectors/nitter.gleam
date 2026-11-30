//// Twitter through a Nitter instance's RSS feed.
////
//// Nitter is community-run and instances come and go, so nothing here assumes
//// one: the instance is a parameter and a dead one is an ordinary `Rejected`
//// or `Unreachable`. The feed is XML, and a tweet is a title, a link and a
//// date; there is no XML library in the dependencies and no need for one, so
//// the items are read by their tags.

import glanty_connectors.{
  type Observation, type Poll, Event, Low, Normal, Observation, Poll,
}
import glanty_connectors/web
import glanty_llm.{HttpRequest}
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result
import gleam/string

/// `instance` is a base URL such as `https://nitter.example.com`. A handle may
/// carry its `@`.
pub fn poll(instance: String, handle: String) -> Poll {
  let handle = string.replace(handle, "@", "")
  Poll(
    source: "twitter",
    request: HttpRequest(
      method: "GET",
      url: strip_slash(instance) <> "/" <> handle <> "/rss",
      headers: [
        #("user-agent", "glanty-connectors"),
        #("accept", "application/rss+xml, application/xml"),
      ],
      body: "",
    ),
    read: fn(response) { parse(response.body, handle) },
  )
}

/// Read a feed. A body with no `<rss` in it is rejected: instances under load
/// answer 200 with an HTML error page, and an empty list would pass that off as
/// "no new tweets".
pub fn parse(
  body: String,
  handle: String,
) -> Result(List(Observation), String) {
  use <- bool.guard(
    when: !{ string.contains(body, "<rss") || string.contains(body, "<feed") },
    return: Error("not an RSS document"),
  )
  string.split(body, "<item>")
  |> list.drop(1)
  |> list.filter_map(fn(chunk) { item(chunk, handle) })
  |> Ok
}

fn item(chunk: String, handle: String) -> Result(Observation, Nil) {
  let chunk =
    string.split_once(chunk, "</item>")
    |> result.map(pair.first)
    |> result.unwrap(chunk)
  case tag(chunk, "title") {
    None -> Error(Nil)
    Some(title) -> {
      let link = option.unwrap(tag(chunk, "link"), "")
      let guid = option.unwrap(tag(chunk, "guid"), link)
      let repost =
        string.starts_with(title, "RT by") || string.starts_with(title, "R to")
      Ok(Observation(
        source: "twitter",
        id: guid,
        title: "@" <> handle <> ": " <> web.clip(web.one_line(title), 280),
        detail: case repost {
          True -> "repost or reply"
          False -> ""
        },
        url: link,
        at: None,
        urgency: case repost {
          True -> Low
          False -> Normal
        },
        mode: Event,
      ))
    }
  }
}

/// The text of the first `<name>` element, with CDATA and entities resolved.
pub fn tag(chunk: String, name: String) -> Option(String) {
  string.split_once(chunk, "<" <> name <> ">")
  |> result.try(fn(opened) { string.split_once(opened.1, "</" <> name <> ">") })
  |> result.map(fn(closed) {
    Some(unescape(unwrap_cdata(string.trim(closed.0))))
  })
  |> result.unwrap(None)
}

fn unwrap_cdata(text: String) -> String {
  use <- bool.guard(
    when: !{
      string.starts_with(text, "<![CDATA[") && string.ends_with(text, "]]>")
    },
    return: text,
  )
  text |> string.drop_start(9) |> string.drop_end(3)
}

pub fn unescape(text: String) -> String {
  text
  |> string.replace("&lt;", "<")
  |> string.replace("&gt;", ">")
  |> string.replace("&quot;", "\"")
  |> string.replace("&#39;", "'")
  |> string.replace("&apos;", "'")
  |> string.replace("&amp;", "&")
}

fn strip_slash(url: String) -> String {
  use <- bool.guard(when: !string.ends_with(url, "/"), return: url)
  strip_slash(string.drop_end(url, 1))
}

/// Unused outside tests; keeps the count of items readable in a log line.
pub fn count(observations: List(Observation)) -> String {
  int.to_string(list.length(observations)) <> " tweets"
}
