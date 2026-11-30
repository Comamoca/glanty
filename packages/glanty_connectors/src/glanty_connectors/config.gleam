//// Which connectors are on, and with what.
////
//// Secrets are never in this file. A source names the environment variable its
//// credential lives in (`"token_env": "GITHUB_TOKEN"`), so the file can be
//// committed and shared, and a credential that is missing says which variable
//// to set instead of failing later as a 401.
////
//// ```json
//// {
////   "quiet": { "start": 23, "end": 7, "utc_offset_minutes": 540 },
////   "google": { "client_id_env": "G_ID", "client_secret_env": "G_SECRET", "refresh_token_env": "G_REFRESH" },
////   "spotify": { "client_id_env": "S_ID", "client_secret_env": "S_SECRET", "refresh_token_env": "S_REFRESH", "control": { "max_volume": 70 } },
////   "sources": [
////     { "type": "calendar", "calendar_id": "primary", "hours": 48 },
////     { "type": "tasks", "list": "@default" },
////     { "type": "spotify" },
////     { "type": "nitter", "instance": "https://nitter.example", "handles": ["a", "b"] },
////       "control": { "appliances": ["<aircon id>"], "signals": ["<signal id>"], "min_temp": 18, "max_temp": 28 } },
////     { "type": "moneyforward", "csv_path": "/home/me/mf/latest.csv", "large_yen": 10000 }
////     { "type": "tweets", "path": "/var/lib/angelic-angel/tweets.jsonl", "handles": ["Comamoca_"] },
////   ]
//// }
//// ```

///     { "type": "github", "token_command": "gh auth token" },
///     { "type": "remo", "token_env": "REMO_TOKEN", "hot_above": 30, "cold_below": 10,
import glanty_connectors/digest
import glanty_connectors/oauth
import glanty_connectors/remo
import glanty_connectors/spotify
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Source {
  GitHub(token: String)
  Calendar(calendar_id: String, hours: Int)
  Tasks(list_id: String)
  Spotify
  Nitter(instance: String, handles: List(String))
  /// `control` is `None` unless the configuration opts in; see `remo.Control`.
  Remo(
    token: String,
    thresholds: remo.Thresholds,
    control: Option(remo.Control),
  )
  /// A CSV exported from Money Forward ME; see `moneyforward`.
  MoneyForward(path: String, large_yen: Int)
  /// Tweets angelic-angel appended to a JSONL file; see `tweets`. `handles`
  /// narrows to some accounts, and is empty to keep every one.
  Tweets(path: String, handles: List(String))
}

pub type Config {
  Config(
    quiet: digest.Quiet,
    /// Characters of briefing handed to the model.
    budget: Int,
    google: Option(oauth.Credentials),
    spotify: Option(oauth.Credentials),
    /// `"gws": true`: offer the Google tools, which run the `gws` CLI. It is a
    /// switch and not a credential: signing in is `gws`'s business.
    gws: Bool,
    /// A `control` object in the `spotify` section opts in to playback tools.
    spotify_control: Option(spotify.Control),
    sources: List(Source),
    /// Things that were switched off because a credential is empty or missing.
    /// Not errors: a half-filled install runs with what it has.
    warnings: List(String),
  )
}

/// Parse a configuration. `getenv` resolves the `*_env` names. A credential that
/// is unset or empty does not fail the whole file: the source that needs it is
/// left out and `warnings` says which variable to fill in. A mistake in the file
/// itself (an unknown type, a missing section) is still an error.
pub fn parse(
  document: String,
  getenv: fn(String) -> String,
) -> Result(Config, String) {
  parse_with(document, getenv, fn(_) {
    Error("token_command is not available here")
  })
}

/// `parse`, with a way to run a `token_command`. The command is run only when a
/// source asks for it, so a caller that never reads those secrets can pass a
/// runner that fails or returns nothing.
pub fn parse_with(
  document: String,
  getenv: fn(String) -> String,
  run: fn(String) -> Result(String, String),
) -> Result(Config, String) {
  use raw <- result.try(
    json.parse(document, raw()) |> result.map_error(describe_json_error),
  )
  use _ <- result.try(check_sections(raw))
  let #(google, google_warnings) = credentials("google", raw.google, getenv)
  let #(spotify, spotify_warnings) = credentials("spotify", raw.spotify, getenv)
  use resolved <- result.try(
    list.try_map(raw.sources, fn(source) { resolve(source, getenv, run) }),
  )
  let #(sources, skipped) = settle(resolved, google, spotify)
  Ok(Config(
    quiet: case raw.quiet {
      Some(#(start, end, offset)) -> digest.Quiet(start, end, offset)
      None -> digest.NeverQuiet
    },
    budget: raw.budget,
    google: google,
    spotify: spotify,
    gws: raw.gws,
    spotify_control: case spotify {
      Some(_) -> option.then(raw.spotify, fn(r) { r.control })
      None -> None
    },
    sources: sources,
    warnings: list.flatten([google_warnings, spotify_warnings, skipped]),
  ))
}

type Raw {
  Raw(
    quiet: Option(#(Int, Int, Int)),
    budget: Int,
    google: Option(RawCredentials),
    spotify: Option(RawCredentials),
    gws: Bool,
    sources: List(RawSource),
  )
}

type RawCredentials {
  RawCredentials(
    id_env: String,
    secret_env: String,
    refresh_env: String,
    control: Option(spotify.Control),
  )
}

type RawSource {
  RawSource(
    kind: String,
    token_env: String,
    token_command: String,
    calendar_id: String,
    list_id: String,
    hours: Int,
    instance: String,
    handles: List(String),
    hot_above: Float,
    cold_below: Float,
    watts_above: Int,
    path: String,
    large_yen: Int,
    control: Option(remo.Control),
  )
}

fn raw() -> decode.Decoder(Raw) {
  use quiet <- decode.optional_field(
    "quiet",
    None,
    decode.optional({
      use start <- decode.field("start", decode.int)
      use end <- decode.field("end", decode.int)
      use offset <- decode.optional_field("utc_offset_minutes", 0, decode.int)
      decode.success(#(start, end, offset))
    }),
  )
  use budget <- decode.optional_field("budget", 4000, decode.int)
  use google <- decode.optional_field(
    "google",
    None,
    decode.optional(raw_credentials()),
  )
  use spotify <- decode.optional_field(
    "spotify",
    None,
    decode.optional(raw_credentials()),
  )
  use gws <- decode.optional_field("gws", False, decode.bool)
  // A file that only switches on `gws` or the `spotify` section needs no
  // sources, so a missing list is an empty one rather than a file that fails
  // to load and takes every connector tool with it.
  use sources <- decode.optional_field("sources", [], decode.list(raw_source()))
  decode.success(Raw(quiet, budget, google, spotify, gws, sources))
}

fn raw_credentials() -> decode.Decoder(RawCredentials) {
  use id <- decode.field("client_id_env", decode.string)
  use secret <- decode.field("client_secret_env", decode.string)
  use refresh <- decode.field("refresh_token_env", decode.string)
  use control <- decode.optional_field(
    "control",
    None,
    decode.optional({
      use max_volume <- decode.optional_field("max_volume", 70, decode.int)
      decode.success(spotify.Control(max_volume))
    }),
  )
  decode.success(RawCredentials(id, secret, refresh, control))
}

fn number() -> decode.Decoder(Float) {
  decode.one_of(decode.float, [
    decode.map(decode.int, fn(i) { int_to_float(i) }),
  ])
}

@external(erlang, "erlang", "float")
@external(javascript, "../glanty_connectors_ffi.mjs", "toFloat")
fn int_to_float(i: Int) -> Float

fn raw_source() -> decode.Decoder(RawSource) {
  use kind <- decode.field("type", decode.string)
  use token_env <- decode.optional_field("token_env", "", decode.string)
  use token_command <- decode.optional_field("token_command", "", decode.string)
  use calendar_id <- decode.optional_field(
    "calendar_id",
    "primary",
    decode.string,
  )
  use list_id <- decode.optional_field("list", "@default", decode.string)
  use hours <- decode.optional_field("hours", 48, decode.int)
  use instance <- decode.optional_field("instance", "", decode.string)
  use handles <- decode.optional_field(
    "handles",
    [],
    decode.list(decode.string),
  )
  let defaults = remo.default_thresholds()
  use hot <- decode.optional_field("hot_above", defaults.hot_above, number())
  use cold <- decode.optional_field("cold_below", defaults.cold_below, number())
  use watts <- decode.optional_field(
    "watts_above",
    defaults.watts_above,
    decode.int,
  )
  use path <- decode.optional_field("csv_path", "", decode.string)
  use file <- decode.optional_field("path", "", decode.string)
  use large <- decode.optional_field("large_yen", 10_000, decode.int)
  use control <- decode.optional_field(
    "control",
    None,
    decode.optional({
      use appliances <- decode.optional_field(
        "appliances",
        [],
        decode.list(decode.string),
      )
      use signals <- decode.optional_field(
        "signals",
        [],
        decode.list(decode.string),
      )
      use min <- decode.optional_field("min_temp", 18, decode.int)
      use max <- decode.optional_field("max_temp", 28, decode.int)
      decode.success(remo.Control(appliances, signals, min, max))
    }),
  )
  decode.success(RawSource(
    kind,
    token_env,
    token_command,
    calendar_id,
    list_id,
    hours,
    instance,
    handles,
    hot,
    cold,
    watts,
    case path {
      "" -> file
      _ -> path
    },
    large,
    control,
  ))
}

fn credentials(
  name: String,
  raw: Option(RawCredentials),
  getenv: fn(String) -> String,
) -> #(Option(oauth.Credentials), List(String)) {
  case raw {
    None -> #(None, [])
    Some(RawCredentials(id, secret, refresh, _)) ->
      case env(id, getenv), env(secret, getenv), env(refresh, getenv) {
        Ok(id), Ok(secret), Ok(refresh) -> #(
          Some(oauth.Credentials(id, secret, refresh)),
          [],
        )
        a, b, c -> #(None, [
          name <> " is switched off: " <> string.join(problems([a, b, c]), "; "),
        ])
      }
  }
}

fn problems(results: List(Result(String, String))) -> List(String) {
  list.filter_map(results, fn(r) {
    case r {
      Error(reason) -> Ok(reason)
      Ok(_) -> Error(Nil)
    }
  })
}

/// A source's token: from the command if one is configured, else from the
/// environment variable it names.
fn token(
  source: RawSource,
  getenv: fn(String) -> String,
  run: fn(String) -> Result(String, String),
) -> Result(String, String) {
  case source.token_command, source.token_env {
    "", "" -> Error(source.kind <> " needs \"token_env\" or \"token_command\"")
    "", name -> env(name, getenv)
    command, _ ->
      case run(command) |> result.map(string.trim) {
        Ok("") -> Error("token_command `" <> command <> "` printed nothing")
        Ok(token) -> Ok(token)
        Error(reason) ->
          Error("token_command `" <> command <> "` failed: " <> reason)
      }
  }
}

fn env(name: String, getenv: fn(String) -> String) -> Result(String, String) {
  case string.trim(getenv(name)) {
    "" -> Error("environment variable " <> name <> " is not set")
    value -> Ok(value)
  }
}

fn resolve(
  source: RawSource,
  getenv: fn(String) -> String,
  run: fn(String) -> Result(String, String),
) -> Result(Resolved, String) {
  case source.kind {
    "github" -> with_token(source, getenv, run, GitHub)
    "calendar" -> Ok(Ready(Calendar(source.calendar_id, source.hours)))
    "tasks" -> Ok(Ready(Tasks(source.list_id)))
    "spotify" -> Ok(Ready(Spotify))
    "nitter" ->
      case source.instance, source.handles {
        "", _ -> Error("nitter needs an \"instance\" URL")
        _, [] -> Error("nitter needs at least one handle")
        instance, handles -> Ok(Ready(Nitter(instance, handles)))
      }
    "remo" ->
      with_token(source, getenv, run, fn(token) {
        Remo(
          token,
          remo.Thresholds(
            source.hot_above,
            source.cold_below,
            source.watts_above,
          ),
          source.control,
        )
      })
    "moneyforward" ->
      case source.path {
        "" -> Error("moneyforward needs a \"csv_path\"")
        path -> Ok(Ready(MoneyForward(path, source.large_yen)))
      }
    "tweets" ->
      case source.path {
        "" -> Error("tweets needs a \"path\" to the JSONL file")
        path -> Ok(Ready(Tweets(path, source.handles)))
      }
    "gws" ->
      Error(
        "unknown source type: gws (the Google tools are switched on with \"gws\": true at the top level of the file, not as a source, and need the gws command on the PATH)",
      )
    other -> Error("unknown source type: " <> other)
  }
}

/// A source after its credential was looked up.
type Resolved {
  Ready(Source)
  Skipped(String)
}

fn with_token(
  source: RawSource,
  getenv: fn(String) -> String,
  run: fn(String) -> Result(String, String),
  build: fn(String) -> Source,
) -> Result(Resolved, String) {
  case token(source, getenv, run) {
    Ok(token) -> Ok(Ready(build(token)))
    Error(reason) -> Ok(Skipped(source.kind <> " is switched off: " <> reason))
  }
}

/// A section that a source needs but the file does not have is a mistake in the
/// file. An empty value inside a section that is there is not.
fn check_sections(raw: Raw) -> Result(Nil, String) {
  let kinds = list.map(raw.sources, fn(s) { s.kind })
  let needs_google = list.any(kinds, fn(k) { k == "calendar" || k == "tasks" })
  let needs_spotify = list.contains(kinds, "spotify")
  case needs_google, raw.google, needs_spotify, raw.spotify {
    True, None, _, _ -> Error("calendar and tasks need a \"google\" section")
    _, _, True, None -> Error("spotify needs a \"spotify\" section")
    _, _, _, _ -> Ok(Nil)
  }
}

/// Keep the sources that are ready, and the ones whose OAuth credentials turned
/// out to be there; say why each of the rest was left out.
fn settle(
  resolved: List(Resolved),
  google: Option(oauth.Credentials),
  spotify: Option(oauth.Credentials),
) -> #(List(Source), List(String)) {
  let decided =
    list.map(resolved, fn(r) {
      case r {
        Skipped(reason) -> Error(reason)
        Ready(Calendar(..) as s) | Ready(Tasks(..) as s) ->
          needs(s, google, "google")
        Ready(Spotify) -> needs(Spotify, spotify, "spotify")
        Ready(s) -> Ok(s)
      }
    })
  #(
    list.filter_map(decided, fn(d) { d }),
    list.filter_map(decided, fn(d) {
      case d {
        Error(reason) -> Ok(reason)
        Ok(_) -> Error(Nil)
      }
    }),
  )
}

fn needs(
  source: Source,
  credentials: Option(oauth.Credentials),
  provider: String,
) -> Result(Source, String) {
  case credentials {
    Some(_) -> Ok(source)
    None ->
      Error(
        source_name(source)
        <> " is switched off: no "
        <> provider
        <> " credentials",
      )
  }
}

fn source_name(source: Source) -> String {
  case source {
    Calendar(..) -> "calendar"
    Tasks(..) -> "tasks"
    Spotify -> "spotify"
    _ -> "source"
  }
}

/// Say what is wrong with a document in words a person can act on, rather than
/// as the decoder's own value.
fn describe_json_error(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "not valid JSON: it ends too early"
    json.UnexpectedByte(byte) -> "not valid JSON: unexpected " <> byte
    json.UnexpectedSequence(sequence) ->
      "not valid JSON: unexpected " <> sequence
    json.UnableToDecode(errors) ->
      string.join(list.map(errors, describe_decode_error), "; ")
  }
}

fn describe_decode_error(error: decode.DecodeError) -> String {
  let at = case error.path {
    [] -> "the document"
    path -> "\"" <> string.join(path, ".") <> "\""
  }
  case error.expected {
    "Field" -> "missing field " <> at
    expected -> at <> " should be " <> expected <> " but is " <> error.found
  }
}

/// The names of the environment variables a configuration reads its secrets
/// from, without their values. Empty when the document does not parse. For
/// reports such as `glanty_agent --describe`.
pub fn env_names(document: String) -> List(String) {
  case json.parse(document, raw()) {
    Error(_) -> []
    Ok(raw) ->
      list.flatten([
        credential_env_names(raw.google),
        credential_env_names(raw.spotify),
        list.map(raw.sources, fn(source) { source.token_env }),
      ])
      |> list.filter(fn(name) { name != "" })
      |> list.unique
  }
}

fn credential_env_names(raw: Option(RawCredentials)) -> List(String) {
  case raw {
    None -> []
    Some(RawCredentials(id, secret, refresh, _)) -> [id, secret, refresh]
  }
}
