import glanty/core
import glanty/runtime
import glanty_agent/service_tools.{Parts}
import glanty_connectors/spotify as connector_spotify
import glanty_llm.{type HttpRequest, HttpResponse}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

// 2026-11-14T00:00:00Z
const now = 1_794_614_400

fn nothing_reachable() -> service_tools.Parts {
  Parts(
    nitter: None,
    snapshot: None,
    spotify: None,
    spotify_control: None,
    gws: None,
    send: fn(_) { panic as "must not send" },
    now: fn() { now },
  )
}

fn tool(tools: List(runtime.Tool), name: String) -> runtime.Tool {
  let assert Ok(found) = list.find(tools, fn(t) { t.definition.name == name })
  found
}

pub fn nothing_reachable_means_no_tools_test() {
  assert service_tools.from_parts(nothing_reachable()) == []
}

const feed =
  "<rss version=\"2.0\"><channel><item><title>hello world</title><link>https://nitter.example/a/status/1#m</link><pubDate>Sat, 14 Nov 2026 01:00:00 GMT</pubDate></item></channel></rss>"

pub fn twitter_reads_the_feed_of_the_handle_test() {
  let send = fn(request: HttpRequest) {
    assert request.url == "https://nitter.example/someone/rss"
    Ok(HttpResponse(200, feed))
  }
  let tools =
    service_tools.from_parts(
      Parts(
        ..nothing_reachable(),
        nitter: Some("https://nitter.example"),
        send: send,
      ),
    )
  let assert Ok(answer) =
    tool(tools, "twitter_timeline").run("{\"handle\":\"@someone\"}")
  assert string.contains(answer, "hello world")
}

pub fn a_handle_cannot_leave_its_path_test() {
  let tools =
    service_tools.from_parts(
      Parts(..nothing_reachable(), nitter: Some("https://nitter.example")),
    )
  let twitter = tool(tools, "twitter_timeline")
  let assert Error(core.InvalidArguments(_)) =
    twitter.run("{\"handle\":\"../admin?x=\"}")
  let assert Error(core.InvalidArguments(_)) = twitter.run("{\"handle\":\"\"}")
  let assert Error(core.InvalidArguments(_)) = twitter.run("{}")
}

const events =
  "{\"items\":[{\"id\":\"e1\",\"status\":\"confirmed\",\"summary\":\"Dentist\",\"start\":{\"dateTime\":\"2026-11-14T03:00:00Z\"},\"end\":{\"dateTime\":\"2026-11-14T04:00:00Z\"}}]}"

pub fn calendar_runs_gws_and_reads_the_api_body_test() {
  let run = fn(arguments: String) {
    assert string.starts_with(arguments, "calendar events list --params '")
    assert string.contains(arguments, "\"calendarId\":\"primary\"")
    assert string.contains(arguments, "\"timeMin\":\"2026-11-14T00:00:00Z\"")
    // 48 hours later.
    assert string.contains(arguments, "\"timeMax\":\"2026-11-16T00:00:00Z\"")
    assert string.ends_with(arguments, "' 2>/dev/null")
    Ok(events)
  }
  let tools =
    service_tools.from_parts(Parts(..nothing_reachable(), gws: Some(run)))
  let assert Ok(answer) = tool(tools, "calendar_events").run("{}")
  assert string.contains(answer, "Dentist")
}

pub fn hours_are_held_to_a_range_test() {
  let run = fn(arguments: String) {
    // 336 hours = 14 days.
    assert string.contains(arguments, "\"timeMax\":\"2026-11-28T00:00:00Z\"")
    Ok(events)
  }
  let tools =
    service_tools.from_parts(Parts(..nothing_reachable(), gws: Some(run)))
  let assert Ok(_) = tool(tools, "calendar_events").run("{\"hours\":9999}")
}

pub fn tasks_runs_gws_for_the_default_list_test() {
  let run = fn(arguments: String) {
    assert string.starts_with(arguments, "tasks tasks list --params '")
    assert string.contains(arguments, "\"tasklist\":\"@default\"")
    Ok("{\"items\":[]}")
  }
  let tools =
    service_tools.from_parts(Parts(..nothing_reachable(), gws: Some(run)))
  assert tool(tools, "tasks_list").run("{}") == Ok("no open tasks")
}

pub fn a_failing_gws_says_how_to_sign_in_test() {
  let tools =
    service_tools.from_parts(
      Parts(..nothing_reachable(), gws: Some(fn(_) { Error("exit status 1") })),
    )
  let assert Error(core.ToolFailed(reason)) =
    tool(tools, "calendar_events").run("{}")
  assert string.contains(reason, "gws auth login")
}

// --- Spotify playback --------------------------------------------------------

const track_uri = "spotify:track:4uLU6hMCjMI75M1A2tKUQC"

fn controlling(send) -> List(runtime.Tool) {
  service_tools.from_parts(
    Parts(
      ..nothing_reachable(),
      spotify: Some(fn() { Ok("abc") }),
      spotify_control: Some(connector_spotify.Control(max_volume: 60)),
      send: send,
    ),
  )
}

fn never(_) {
  panic as "must not send"
}

pub fn a_volume_inside_the_ceiling_is_sent_test() {
  let send = fn(request: HttpRequest) {
    assert request.method == "PUT"
    assert request.url
      == "https://api.spotify.com/v1/me/player/volume?volume_percent=60"
    Ok(HttpResponse(204, ""))
  }
  assert tool(controlling(send), "spotify_volume").run("{\"percent\":60}")
    == Ok("volume set to 60%")
}

pub fn search_lists_uris_to_play_by_test() {
  let body =
    "{\"tracks\":{\"items\":[{\"name\":\"Some Song\",\"uri\":\""
    <> track_uri
    <> "\",\"artists\":[{\"name\":\"Some Band\"}]}]}}"
  let send = fn(request: HttpRequest) {
    assert request.url
      == "https://api.spotify.com/v1/search?q=some%20song&type=track&limit=3"
    Ok(HttpResponse(200, body))
  }
  let assert Ok(answer) =
    tool(controlling(send), "spotify_search").run(
      "{\"query\":\"some song\",\"limit\":3}",
    )
  assert answer == "- Some Song — Some Band <" <> track_uri <> ">"
  let assert Error(core.InvalidArguments(_)) =
    tool(controlling(never), "spotify_search").run("{\"query\":\"  \"}")
}
// --- current_info ------------------------------------------------------------
