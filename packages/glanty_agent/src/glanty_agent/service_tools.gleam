//// Tools for the user's accounts when the model asks: Spotify, Twitter (through
//// Nitter) and Google Calendar and Tasks.
////
//// They read, except the Spotify playback tools, which steer what is playing and
//// are offered only when `connectors.json` opts in with a `control` object (the
//// fence is enforced in `glanty_connectors/spotify`, before any request). What the watcher does on its own (`watch`) and what the
//// model can look up in the middle of a conversation are the same observations
//// from the same connectors, so the answer is rendered by `digest` and the two
//// never describe the same thing differently.
////
//// Each tool is offered only when it can work. Problems with the configuration
//// file are `connector_tools`' to report; `glanty_agent --describe` explains each group.
////
//// - `spotify_recent` needs the `spotify` section of `connectors.json`.
//// - `spotify_now_playing`, `spotify_search`, `spotify_play`, `spotify_pause`,
////   `spotify_skip`, `spotify_volume` and `spotify_queue` also need `control`
////   in that section. Playing needs Premium.
//// - `twitter_timeline` needs a `nitter` source, which names the instance.
//// - `calendar_events` and `tasks_list` need `"gws": true` in `connectors.json`
////   and the `gws` CLI on the PATH. Google
////   sign-in is `gws`'s business: nothing here holds a Google credential, and
////   the command runs on the host (like `token_command`, not through
////   `GLANTY_SHELL_WRAPPER`) because that is where the login lives.

import glanty/core
import glanty/runtime
@target(erlang)
import glanty_agent/connector_tools
@target(erlang)
import glanty_agent/watch
import glanty_connectors
import glanty_connectors/calendar
import glanty_connectors/config
import glanty_connectors/digest
import glanty_connectors/nitter
import glanty_connectors/snapshot
import glanty_connectors/spotify
import glanty_connectors/tasks
import glanty_connectors/time
import glanty_llm.{type HttpRequest, type HttpResponse, HttpResponse}
@target(erlang)
import glanty_llm/host
import glanty_value
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
@target(erlang)
import simplifile

/// What the tools can reach. `None` is a tool that is not offered.
pub type Parts {
  Parts(
    /// Base URL of the Nitter instance.
    nitter: Option(String),
    /// The text of the watcher's snapshot file, if it can be read. `None` is a
    /// tool that is not offered.
    snapshot: Option(fn() -> String),
    /// A fresh Spotify access token, or why there is none.
    spotify: Option(fn() -> Result(String, String)),
    /// Present only when `connectors.json` opts in: the fence for playback tools.
    spotify_control: Option(spotify.Control),
    /// Run `gws` with these shell arguments and return what it printed.
    gws: Option(fn(String) -> Result(String, String)),
    send: fn(HttpRequest) -> Result(HttpResponse, String),
    now: fn() -> Int,
  )
}

/// How much of an answer the model is given, in characters.
const budget = 6000

const default_count = 10

const max_count = 50

const default_hours = 48

const max_hours = 336

@target(javascript)
/// The tools that can work here. JavaScript has no way to run `gws` or the
/// watcher's token refresh, so there are none.
pub fn tools() -> #(List(runtime.Tool), List(String)) {
  #([], [])
}

@target(erlang)
pub fn tools() -> #(List(runtime.Tool), List(String)) {
  // A configuration that cannot be read is `connector_tools`' to report.
  let parsed = case connector_tools.load() {
    connector_tools.Loaded(_, parsed) -> Some(parsed)
    _ -> None
  }
  let nitter_instance =
    option.then(parsed, fn(c) {
      list.find_map(c.sources, fn(source) {
        case source {
          config.Nitter(instance, _) -> Ok(instance)
          _ -> Error(Nil)
        }
      })
      |> option.from_result
    })
  // Offered whenever there is a configuration: the watcher is what fills it.
  let snapshot_reader = case parsed {
    Some(_) ->
      Some(fn() { simplifile.read(watch.snapshot_path()) |> result.unwrap("") })
    None -> None
  }
  let spotify_control = option.then(parsed, fn(c) { c.spotify_control })
  let spotify_token =
    option.then(parsed, fn(c) { c.spotify })
    |> option.map(fn(credentials) { fn() { watch.spotify_access(credentials) } })
  // Opt-in, so that a machine which happens to have `gws` does not change what
  // the model is offered. Asked for and missing is worth saying.
  let #(gws, warnings) = case option.map(parsed, fn(c) { c.gws }) {
    Some(True) ->
      case gws_on_path() {
        True -> #(Some(fn(arguments) { run_command("gws " <> arguments) }), [])
        False -> #(None, [
          "connectors config "
          <> connector_tools.config_path()
          <> ": \"gws\" is true but the gws command is not on the PATH; calendar_events and tasks_list are off",
        ])
      }
    _ -> #(None, [])
  }
  #(
    from_parts(Parts(
      nitter: nitter_instance,
      snapshot: snapshot_reader,
      spotify: spotify_token,
      spotify_control: spotify_control,
      gws: gws,
      send: host.send,
      now: now,
    )),
    warnings,
  )
}

@target(erlang)
/// Whether the `gws` command can be found. Runs `command -v`, nothing else.
pub fn gws_on_path() -> Bool {
  result.is_ok(run_command("command -v gws"))
}

@target(javascript)
pub fn gws_on_path() -> Bool {
  False
}

@target(erlang)
@external(erlang, "glanty_agent_task_ffi", "run_command")
fn run_command(command: String) -> Result(String, String)

@target(erlang)
@external(erlang, "glanty_agent_task_ffi", "now")
fn now() -> Int

/// Build the tools for what is reachable. Split from `tools` so a test can
/// pass canned answers.
pub fn from_parts(parts: Parts) -> List(runtime.Tool) {
  list.flatten([
    case parts.snapshot {
      Some(read) -> [current_info(read, parts)]
      None -> []
    },
    case parts.nitter {
      Some(instance) -> [twitter_timeline(instance, parts)]
      None -> []
    },
    case parts.spotify {
      Some(access) -> [spotify_recent(access, parts)]
      None -> []
    },
    case parts.spotify, parts.spotify_control {
      Some(access), Some(control) -> spotify_playback(access, control, parts)
      _, _ -> []
    },
    case parts.gws {
      Some(run) -> [calendar_events(run, parts), tasks_list(run, parts)]
      None -> []
    },
  ])
}

fn twitter_timeline(instance: String, parts: Parts) -> runtime.Tool {
  tool(
    "twitter_timeline",
    "Read the latest posts of a public Twitter/X account, newest first, through a Nitter instance. handle is the account name without the @. Public instances are unreliable: if it fails, say so rather than guessing what was posted.",
    "{\"type\":\"object\",\"properties\":{\"handle\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"handle\"]}",
    fn(arguments) {
      use args <- result.try(parse(arguments))
      use handle <- result.try(text(args, "handle"))
      use handle <- result.try(checked_handle(handle))
      let limit = count(args, "limit")
      use observations <- result.try(
        glanty_connectors.run(nitter.poll(instance, handle), parts.send)
        |> result.map_error(describe),
      )
      Ok(show(list.take(observations, limit), parts.now(), "no posts"))
    },
  )
}

/// A handle becomes part of a URL path on the instance, so it is held to what a
/// handle can be: letters, digits and underscore.
fn checked_handle(handle: String) -> Result(String, core.ToolFailure) {
  let handle = string.replace(string.trim(handle), "@", "")
  let allowed =
    string.to_graphemes(handle)
    |> list.all(fn(c) {
      string.contains(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_",
        c,
      )
    })
  case handle != "" && allowed && string.length(handle) <= 50 {
    True -> Ok(handle)
    False ->
      Error(core.InvalidArguments(
        "handle must be an account name: letters, digits and _ only",
      ))
  }
}

fn spotify_recent(
  access: fn() -> Result(String, String),
  parts: Parts,
) -> runtime.Tool {
  tool(
    "spotify_recent",
    "List the tracks the user played most recently on Spotify, newest first, with the artists and when each was played.",
    "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\"}}}",
    fn(arguments) {
      use args <- result.try(parse(arguments))
      let limit = count(args, "limit")
      use token <- result.try(access() |> result.map_error(core.ToolFailed))
      use observations <- result.try(
        glanty_connectors.run(spotify.poll(token, None), parts.send)
        |> result.map_error(describe),
      )
      Ok(show(list.take(observations, limit), parts.now(), "nothing played"))
    },
  )
}

fn calendar_events(
  run: fn(String) -> Result(String, String),
  parts: Parts,
) -> runtime.Tool {
  tool(
    "calendar_events",
    "List the user's Google Calendar events from now onward, in order. hours is how far ahead to look (default 48, at most 336). calendar_id defaults to primary.",
    "{\"type\":\"object\",\"properties\":{\"hours\":{\"type\":\"integer\"},\"calendar_id\":{\"type\":\"string\"}}}",
    fn(arguments) {
      use args <- result.try(parse(arguments))
      let now = parts.now()
      let hours =
        int.clamp(option_int(args, "hours", default_hours), 1, max_hours)
      let calendar_id = option_text(args, "calendar_id", "primary")
      let params =
        json.object([
          #("calendarId", json.string(calendar_id)),
          #("timeMin", json.string(time.format(now))),
          #("timeMax", json.string(time.format(now + hours * 3600))),
          #("singleEvents", json.bool(True)),
          #("orderBy", json.string("startTime")),
          #("maxResults", json.int(50)),
        ])
      use observations <- result.try(gws(
        run,
        "calendar events list",
        params,
        calendar.reader(now),
      ))
      Ok(show(observations, now, "no events"))
    },
  )
}

fn tasks_list(
  run: fn(String) -> Result(String, String),
  parts: Parts,
) -> runtime.Tool {
  tool(
    "tasks_list",
    "List the user's open Google Tasks, with due dates, overdue ones first. list_id defaults to @default.",
    "{\"type\":\"object\",\"properties\":{\"list_id\":{\"type\":\"string\"}}}",
    fn(arguments) {
      use args <- result.try(parse(arguments))
      let now = parts.now()
      let params =
        json.object([
          #("tasklist", json.string(option_text(args, "list_id", "@default"))),
          #("showCompleted", json.bool(False)),
          #("showHidden", json.bool(False)),
          #("maxResults", json.int(100)),
        ])
      use observations <- result.try(gws(
        run,
        "tasks tasks list",
        params,
        tasks.reader(now),
      ))
      Ok(show(observations, now, "no open tasks"))
    },
  )
}

/// Run one `gws` call and read what it printed as the API's own answer. The
/// parameters are JSON the model's words went into, and travel to the shell as
/// one single-quoted argument.
fn gws(
  run: fn(String) -> Result(String, String),
  method: String,
  params: json.Json,
  read: fn(HttpResponse) -> Result(List(glanty_connectors.Observation), String),
) -> Result(List(glanty_connectors.Observation), core.ToolFailure) {
  let command =
    method
    <> " --params "
    <> shell_quote(json.to_string(params))
    <> " 2>/dev/null"
  use output <- result.try(
    run(command)
    |> result.map_error(fn(reason) {
      core.ToolFailed(
        "gws failed ("
        <> reason
        <> "). If it is not signed in or lacks the scope, run `gws auth login`.",
      )
    }),
  )
  read(HttpResponse(200, output))
  |> result.map_error(fn(reason) {
    core.ToolFailed("gws printed something unreadable: " <> reason)
  })
}

fn shell_quote(text: String) -> String {
  "'" <> string.replace(text, "'", "'\\''") <> "'"
}

fn show(
  observations: List(glanty_connectors.Observation),
  now: Int,
  empty: String,
) -> String {
  case observations {
    [] -> empty
    _ -> digest.render(digest.rank(observations), now, budget)
  }
}

fn describe(error: glanty_connectors.Error) -> core.ToolFailure {
  core.ToolFailed(glanty_connectors.describe(error))
}

fn tool(
  name: String,
  description: String,
  parameters: String,
  run: runtime.ToolImpl,
) -> runtime.Tool {
  runtime.Tool(core.ToolDefinition(name:, description:, parameters:), run)
}

fn parse(arguments: String) -> Result(glanty_value.Value, core.ToolFailure) {
  // A tool with no required argument may be called with nothing at all.
  case string.trim(arguments) {
    "" -> Ok(glanty_value.Object([]))
    _ ->
      glanty_value.parse(arguments) |> result.map_error(core.InvalidArguments)
  }
}

fn entry(args: glanty_value.Value, name: String) -> Option(glanty_value.Value) {
  case args {
    glanty_value.Object(entries) ->
      list.key_find(entries, name) |> option.from_result
    _ -> None
  }
}

fn text(
  args: glanty_value.Value,
  name: String,
) -> Result(String, core.ToolFailure) {
  case entry(args, name) {
    Some(glanty_value.Text(value)) -> Ok(value)
    _ -> Error(core.InvalidArguments(name <> " must be a string"))
  }
}

fn option_text(
  args: glanty_value.Value,
  name: String,
  default: String,
) -> String {
  case entry(args, name) {
    Some(glanty_value.Text(value)) ->
      case string.trim(value) {
        "" -> default
        trimmed -> trimmed
      }
    _ -> default
  }
}

fn option_int(args: glanty_value.Value, name: String, default: Int) -> Int {
  case entry(args, name) {
    Some(glanty_value.Integer(value)) -> value
    _ -> default
  }
}

fn count(args: glanty_value.Value, name: String) -> Int {
  int.clamp(option_int(args, name, default_count), 1, max_count)
}

// --- Spotify playback --------------------------------------------------------

/// Look at and steer playback. Offered only with a `control` object in the
/// `spotify` section. Every argument is checked before the token is fetched, so
/// a refused call costs no request at all.
fn spotify_playback(
  access: fn() -> Result(String, String),
  control: spotify.Control,
  parts: Parts,
) -> List(runtime.Tool) {
  let call = fn(request: fn(String) -> HttpRequest, read) {
    use token <- result.try(access() |> result.map_error(core.ToolFailed))
    use response <- result.try(
      parts.send(request(token)) |> result.map_error(core.ToolFailed),
    )
    read(response) |> result.map_error(core.ToolFailed)
  }
  let command = fn(request: fn(String) -> HttpRequest, done: String) {
    call(request, spotify.read_done(_, done))
  }
  [
    tool(
      "spotify_now_playing",
      "Show what Spotify is playing right now and on which device, with the volume. Say so if no device is active.",
      "{\"type\":\"object\",\"properties\":{}}",
      fn(_) { call(spotify.state, spotify.read_state) },
    ),
    tool(
      "spotify_search",
      "Search Spotify for tracks. Returns up to limit (default 5, at most 10) lines, each with the spotify:track: URI to give to spotify_play or spotify_queue.",
      "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"query\"]}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use query <- result.try(text(args, "query"))
        let query = string.trim(query)
        use _ <- result.try(case query != "" && string.length(query) <= 200 {
          True -> Ok(Nil)
          False ->
            Error(core.InvalidArguments("query must be 1-200 characters"))
        })
        let limit = int.clamp(option_int(args, "limit", 5), 1, 10)
        call(spotify.search(_, query, limit), spotify.read_search)
      },
    ),
    tool(
      "spotify_play",
      "Start or resume Spotify playback on the user's active device. With no uri it resumes what was paused. With a uri (spotify:track:, :album:, :playlist:, :artist:, :episode: or :show:, found with spotify_search) it starts that. Needs an active device.",
      "{\"type\":\"object\",\"properties\":{\"uri\":{\"type\":\"string\"}}}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use uri <- result.try(case entry(args, "uri") {
          Some(glanty_value.Text(given)) ->
            invalid(
              spotify.check_uri(given, [
                "track", "album", "playlist", "artist", "episode", "show",
              ]),
            )
            |> result.map(Some)
          _ -> Ok(None)
        })
        command(spotify.play(_, uri), case uri {
          Some(uri) -> "playing " <> uri.text
          None -> "resumed playback"
        })
      },
    ),
    tool(
      "spotify_pause",
      "Pause Spotify playback.",
      "{\"type\":\"object\",\"properties\":{}}",
      fn(_) { command(spotify.pause, "paused") },
    ),
    tool(
      "spotify_skip",
      "Skip to the next track, or go back to the previous one. direction is next (default) or previous.",
      "{\"type\":\"object\",\"properties\":{\"direction\":{\"type\":\"string\",\"enum\":[\"next\",\"previous\"]}}}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use direction <- result.try(
          case option_text(args, "direction", "next") {
            "next" -> Ok(spotify.Next)
            "previous" -> Ok(spotify.Previous)
            _ ->
              Error(core.InvalidArguments("direction must be next or previous"))
          },
        )
        command(spotify.skip(_, direction), case direction {
          spotify.Next -> "skipped to the next track"
          spotify.Previous -> "went back to the previous track"
        })
      },
    ),
    tool(
      "spotify_volume",
      "Set the volume of the active Spotify device, in percent. The configuration sets a ceiling and a higher value is refused.",
      "{\"type\":\"object\",\"properties\":{\"percent\":{\"type\":\"integer\"}},\"required\":[\"percent\"]}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use percent <- result.try(case entry(args, "percent") {
          Some(glanty_value.Integer(percent)) -> Ok(percent)
          _ -> Error(core.InvalidArguments("percent must be an integer"))
        })
        use percent <- result.try(
          invalid(spotify.check_volume(control, percent)),
        )
        command(
          spotify.volume(_, percent),
          "volume set to " <> int.to_string(percent) <> "%",
        )
      },
    ),
    tool(
      "spotify_queue",
      "Add a track or an episode to the end of the playback queue. uri is a spotify:track: or spotify:episode: URI, found with spotify_search.",
      "{\"type\":\"object\",\"properties\":{\"uri\":{\"type\":\"string\"}},\"required\":[\"uri\"]}",
      fn(arguments) {
        use args <- result.try(parse(arguments))
        use given <- result.try(text(args, "uri"))
        use uri <- result.try(
          invalid(spotify.check_uri(given, ["track", "episode"])),
        )
        command(spotify.queue(_, uri), "queued " <> uri.text)
      },
    ),
  ]
}

/// A refused argument, in the shape a tool reports it.
fn invalid(checked: Result(a, String)) -> Result(a, core.ToolFailure) {
  result.map_error(checked, core.InvalidArguments)
}

// --- The watcher's snapshot --------------------------------------------------

/// The latest reading of every source, from the file the watcher writes on each
/// tick. Nothing here calls a service: the answer is as old as the last tick,
/// and says how old.
fn current_info(read: fn() -> String, parts: Parts) -> runtime.Tool {
  tool(
    "current_info",
    "Read the latest information the connectors collected about the user: calendar, tasks, Spotify plays, Twitter posts, GitHub, Nature Remo (room temperature, devices) and Money Forward. It is refreshed in the background every few minutes, so it is quick and costs nothing, and each section says how long ago it was read. The writer is `glanty-watch.timer` on the host machine, outside your sandbox: you see only the files it leaves, and you cannot start, stop or inspect it from here. Not finding a glanty-watch unit or process in your own machine does not mean it is not running; judge by how long ago a section was read. Use it first whenever you need the user's current situation. A section marked STALE is old or failed to refresh: say so instead of presenting it as current. source narrows the answer to one of: calendar, tasks, spotify, twitter, github, remo, money.",
    "{\"type\":\"object\",\"properties\":{\"source\":{\"type\":\"string\"}}}",
    fn(arguments) {
      use args <- result.try(parse(arguments))
      let only = case option_text(args, "source", "") {
        "" -> None
        name -> Some(string.lowercase(name))
      }
      Ok(snapshot.render(snapshot.decode(read()), only, parts.now(), budget))
    },
  )
}
