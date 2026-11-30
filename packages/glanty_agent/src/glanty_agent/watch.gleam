//// The watcher: poll the outside world, and wake the model only when there is
//// something to say.
////
//// A timer starts the agent as a task with `GLANTY_WATCH=1`. Before any model
//// is involved this module reads `connectors.json`, refreshes the OAuth tokens,
//// asks every connector what changed, and lets `glanty_connectors` decide. Most
//// ticks end there, in `Hold`, having cost a few HTTP calls. Only a tick with
//// something fresh and worth it becomes a prompt, and the task machinery
//// (`glanty_agent/task`) runs that prompt like any scheduled one.
////
//// What is remembered between ticks lives in `<history dir>/watch/`:
////
////   seen.json            the events already shown, so they are said once
////   last_tick            when the last successful tick started, so GitHub and
////                        Spotify are asked only for what came after
////   spotify_refresh      a refresh token Spotify rotated, if it did
////
//// Events are remembered after the run succeeded, not when they were found: a
//// run that crashes must not swallow the news it never delivered.
////
//// Erlang only, like task mode.

@target(erlang)
import glanty/core
import glanty_agent/settings
@target(erlang)
import glanty_agent/watch_tasks
@target(erlang)
import glanty_connectors
@target(erlang)
import glanty_connectors/anticipate
@target(erlang)
import glanty_connectors/config.{type Config}
@target(erlang)
import glanty_connectors/digest
@target(erlang)
import glanty_connectors/oauth
@target(erlang)
import glanty_connectors/plan
@target(erlang)
import glanty_connectors/snapshot
@target(erlang)
import glanty_connectors/tick
@target(erlang)
import glanty_connectors/time
@target(erlang)
import glanty_llm
@target(erlang)
import glanty_llm/host
@target(erlang)
import gleam/bool
@target(erlang)
import gleam/int
@target(erlang)
import gleam/io
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{type Option, None, Some}
@target(erlang)
import gleam/result
@target(erlang)
import gleam/string
@target(erlang)
import simplifile

@target(erlang)
/// What the environment asks for.
pub type Plan {
  /// `GLANTY_WATCH` is not set: this is an ordinary task.
  NotWatching
  /// The configuration could not be used. Exit status 2, like any
  /// configuration the run could not start from.
  Misconfigured(reason: String)
  /// Nothing worth the model. Exit 0 without having called it.
  Quiet(reason: String)
  /// Run the model on `prompt`, and call `commit` if the run succeeded.
  Wake(prompt: String, commit: fn() -> Nil)
}

@target(erlang)
/// Where the connector configuration is read from.
pub fn config_path() -> String {
  case string.trim(host.getenv("GLANTY_CONNECTORS_CONFIG")) {
    "" -> ".glanty/connectors.json"
    path -> path
  }
}

@target(erlang)
fn enabled() -> Bool {
  case string.lowercase(string.trim(host.getenv("GLANTY_WATCH"))) {
    "1" | "true" | "yes" -> True
    _ -> False
  }
}

@target(erlang)
fn directory() -> String {
  settings.history_directory() <> "/watch"
}

@target(erlang)
/// Do one tick up to the point where the model would be called.
pub fn prepare() -> Plan {
  use <- bool.guard(when: !enabled(), return: NotWatching)
  let now = now()
  case load_config() {
    Error(reason) -> Misconfigured(reason)
    Ok(config) -> tick_plan(config, now)
  }
}

@target(erlang)
fn load_config() -> Result(Config, String) {
  let path = config_path()
  use document <- result.try(
    simplifile.read(path)
    |> result.map_error(fn(error) {
      "could not read " <> path <> ": " <> simplifile.describe_error(error)
    }),
  )
  config.parse_with(document, host.getenv, run_command)
}

@target(erlang)
@external(erlang, "glanty_agent_task_ffi", "run_command")
fn run_command(command: String) -> Result(String, String)

@target(erlang)
fn tick_plan(config: Config, now: Int) -> Plan {
  let access = refresh(config)
  let last = last_tick()
  // Overlap by five minutes: a poll that straddles the previous one's moment
  // would otherwise lose what happened in between. The digest dedupes.
  let cursors = case last {
    Some(at) -> plan.Cursors(Some(at - 300), Some(at - 300))
    None -> plan.no_cursors()
  }
  let #(jobs, skipped) = plan.jobs(config, access.0, cursors, now)
  let collected =
    tick.collect(jobs, host.send, fn(path) {
      simplifile.read(path)
      |> result.map_error(simplifile.describe_error)
    })
  // Every tick leaves what it saw, woken or not: that is what a model reads
  // when it asks for the current state.
  write_text(
    "snapshot.json",
    snapshot.encode(snapshot.merge(load_snapshot(), collected, now)),
  )
  let problems = list.append(access.1, list.append(skipped, collected.problems))
  list.each(problems, fn(problem) { io.println_error("watch: " <> problem) })
  // What every woken run is told besides the news: how long the watcher was
  // away, what it could not read, its unfinished tasks and its standing orders.
  let finish = fn(prompt) { compose(prompt, last, problems, now) }
  let seen = load_seen()
  case tick.evaluate(config, collected, seen, now) {
    tick.Held(reason) -> {
      // Nothing was shown, but the poll worked: move the cursor on.
      write_last_tick(now)
      continue_plan(config, reason, now, finish)
    }
    tick.Woken(prompt, shown) -> {
      let commit = fn() {
        write_seen(digest.remember(seen, shown, now, 14 * 86_400))
        write_last_tick(now)
      }
      case anticipating() {
        False -> Wake(finish(prompt), commit)
        True -> anticipate_plan(config, shown, now, commit, finish)
      }
    }
  }
}

@target(erlang)
/// No news, but unfinished tasks wake the watcher to carry on with them,
/// outside quiet hours. Without tasks the tick stays quiet, as before.
fn continue_plan(
  config: Config,
  reason: String,
  now: Int,
  finish: fn(String) -> String,
) -> Plan {
  let waiting = watch_tasks.pending(watch_tasks.load()) != []
  case waiting && !digest.is_quiet(config.quiet, now) {
    False -> Quiet(reason)
    True ->
      Wake(
        finish(
          "You are watching the user's accounts on their behalf. The time is "
          <> time.format(now)
          <> ". Nothing new arrived since the last check; this run is for your own tasks below. Work on them with your tools, but do not change anything outside the workspace, spend money, or send messages to other people. Then reply with a short report of what you did. If there is something significant to report, reply with the report alone and do not add NOTHING to it. This is a periodic check and every message interrupts the user: report only a significant result (something finished, urgent, or needing their decision). Routine progress, minor changes and \"nothing much happened\" are not worth a message. When in doubt, reply with exactly NOTHING.",
        ),
        fn() { Nil },
      )
  }
}

@target(erlang)
/// Add to a woken run's prompt what it needs besides the news, and hand it the
/// pending tasks (each one counts the run; one that has had too many is
/// given up here).
fn compose(
  prompt: String,
  last: Option(Int),
  problems: List(String),
  now: Int,
) -> String {
  let #(ledger, given_up) =
    watch_tasks.begin_run(watch_tasks.load(), now, watch_tasks.max_runs())
  case watch_tasks.save(ledger) {
    Ok(_) -> Nil
    Error(reason) ->
      io.println_error("watch: could not save the task list: " <> reason)
  }
  let gap = case last {
    Some(at) if now - at > gap_seconds -> [
      "The previous successful check was "
      <> int.to_string({ now - at } / 60)
      <> " minutes ago, so things from the gap may be missing.",
    ]
    _ -> []
  }
  let failed = case problems {
    [] -> []
    _ -> [
      "These sources could not be read this time; do not present them as current:\n"
      <> string.join(list.map(problems, fn(p) { "- " <> p }), "\n"),
    ]
  }
  let dropped = case given_up {
    [] -> []
    tasks -> [
      "Given up after too many runs (mention them in the report):\n"
      <> string.join(list.map(tasks, watch_tasks.line), "\n"),
    ]
  }
  let tasks = case watch_tasks.render_pending(ledger) {
    "" -> [
      "If something here deserves real work that may not fit in this run, record it with watch_task_add (one per run) and close it with watch_task_done.",
    ]
    text -> [text]
  }
  [prompt, ..list.flatten([gap, failed, dropped, tasks, standing_orders()])]
  |> string.join("\n\n")
}

@target(erlang)
/// A gap between two successful checks longer than this is mentioned.
const gap_seconds = 1800

@target(erlang)
/// The workspace's own standing instructions for the watcher, relative to the
/// workspace (the directory the run starts in). `GLANTY_WATCH_BRIEF` usually
/// points into a read-only store such as `/nix/store`, where the agent cannot
/// correct it; this file it can edit.
pub const workspace_brief = ".glanty/watch-brief.md"

@target(erlang)
/// The standing instructions added to every woken run: the file
/// `GLANTY_WATCH_BRIEF` names (how to work, what never to do, how to report),
/// then the workspace's `workspace_brief`. Either may be missing; an
/// unreadable `GLANTY_WATCH_BRIEF` says why.
fn standing_orders() -> List(String) {
  let configured = case string.trim(host.getenv("GLANTY_WATCH_BRIEF")) {
    "" -> ""
    path ->
      case simplifile.read(path) {
        Ok(text) -> text
        Error(error) -> {
          io.println_error(
            "watch: could not read GLANTY_WATCH_BRIEF "
            <> path
            <> ": "
            <> simplifile.describe_error(error),
          )
          ""
        }
      }
  }
  // A missing workspace file is the usual case, not a problem worth a line.
  let local = simplifile.read(workspace_brief) |> result.unwrap("")
  briefing(configured, local)
}

@target(erlang)
/// Put the two briefs together.
///
/// The workspace brief is added after the configured one rather than
/// replacing it: the configured brief is the operator's, and may hold rules
/// (what never to do) that a mistaken edit in the workspace should not be
/// able to drop. Where the two disagree, the workspace brief is the newer word
/// and the model is told it wins. Whenever there is a brief at all, the model
/// is told where to correct it.
pub fn briefing(configured: String, local: String) -> List(String) {
  let configured = case string.trim(configured) {
    "" -> []
    text -> ["Standing instructions for the watcher:\n" <> text]
  }
  let local = case string.trim(local) {
    "" -> []
    text -> [
      "Standing instructions from the workspace ("
      <> workspace_brief
      <> "; where they conflict with the ones above, these win):\n"
      <> text,
    ]
  }
  case list.append(configured, local) {
    [] -> []
    orders ->
      list.append(orders, [
        "If a standing instruction turns out to be wrong or missing something, correct it by editing "
        <> workspace_brief
        <> " in the workspace; it is read on every run.",
      ])
  }
}

@target(erlang)
/// `GLANTY_ANTICIPATE` opts in to the two-step run: a cheap triage first, the
/// agent only for the ideas that pass it. Off, the watcher is as it was.
fn anticipating() -> Bool {
  case string.lowercase(string.trim(host.getenv("GLANTY_ANTICIPATE"))) {
    "1" | "true" | "yes" -> True
    _ -> False
  }
}

@target(erlang)
/// Ask the triage model what the user seems to be about to do. Only a
/// candidate that passes the bar wakes the agent. When nothing does, the
/// observations are still remembered: they were judged, and judging them again
/// on every tick would spend the triage for the same answer. When the triage
/// itself fails nothing is remembered, so the next tick tries again.
fn anticipate_plan(
  config: Config,
  shown: List(glanty_connectors.Observation),
  now: Int,
  commit: fn() -> Nil,
  finish: fn(String) -> String,
) -> Plan {
  case triage(anticipate.triage_prompt(shown, now, config.budget)) {
    Error(reason) -> {
      io.println_error("watch: triage failed: " <> reason)
      Quiet("triage failed, will try again next tick")
    }
    Ok(answer) -> {
      let bar =
        anticipate.Bar(
          min_confidence: settings.int_or(
            host.getenv("GLANTY_ANTICIPATE_MIN_CONFIDENCE"),
            anticipate.default_bar.min_confidence,
          ),
          max_candidates: settings.int_or(
            host.getenv("GLANTY_ANTICIPATE_MAX"),
            anticipate.default_bar.max_candidates,
          ),
        )
      case anticipate.select(anticipate.parse_candidates(answer), bar) {
        [] -> {
          commit()
          Quiet("triage found nothing worth doing ahead")
        }
        chosen ->
          Wake(
            finish(anticipate.brief(chosen, shown, now, config.budget)),
            commit,
          )
      }
    }
  }
}

@target(erlang)
/// One model call with no tools. `GLANTY_TRIAGE_MODEL` picks a cheaper model
/// than the agent's; unset, the agent's own is used.
fn triage(prompt: String) -> Result(String, String) {
  use loaded <- result.try(settings.from_environment())
  let endpoint = case string.trim(host.getenv("GLANTY_TRIAGE_MODEL")) {
    "" -> loaded.endpoint
    model -> glanty_llm.Endpoint(..loaded.endpoint, model: model)
  }
  let short = fn(endpoint) { glanty_llm.Endpoint(..endpoint, max_tokens: 1024) }
  // The triage model override is a name at the first provider; the backups
  // keep their own models.
  host.model_chain(short(endpoint), list.map(loaded.backups, short))(
    [core.UserMessage(prompt)],
    [],
  )
  |> result.map(fn(output) { output.content })
}

@target(erlang)
/// Refresh whichever OAuth tokens the configuration needs. A failure leaves
/// that provider's access as `None` and says why; the sources that need it are
/// skipped by `plan.jobs`.
fn refresh(config: Config) -> #(plan.Access, List(String)) {
  let #(google, google_problem) = token(oauth.Google, config.google, None)
  let #(spotify, spotify_problem) =
    token(oauth.Spotify, config.spotify, rotated_spotify())
  #(
    plan.Access(google: google, spotify: spotify),
    list.append(google_problem, spotify_problem),
  )
}

@target(erlang)
fn token(
  provider: oauth.Provider,
  credentials: Option(oauth.Credentials),
  stored_refresh: Option(String),
) -> #(Option(String), List(String)) {
  case credentials {
    None -> #(None, [])
    Some(credentials) -> {
      let credentials = case stored_refresh {
        Some(refresh) ->
          oauth.Credentials(..credentials, refresh_token: refresh)
        None -> credentials
      }
      let outcome = {
        use response <- result.try(
          host.send(oauth.refresh_request(provider, credentials)),
        )
        case response.status {
          200 -> oauth.read_token(response)
          status -> Error("token endpoint answered " <> int.to_string(status))
        }
      }
      case outcome {
        Ok(token) -> {
          remember_rotation(provider, token.rotated_refresh)
          #(Some(token.access_token), [])
        }
        Error(reason) -> #(None, [
          provider_name(provider) <> " token: " <> reason,
        ])
      }
    }
  }
}

@target(erlang)
/// A fresh Spotify access token, for a tool that reads Spotify mid-conversation.
/// It goes through the same refresh and the same stored rotation as a tick, so
/// the two never hold different refresh tokens.
pub fn spotify_access(
  credentials: oauth.Credentials,
) -> Result(String, String) {
  case token(oauth.Spotify, Some(credentials), rotated_spotify()) {
    #(Some(access), _) -> Ok(access)
    #(None, problems) -> Error(string.join(problems, "; "))
  }
}

@target(erlang)
fn remember_rotation(provider: oauth.Provider, rotated: Option(String)) -> Nil {
  case provider, rotated {
    oauth.Spotify, Some(new) -> store_rotated(new)
    _, _ -> Nil
  }
}

@target(erlang)
fn provider_name(provider: oauth.Provider) -> String {
  case provider {
    oauth.Google -> "google"
    oauth.Spotify -> "spotify"
  }
}

// --- State on disk ----------------------------------------------------------

@target(erlang)
fn read_text(name: String) -> Option(String) {
  simplifile.read(directory() <> "/" <> name)
  |> result.map(string.trim)
  |> option.from_result
}

@target(erlang)
fn write_text(name: String, text: String) -> Nil {
  let _created = result.is_ok(simplifile.create_directory_all(directory()))
  case simplifile.write(directory() <> "/" <> name, text) {
    Ok(_) -> Nil
    Error(error) ->
      io.println_error(
        "watch: could not write "
        <> name
        <> ": "
        <> simplifile.describe_error(error),
      )
  }
}

@target(erlang)
fn load_snapshot() -> snapshot.Snapshot {
  case read_text("snapshot.json") {
    Some(text) -> snapshot.decode(text)
    None -> snapshot.new()
  }
}

@target(erlang)
/// Where the latest tick left what the connectors saw.
pub fn snapshot_path() -> String {
  directory() <> "/snapshot.json"
}

@target(erlang)
fn load_seen() -> digest.Seen {
  case read_text("seen.json") {
    Some(text) -> digest.decode_seen(text)
    None -> digest.new_seen()
  }
}

@target(erlang)
fn write_seen(seen: digest.Seen) -> Nil {
  write_text("seen.json", digest.encode_seen(seen))
}

@target(erlang)
fn last_tick() -> Option(Int) {
  read_text("last_tick")
  |> option.then(fn(text) { option.from_result(int.parse(text)) })
}

@target(erlang)
fn write_last_tick(at: Int) -> Nil {
  write_text("last_tick", int.to_string(at))
}

@target(erlang)
fn rotated_spotify() -> Option(String) {
  read_text("spotify_refresh")
  |> option.then(fn(text) {
    case text {
      "" -> None
      other -> Some(other)
    }
  })
}

@target(erlang)
fn store_rotated(refresh: String) -> Nil {
  write_text("spotify_refresh", refresh)
}

@target(erlang)
@external(erlang, "glanty_agent_task_ffi", "now")
fn now() -> Int
