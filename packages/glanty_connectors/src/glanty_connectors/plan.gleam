//// From a configuration to the jobs one tick should run.
////
//// Pure: the access tokens are passed in (the host refreshed them), so the
//// same inputs always give the same requests. A source whose token could not
//// be obtained is left out and named in the second list, so one expired
//// credential costs that source and not the tick.

import glanty_connectors.{type Job, type Observation, Fetch, ReadFile}
import glanty_connectors/calendar
import glanty_connectors/config.{type Config, type Source}
import glanty_connectors/github
import glanty_connectors/moneyforward
import glanty_connectors/nitter
import glanty_connectors/remo
import glanty_connectors/spotify
import glanty_connectors/tasks
import glanty_connectors/tweets
import gleam/list
import gleam/option.{type Option, None}

/// Access tokens the host holds right now. `None` means the refresh failed.
pub type Access {
  Access(google: Option(String), spotify: Option(String))
}

/// Where the last poll got to, per source: seconds since the epoch.
pub type Cursors {
  Cursors(github: Option(Int), spotify: Option(Int))
}

pub fn no_cursors() -> Cursors {
  Cursors(None, None)
}

pub fn jobs(
  config: Config,
  access: Access,
  cursors: Cursors,
  now: Int,
) -> #(List(Job), List(String)) {
  let planned = list.map(config.sources, plan(_, access, cursors, now))
  #(
    list.flat_map(planned, fn(p) { p.0 }),
    list.flat_map(planned, fn(p) { p.1 }),
  )
}

fn plan(
  source: Source,
  access: Access,
  cursors: Cursors,
  now: Int,
) -> #(List(Job), List(String)) {
  case source {
    config.GitHub(token) -> #([Fetch(github.poll(token, cursors.github))], [])
    config.Calendar(id, hours) ->
      with_token("calendar", access.google, fn(token) {
        [Fetch(calendar.poll(token, id, now, hours))]
      })
    config.Tasks(list_id) ->
      with_token("tasks", access.google, fn(token) {
        [Fetch(tasks.poll(token, list_id, now))]
      })
    config.Spotify ->
      with_token("spotify", access.spotify, fn(token) {
        [Fetch(spotify.poll(token, cursors.spotify))]
      })
    config.Nitter(instance, handles) -> #(
      list.map(handles, fn(handle) { Fetch(nitter.poll(instance, handle)) }),
      [],
    )
    config.Remo(token, thresholds, _) -> #(
      [
        Fetch(remo.devices(token, thresholds)),
        Fetch(remo.appliances(token, thresholds)),
      ],
      [],
    )
    config.Tweets(path, handles) -> #(
      [
        ReadFile("twitter", path, fn(text) {
          tweets.observe(text, now, handles)
        }),
      ],
      [],
    )
    config.MoneyForward(path, large_yen) -> #(
      [
        ReadFile("money", path, fn(text) {
          moneyforward.observe(text, now, large_yen)
        }),
      ],
      [],
    )
  }
}

fn with_token(
  name: String,
  token: Option(String),
  build: fn(String) -> List(Job),
) -> #(List(Job), List(String)) {
  case token {
    option.Some(token) -> #(build(token), [])
    None -> #([], [name <> ": no access token (refresh failed)"])
  }
}

/// Used so callers can name the result type of reading a job.
pub type Reading =
  Result(List(Observation), glanty_connectors.Error)
