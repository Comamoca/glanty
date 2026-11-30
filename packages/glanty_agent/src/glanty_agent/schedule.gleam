//// Scheduled runs registered at run time, with systemd doing the scheduling.
////
//// The agent never keeps a timer of its own. Registering a schedule writes a
//// pair of user units and enables the timer:
////
////   glanty-sched-<name>.timer    OnCalendar=, Persistent=true,
////                                RandomizedDelaySec= sized to the period
////   glanty-sched-<name>.service  Type=oneshot, starts `glanty-agent` as a task
////
//// From then on systemd owns it: it fires when due, catches up a run missed
//// while the machine was off, kills one that outlives its timeout, and keeps
//// the output in the journal. Nothing here stays resident. The declarative
//// twin of this is `nix/glanty-tasks.nix`; both end in the same task mode
//// (`glanty_agent/task`), so a run looks the same whichever registered it.
////
//// A schedule may carry a precheck: a shell command run before the model. It
//// keeps a frequent schedule from waking the model on every tick only to hear
//// that nothing changed. Its exit status decides the run:
////
////   0      something to do: the model runs as usual
////   1      nothing to do: the run ends here, successfully, with no model call
////          and no notification
////   other  the precheck itself broke: the run fails with that status, without
////          calling the model, and systemd records the failure
////
//// 1 rather than "any non-zero" so that a typo (127) or a crash is a visible
//// failure instead of a schedule that silently never runs. `test`, `[ ]` and
//// `grep -q` already answer "no" with 1.
////
//// The pure half (validating names and calendars, rendering unit files) is
//// separate from the half that touches the host, so the first is tested
//// without systemd. Erlang only, like everything that spawns processes.

@target(erlang)
import glanty/core
@target(erlang)
import glanty/runtime
@target(erlang)
import glanty_agent/bytes
@target(erlang)
import glanty_agent/history
@target(erlang)
import glanty_agent/history_search
@target(erlang)
import glanty_agent/settings
@target(erlang)
import glanty_llm/host
@target(erlang)
import glanty_value
@target(erlang)
import gleam/bool
@target(erlang)
import gleam/int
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
/// What to register.
pub type Spec {
  Spec(
    name: String,
    /// A systemd calendar expression, without a time zone.
    at: String,
    timezone: Option(String),
    prompt: String,
    notify: settings.Notify,
    /// A shell command run before the model; the module documentation says
    /// what its exit status means. `None` runs the model every time.
    precheck: Option(String),
  )
}

@target(erlang)
/// Where things go and what to run. Read from the host by `layout`.
pub type Layout {
  Layout(
    /// `~/.config/systemd/user`
    unit_dir: String,
    /// `~/.local/share/glanty/schedules`; one directory per schedule below it.
    state_dir: String,
    /// The `glanty-agent` executable.
    agent: String,
    /// Read by the service for the API key and the like. Optional.
    env_file: Option(String),
    /// Where conversations are stored: the registering agent's own history
    /// directory, so that agent can read a schedule's runs back.
    history_dir: String,
    /// The registering agent's working directory, so a run sees the same
    /// workspace its registrant does.
    work_dir: String,
    /// `GLANTY_SHELL_WRAPPER` of the registering agent. A run inherits it, so
    /// a sandboxed agent cannot schedule an unsandboxed one.
    wrapper: Option(String),
    /// `GLANTY_PROVIDERS_CONFIG` of the registering agent, so a run tries the
    /// same providers, backups included, that its registrant does.
    providers: Option(String),
  )
}

@target(erlang)
/// The conversation a schedule keeps its runs in. One per schedule, apart from
/// the chat ones, and the same in every run.
pub fn session_name(name: String) -> String {
  "sched-" <> name
}

@target(erlang)
const prefix = "glanty-sched-"

@target(erlang)
const timeout = "30min"

@target(erlang)
fn unit_name(name: String) -> String {
  prefix <> name
}

// --- Validation -------------------------------------------------------------
//
// Everything below ends up in a unit file or a shell command line, so it is
// checked against what it is allowed to contain rather than escaped.

@target(erlang)
/// A name is the tail of a unit name and a directory name.
pub fn check_name(name: String) -> Result(String, String) {
  use <- bool.guard(
    when: name == "" || string.length(name) > 48 || !only(name, name_chars),
    return: Error(
      "name must be 1-48 characters of letters, digits, - and _: " <> name,
    ),
  )
  Ok(name)
}

@target(erlang)
/// A calendar expression such as `08:00`, `Sun 20:00` or `*-*-01 09:00`.
/// `systemd-analyze calendar` has the last word; this keeps newlines and
/// shell syntax out before it is asked.
pub fn check_calendar(at: String) -> Result(String, String) {
  let at = string.trim(at)
  case at != "" && string.length(at) <= 100 && only(at, calendar_chars) {
    True -> Ok(at)
    False ->
      Error(
        "at must be a systemd calendar expression such as 08:00 or Sun 20:00",
      )
  }
}

@target(erlang)
/// An IANA time zone name such as `Asia/Tokyo`.
pub fn check_timezone(timezone: String) -> Result(String, String) {
  let timezone = string.trim(timezone)
  case
    timezone != ""
    && string.length(timezone) <= 64
    && only(timezone, zone_chars)
  {
    True -> Ok(timezone)
    False -> Error("timezone must be an IANA name such as Asia/Tokyo")
  }
}

@target(erlang)
/// A directory that goes into a unit file unquoted. systemd would treat
/// whitespace, `%` and `$` specially there, so such a home directory is
/// refused instead of escaped.
pub fn check_directory(path: String) -> Result(String, String) {
  let acceptable =
    string.starts_with(path, "/")
    && !string.contains(path, " ")
    && !string.contains(path, "%")
    && !string.contains(path, "$")
    && !string.contains(path, "\"")
    && !string.contains(path, "'")
    && !string.contains(path, "\\")
    && !string.contains(path, "\n")
  use <- bool.guard(
    when: !acceptable,
    return: Error(
      "cannot schedule with the path "
      <> path
      <> ": it must be absolute and have no whitespace, %, $ or quotes",
    ),
  )
  Ok(path)
}

@target(erlang)
const name_chars =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"

@target(erlang)
const calendar_chars =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 :*,./~+-"

@target(erlang)
const zone_chars =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_/+-"

@target(erlang)
/// How long a precheck command may be. It is a guard, not a program; a longer
/// one belongs in a script it calls.
const precheck_limit = 4000

@target(erlang)
/// A precheck is stored in a file of its own and run by `/bin/sh`, so it needs
/// no escaping; it only has to be there.
pub fn check_precheck(command: String) -> Result(String, String) {
  let trimmed = string.trim(command)
  use <- bool.guard(
    when: trimmed == "",
    return: Error("precheck must not be empty; leave it out to always run"),
  )
  use <- bool.guard(
    when: string.length(trimmed) > precheck_limit,
    return: Error(
      "precheck must be at most "
      <> int.to_string(precheck_limit)
      <> " characters; put a longer one in a script",
    ),
  )
  Ok(trimmed)
}

@target(erlang)
fn only(text: String, allowed: String) -> Bool {
  let allowed = string.to_graphemes(allowed)
  list.all(string.to_graphemes(text), list.contains(allowed, _))
}

@target(erlang)
/// The calendar as `OnCalendar=` reads it.
pub fn on_calendar(spec: Spec) -> String {
  case spec.timezone {
    Some(zone) -> spec.at <> " " <> zone
    None -> spec.at
  }
}

// --- Rendering --------------------------------------------------------------

@target(erlang)
fn task_directory(layout: Layout, name: String) -> String {
  layout.state_dir <> "/" <> name
}

@target(erlang)
/// The `.timer` unit. `period` is the shortest gap in seconds between two
/// elapses of the calendar, as `period_of` reads it from systemd; it sizes the
/// random delay. `None` (systemd did not say) leaves the delay out.
pub fn timer_unit(spec: Spec, period: Option(Int)) -> String {
  let spread = case option.then(period, randomized_delay) {
    Some(delay) -> [
      // Schedules on the same calendar would otherwise all start on the same
      // second. The delay is fixed per timer (a hash of the machine and the
      // unit), so each keeps its exact period and only its phase moves.
      "RandomizedDelaySec=" <> int.to_string(delay),
      "FixedRandomDelay=true",
      // The default accuracy of a minute would coalesce the timers again
      // after the delay has spread them.
      "AccuracySec=1s",
    ]
    None -> []
  }
  string.join(
    list.flatten([
      [
        "[Unit]",
        "Description=glanty scheduled task " <> spec.name,
        "",
        "[Timer]",
        "OnCalendar=" <> on_calendar(spec),
      ],
      spread,
      [
        // A run missed while the machine was off happens once at boot.
        "Persistent=true",
        "Unit=" <> unit_name(spec.name) <> ".service",
        "",
        "[Install]",
        "WantedBy=timers.target",
        "",
      ],
    ]),
    "\n",
  )
}

@target(erlang)
/// The longest random delay, in seconds, whatever the period. A daily brief
/// may start a few minutes late; it should not start half an hour late.
const delay_cap = 300

@target(erlang)
/// The random delay for a calendar that elapses every `period` seconds: a
/// fifth of the period, at most `delay_cap`. A fifth keeps a run well inside
/// its own period (a two-minute job starts within 24 s of its time) while
/// still pulling apart jobs that share a minute. Under 5 s there is none.
pub fn randomized_delay(period: Int) -> Option(Int) {
  case int.min(period / 5, delay_cap) {
    delay if delay >= 1 -> Some(delay)
    _ -> None
  }
}

@target(erlang)
/// The shortest gap, in seconds, between the elapses that `systemd-analyze
/// calendar --iterations=N` lists. It reads the UTC timestamps (lines ending
/// in `UTC`: the `(in UTC):` lines, or every elapse line on a host in UTC), so
/// the host's zone and daylight saving do not matter. `None` when fewer than
/// two distinct elapses are listed.
pub fn period_of(analysis: String) -> Option(Int) {
  let elapses =
    analysis
    |> string.split("\n")
    |> list.filter_map(utc_seconds)
    |> list.unique
    |> list.sort(int.compare)
  let gaps = case elapses {
    [_, ..rest] -> list.map2(elapses, rest, fn(a, b) { b - a })
    [] -> []
  }
  gaps
  |> list.reduce(int.min)
  |> option.from_result
}

@target(erlang)
/// `... 2026-11-17 23:00:00 UTC` as seconds since the epoch.
fn utc_seconds(line: String) -> Result(Int, Nil) {
  case list.reverse(string.split(string.trim(line), " ")) {
    ["UTC", time, date, ..] -> {
      use #(year, month, day) <- result.try(case string.split(date, "-") {
        [y, m, d] -> numbers(y, m, d)
        _ -> Error(Nil)
      })
      use #(hour, minute, second) <- result.try(case string.split(time, ":") {
        [h, m, s] -> numbers(h, m, s)
        _ -> Error(Nil)
      })
      let days = days_from_civil(year, month, day)
      Ok(days * 86_400 + hour * 3600 + minute * 60 + second)
    }
    _ -> Error(Nil)
  }
}

@target(erlang)
fn numbers(a: String, b: String, c: String) -> Result(#(Int, Int, Int), Nil) {
  use a <- result.try(int.parse(a))
  use b <- result.try(int.parse(b))
  use c <- result.try(int.parse(c))
  Ok(#(a, b, c))
}

@target(erlang)
/// Days since 1970-01-01 of a Gregorian date (Howard Hinnant's
/// `days_from_civil`), for the years systemd lists (after 1970).
fn days_from_civil(year: Int, month: Int, day: Int) -> Int {
  let year = case month <= 2 {
    True -> year - 1
    False -> year
  }
  let era = year / 400
  let year_of_era = year - era * 400
  let month_from_march = case month > 2 {
    True -> month - 3
    False -> month + 9
  }
  let day_of_year = { 153 * month_from_march + 2 } / 5 + day - 1
  let day_of_era =
    year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year
  era * 146_097 + day_of_era - 719_468
}

@target(erlang)
/// The `.service` unit: a oneshot that runs the agent as a task.
pub fn service_unit(spec: Spec, layout: Layout) -> String {
  let directory = task_directory(layout, spec.name)
  let environment_file = case layout.env_file {
    Some(file) -> ["EnvironmentFile=" <> file]
    None -> []
  }
  let wrapper = case layout.wrapper {
    Some(wrapper) -> ["Environment=GLANTY_SHELL_WRAPPER=" <> wrapper]
    None -> []
  }
  let providers = case layout.providers {
    Some(file) -> ["Environment=GLANTY_PROVIDERS_CONFIG=" <> file]
    None -> []
  }
  string.join(
    list.flatten([
      [
        "[Unit]",
        "Description=glanty scheduled task " <> spec.name,
        "",
        "[Service]",
        "Type=oneshot",
        "WorkingDirectory=" <> layout.work_dir,
        // Task mode names the conversation after the task, so this is the
        // schedule's own session; every run adds to it.
        "Environment=GLANTY_TASK=" <> session_name(spec.name),
        "Environment=GLANTY_EPHEMERAL=0",
        "Environment=GLANTY_HISTORY_DIR=" <> layout.history_dir,
        "Environment=GLANTY_NOTIFY=" <> notify_word(spec.notify),
      ],
      wrapper,
      providers,
      environment_file,
      [
        // A run that hangs on a model call must not hold back the next one.
        "TimeoutStartSec=" <> timeout,
        "ExecStart=/bin/sh " <> directory <> "/run.sh",
        "",
      ],
    ]),
    "\n",
  )
}

@target(erlang)
/// What `GLANTY_NOTIFY` is set to for a notify choice.
pub fn notify_word(notify: settings.Notify) -> String {
  case notify {
    settings.Never -> "off"
    settings.OnFailure -> "failure"
    settings.OnResult -> "result"
    settings.OnEither -> "always"
  }
}

@target(erlang)
/// The script the service runs. The prompt lives in a file of its own, so
/// quotes, `%` and newlines in it need no escaping anywhere.
pub fn runner(spec: Spec, layout: Layout) -> String {
  let directory = task_directory(layout, spec.name)
  let gate = case spec.precheck {
    Some(_) -> precheck_gate(directory, layout.wrapper)
    None -> ""
  }
  // Messages carry no time of their own, so each run says when it was, which
  // is also what a later search over the session finds it by.
  gate
  <> "GLANTY_PROMPT=\"[Scheduled run "
  <> spec.name
  <> " at $(date '+%Y-%m-%d %H:%M %Z')]\n$(cat "
  <> shell_quote(directory <> "/prompt")
  <> ")\"\nexport GLANTY_PROMPT\nexec "
  <> shell_quote(layout.agent)
  <> "\n"
}

@target(erlang)
/// The head of `run.sh` for a schedule with a precheck. The command is read
/// from a file of its own, like the prompt, and runs where the run's
/// `run_shell` would: through the wrapper of a sandboxed registrant, else
/// `/bin/sh`. It ends the script unless the precheck exits 0.
fn precheck_gate(directory: String, wrapper: Option(String)) -> String {
  let run = case wrapper {
    Some(wrapper) -> shell_quote(wrapper) <> " \"$precheck\""
    None -> "/bin/sh -c \"$precheck\""
  }
  "precheck=$(cat "
  <> shell_quote(directory <> "/precheck")
  <> ")\n"
  <> run
  <> "\nstatus=$?\n"
  <> "case $status in\n"
  <> "  0) ;;\n"
  <> "  1) echo 'precheck: nothing to do; the model was not called' >&2; exit 0 ;;\n"
  <> "  *) echo \"precheck failed with status $status; the model was not called\" >&2; exit $status ;;\n"
  <> "esac\n"
}

@target(erlang)
/// Quote a word for `/bin/sh`.
pub fn shell_quote(word: String) -> String {
  "'" <> string.replace(word, "'", "'\\''") <> "'"
}

// --- The host ---------------------------------------------------------------

@target(erlang)
/// Where schedules live on this host, or why they cannot.
pub fn layout() -> Result(Layout, String) {
  use home <- result.try(case host.getenv("HOME") {
    "" -> Error("HOME is not set")
    home -> Ok(home)
  })
  let config = or_else(host.getenv("XDG_CONFIG_HOME"), home <> "/.config")
  let data = or_else(host.getenv("XDG_DATA_HOME"), home <> "/.local/share")
  use unit_dir <- result.try(check_directory(config <> "/systemd/user"))
  use state_dir <- result.try(check_directory(data <> "/glanty/schedules"))
  use agent <- result.try(find_agent())
  use env_file <- result.try(case host.getenv("GLANTY_SCHEDULE_ENV_FILE") {
    "" -> Ok(None)
    file -> check_directory(file) |> result.map(Some)
  })
  use work_dir <- result.try(
    simplifile.current_directory()
    |> result.map_error(fn(error) {
      "cannot read the working directory: " <> simplifile.describe_error(error)
    })
    |> result.try(check_directory),
  )
  use history_dir <- result.try(
    absolute(settings.history_directory(), work_dir) |> check_directory,
  )
  use wrapper <- result.try(case host.getenv("GLANTY_SHELL_WRAPPER") {
    "" -> Ok(None)
    wrapper -> check_directory(wrapper) |> result.map(Some)
  })
  use providers <- result.try(
    case string.trim(host.getenv("GLANTY_PROVIDERS_CONFIG")) {
      "" -> Ok(None)
      file -> check_directory(file) |> result.map(Some)
    },
  )
  Ok(Layout(
    unit_dir:,
    state_dir:,
    agent:,
    env_file:,
    history_dir:,
    work_dir:,
    wrapper:,
    providers:,
  ))
}

@target(erlang)
fn absolute(path: String, base: String) -> String {
  use <- bool.guard(when: string.starts_with(path, "/"), return: path)
  base <> "/" <> string.remove_prefix(path, "./")
}

@target(erlang)
/// Run a command on the host. `workspace.run_shell` would send it through
/// `GLANTY_SHELL_WRAPPER`, into the sandbox, where there is no systemd to
/// register with; the schedule has to be made outside it.
fn host_shell(command: String, limit: Int) -> Result(String, String) {
  use #(status, raw) <- result.try(run_host_raw(command, limit))
  let output = bytes.to_text(raw)
  case status {
    0 -> Ok(output)
    _ ->
      Error(
        "command exited with status " <> int.to_string(status) <> "\n" <> output,
      )
  }
}

@target(erlang)
@external(erlang, "glanty_agent_ffi", "run_host")
fn run_host_raw(command: String, limit: Int) -> Result(#(Int, BitArray), String)

@target(erlang)
fn find_agent() -> Result(String, String) {
  case host.getenv("GLANTY_AGENT_BIN") {
    "" ->
      case host_shell("command -v glanty-agent", 10_000) {
        Ok(path) -> Ok(string.trim(path))
        Error(_) ->
          Error(
            "cannot find glanty-agent on PATH; set GLANTY_AGENT_BIN to its path",
          )
      }
    path -> Ok(path)
  }
}

@target(erlang)
fn or_else(value: String, default: String) -> String {
  case value {
    "" -> default
    given -> given
  }
}

@target(erlang)
fn systemctl(arguments: String) -> Result(String, String) {
  // A system service running as the user has no XDG_RUNTIME_DIR, and without
  // it `systemctl --user` cannot find the user's manager. With lingering that
  // manager is up, at the usual place.
  host_shell(
    "export XDG_RUNTIME_DIR=\"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}\"; systemctl --user "
      <> arguments,
    30_000,
  )
}

@target(erlang)
fn file_error(path: String) -> fn(simplifile.FileError) -> String {
  fn(error) { path <> ": " <> simplifile.describe_error(error) }
}

@target(erlang)
/// Register a schedule, replacing one of the same name. The result says when
/// it fires next.
pub fn register(spec: Spec) -> Result(String, String) {
  use _ <- result.try(check_name(spec.name))
  use _ <- result.try(check_calendar(spec.at))
  use _ <- result.try(case spec.timezone {
    Some(zone) -> check_timezone(zone) |> result.map(fn(_) { Nil })
    None -> Ok(Nil)
  })
  use _ <- result.try(case string.trim(spec.prompt) {
    "" -> Error("prompt must not be empty")
    _ -> Ok(Nil)
  })
  use precheck <- result.try(case spec.precheck {
    Some(command) -> check_precheck(command) |> result.map(Some)
    None -> Ok(None)
  })
  let spec = Spec(..spec, precheck:)
  use layout <- result.try(layout())
  // systemd's own parser decides whether the calendar means anything, and says
  // when it would fire.
  use analysis <- result.try(
    host_shell(
      // Several elapses, in the C locale: `period_of` reads the gap between
      // them to size the timer's random delay.
      "LC_ALL=C systemd-analyze calendar --iterations=5 "
        <> shell_quote(on_calendar(spec)),
      10_000,
    )
    |> result.map_error(fn(reason) {
      "systemd does not accept that calendar: " <> string.trim(reason)
    }),
  )
  let directory = task_directory(layout, spec.name)
  let unit = unit_name(spec.name)
  let service_path = layout.unit_dir <> "/" <> unit <> ".service"
  let timer_path = layout.unit_dir <> "/" <> unit <> ".timer"
  let replaced = simplifile.is_file(timer_path) == Ok(True)
  use _ <- result.try(
    simplifile.create_directory_all(layout.unit_dir)
    |> result.map_error(file_error(layout.unit_dir)),
  )
  use _ <- result.try(
    simplifile.create_directory_all(directory)
    |> result.map_error(file_error(directory)),
  )
  use _ <- result.try(
    simplifile.create_directory_all(layout.history_dir)
    |> result.map_error(file_error(layout.history_dir)),
  )
  use _ <- result.try(write(directory <> "/prompt", spec.prompt))
  let precheck_path = directory <> "/precheck"
  use _ <- result.try(case spec.precheck {
    Some(command) -> write(precheck_path, command <> "\n")
    // A replaced schedule that had one must not leave it lying around.
    None ->
      simplifile.delete_all([precheck_path])
      |> result.map_error(file_error(precheck_path))
  })
  use _ <- result.try(write(directory <> "/run.sh", runner(spec, layout)))
  use _ <- result.try(write(service_path, service_unit(spec, layout)))
  let period = period_of(analysis)
  use _ <- result.try(write(timer_path, timer_unit(spec, period)))
  use _ <- result.try(systemctl("daemon-reload"))
  use _ <- result.try(systemctl("enable --now " <> unit <> ".timer"))
  // A restart picks up a changed calendar of a timer that was already running.
  use _ <- result.try(case replaced {
    True -> systemctl("restart " <> unit <> ".timer")
    False -> Ok("")
  })
  Ok(string.join(
    [
      case replaced {
        True -> "Replaced schedule " <> spec.name
        False -> "Registered schedule " <> spec.name
      },
      "OnCalendar=" <> on_calendar(spec),
      case option.then(period, randomized_delay) {
        Some(delay) ->
          "Each run starts up to "
          <> int.to_string(delay)
          <> " s after its time (a fixed offset per schedule)."
        None -> "Each run starts at its time."
      },
      case spec.precheck {
        Some(_) ->
          "Precheck: exit 0 runs the model, 1 ends the run quietly, any other status fails it."
        None -> "No precheck: every run calls the model."
      },
      string.trim(analysis),
      "Every run adds to the session "
        <> session_name(spec.name)
        <> ", which search_schedule_history reads. The output is also in the journal: journalctl --user -u "
        <> unit
        <> ".service",
      ..linger_warning()
    ],
    "\n",
  ))
}

@target(erlang)
fn write(path: String, contents: String) -> Result(Nil, String) {
  simplifile.write(to: path, contents: contents)
  |> result.map_error(file_error(path))
}

@target(erlang)
/// A user's timers stop with their last login unless lingering is on.
fn linger_warning() -> List(String) {
  let answer =
    result.unwrap(
      host_shell(
        "loginctl show-user \"$(id -un)\" --property=Linger --value",
        10_000,
      ),
      "",
    )
  case string.trim(answer) {
    "no" -> [
      "Warning: lingering is off, so this only fires while you are logged in. Run `loginctl enable-linger` to keep it running.",
    ]
    _ -> []
  }
}

@target(erlang)
/// Remove a schedule. Its session is kept, so what it did can still be read.
pub fn cancel(name: String) -> Result(String, String) {
  use _ <- result.try(check_name(name))
  use layout <- result.try(layout())
  let unit = unit_name(name)
  let timer_path = layout.unit_dir <> "/" <> unit <> ".timer"
  use _ <- result.try(case simplifile.is_file(timer_path) {
    Ok(True) -> Ok(Nil)
    _ -> Error("no schedule named " <> name)
  })
  // Stop first: a failure to stop (it was never loaded) must not keep the
  // files from going.
  let _stopped = result.is_ok(systemctl("disable --now " <> unit <> ".timer"))
  let directory = task_directory(layout, name)
  use _ <- result.try(
    simplifile.delete_all([
      timer_path,
      layout.unit_dir <> "/" <> unit <> ".service",
      directory <> "/prompt",
      directory <> "/precheck",
      directory <> "/run.sh",
    ])
    |> result.map_error(file_error(directory)),
  )
  use _ <- result.try(systemctl("daemon-reload"))
  Ok("Cancelled schedule " <> name)
}

@target(erlang)
/// The schedules on this host, with when each fires next.
pub fn list_all() -> Result(String, String) {
  use layout <- result.try(layout())
  let names =
    simplifile.read_directory(layout.unit_dir)
    |> result.map(fn(files) {
      files
      |> list.filter(fn(file) {
        string.starts_with(file, prefix) && string.ends_with(file, ".timer")
      })
      |> list.map(fn(file) {
        file |> string.drop_start(string.length(prefix)) |> string.drop_end(6)
      })
      |> list.sort(string.compare)
    })
    |> result.unwrap([])
  case names {
    [] -> Ok("No schedules.")
    names -> {
      let lines = list.map(names, fn(name) { describe(layout, name) })
      let upcoming =
        systemctl("list-timers --all --no-pager '" <> prefix <> "*'")
        |> result.unwrap("")
      Ok(string.join(lines, "\n") <> "\n\n" <> string.trim(upcoming))
    }
  }
}

@target(erlang)
fn describe(layout: Layout, name: String) -> String {
  let timer =
    simplifile.read(layout.unit_dir <> "/" <> unit_name(name) <> ".timer")
    |> result.unwrap("")
  let calendar =
    timer
    |> string.split("\n")
    |> list.find_map(fn(line) {
      string.split_once(line, "OnCalendar=")
      |> result.map(fn(pair) { pair.1 })
    })
    |> result.unwrap("?")
  let prompt =
    simplifile.read(task_directory(layout, name) <> "/prompt")
    |> result.unwrap("")
    |> string.trim
    |> string.replace("\n", " ")
  let precheck = case
    simplifile.read(task_directory(layout, name) <> "/precheck")
  {
    Ok(command) -> "  [precheck: " <> shorten(string.trim(command), 60) <> "]"
    Error(_) -> ""
  }
  name <> "  " <> calendar <> "  " <> shorten(prompt, 80) <> precheck
}

@target(erlang)
fn shorten(text: String, limit: Int) -> String {
  use <- bool.guard(when: string.length(text) <= limit, return: text)
  string.slice(text, 0, limit) <> "..."
}

// --- Tools ------------------------------------------------------------------

@target(erlang)
/// The tools that register, list, cancel and read back schedules.
///
/// An unattended run gets only the two that read: a run that could register
/// schedules could register itself again, and nobody would be there to notice.
pub fn tools() -> List(runtime.Tool) {
  case unattended() {
    True -> [list_schedules(), search_schedule_history()]
    False -> [
      schedule_task(),
      list_schedules(),
      cancel_schedule(),
      search_schedule_history(),
    ]
  }
}

@target(erlang)
/// Whether this process is a scheduled run (`GLANTY_TASK` is set).
fn unattended() -> Bool {
  string.trim(host.getenv("GLANTY_TASK")) != ""
}

@target(erlang)
/// How many messages of a schedule's session one search returns when the model
/// does not say.
const history_limit = 5

@target(erlang)
fn search_schedule_history() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "search_schedule_history",
      description: "Read the past runs of a schedule registered with schedule_task. Each run is a message with the prompt, headed by when it ran, followed by the tool calls and the answer. All words in `query` must appear in a message (case-insensitive); leave `query` out to get the newest messages. Returns the newest first, each with its message number. Use it to see what an earlier run found or said, for example to compare with it.",
      parameters: "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"The schedule's name, as list_schedules shows it.\"},\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"name\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(parse(arguments))
      use name <- result.try(required_text(arguments, "name"))
      use query <- result.try(optional_text(arguments, "query"))
      use limit <- result.try(optional_int(arguments, "limit"))
      read_history(
        string.trim(name),
        option.unwrap(query, ""),
        option.unwrap(limit, history_limit),
      )
      |> result.map_error(core.ToolFailed)
    },
  )
}

@target(erlang)
/// Search the session of schedule `name` for messages with every word of
/// `query`. The history directory is this agent's own, which is where the
/// runs wrote.
pub fn read_history(
  name: String,
  query: String,
  limit: Int,
) -> Result(String, String) {
  read_history_in(settings.history_directory(), name, query, limit)
}

@target(erlang)
/// `read_history` over the history directory `directory`.
pub fn read_history_in(
  directory: String,
  name: String,
  query: String,
  limit: Int,
) -> Result(String, String) {
  use name <- result.try(check_name(name))
  let store = history.jsonl_named(directory, session_name(name))
  use session <- result.try(store.load())
  case session.messages {
    [] -> Error("no runs of " <> name <> " are stored yet")
    messages -> Ok(history_search.search(messages, query, limit))
  }
}

@target(erlang)
fn schedule_task() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "schedule_task",
      description: "Register a recurring unattended run of this agent as a systemd user timer. At each time the prompt is run on its own, with these same tools, and the answer goes to the journal (and to Telegram when notify says so). The same name replaces an earlier schedule. This lasts until cancel_schedule and survives reboots, so confirm the time and the prompt with the user before registering. The prompt must be self-contained: nobody is there to answer questions. A frequent schedule that usually finds nothing to do should get a precheck, so the model is not woken for nothing.",
      parameters: "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Letters, digits, - and _.\"},\"at\":{\"type\":\"string\",\"description\":\"A systemd calendar expression: 08:00 (daily), Sun 20:00 (weekly), *-*-01 09:00 (monthly), *:0/15 (every 15 minutes).\"},\"prompt\":{\"type\":\"string\"},\"timezone\":{\"type\":\"string\",\"description\":\"IANA name such as Asia/Tokyo. Default: this machine's.\"},\"notify\":{\"type\":\"string\",\"enum\":[\"never\",\"failure\",\"always\"],\"description\":\"Telegram notification. Default never.\"},\"precheck\":{\"type\":\"string\",\"description\":\"Optional shell command run before the model, in the same working directory and sandbox. Exit 0: run the model. Exit 1: nothing to do; the run ends quietly, without calling the model or notifying. Any other status: the run fails without calling the model. Example: test -n \\\"$(find inbox -newer .seen)\\\"\"}},\"required\":[\"name\",\"at\",\"prompt\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(parse(arguments))
      use name <- result.try(required_text(arguments, "name"))
      use at <- result.try(required_text(arguments, "at"))
      use prompt <- result.try(required_text(arguments, "prompt"))
      use timezone <- result.try(optional_text(arguments, "timezone"))
      use notify <- result.try(optional_text(arguments, "notify"))
      use precheck <- result.try(optional_text(arguments, "precheck"))
      use notify <- result.try(case notify {
        None | Some("never") -> Ok(settings.Never)
        Some("failure") -> Ok(settings.OnFailure)
        Some("always") -> Ok(settings.OnEither)
        Some(_) ->
          Error(core.InvalidArguments("notify must be never, failure or always"))
      })
      register(Spec(
        name: string.trim(name),
        at: string.trim(at),
        timezone: timezone,
        prompt: prompt,
        notify: notify,
        precheck: precheck,
      ))
      |> result.map_error(core.ToolFailed)
    },
  )
}

@target(erlang)
fn list_schedules() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "list_schedules",
      description: "List the schedules registered with schedule_task, with the calendar, the prompt and when each runs next.",
      parameters: "{\"type\":\"object\",\"properties\":{}}",
    ),
    run: fn(_) { list_all() |> result.map_error(core.ToolFailed) },
  )
}

@target(erlang)
fn cancel_schedule() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "cancel_schedule",
      description: "Stop and remove a schedule registered with schedule_task. Its stored conversation is kept.",
      parameters: "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(parse(arguments))
      use name <- result.try(required_text(arguments, "name"))
      cancel(string.trim(name)) |> result.map_error(core.ToolFailed)
    },
  )
}

@target(erlang)
fn parse(arguments: String) -> Result(glanty_value.Value, core.ToolFailure) {
  glanty_value.parse(arguments)
  |> result.map_error(core.InvalidArguments)
}

@target(erlang)
fn lookup(
  arguments: glanty_value.Value,
  name: String,
) -> Result(Option(glanty_value.Value), core.ToolFailure) {
  case arguments {
    glanty_value.Object(entries) ->
      case list.key_find(entries, name) {
        Ok(glanty_value.Null) | Error(Nil) -> Ok(None)
        Ok(value) -> Ok(Some(value))
      }
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}

@target(erlang)
fn required_text(
  arguments: glanty_value.Value,
  name: String,
) -> Result(String, core.ToolFailure) {
  case optional_text(arguments, name) {
    Ok(Some(text)) -> Ok(text)
    Ok(None) -> Error(core.InvalidArguments("missing field " <> name))
    Error(failure) -> Error(failure)
  }
}

@target(erlang)
fn optional_text(
  arguments: glanty_value.Value,
  name: String,
) -> Result(Option(String), core.ToolFailure) {
  use value <- result.try(lookup(arguments, name))
  case value {
    None -> Ok(None)
    Some(glanty_value.Text(text)) -> Ok(Some(text))
    Some(_) -> Error(core.InvalidArguments(name <> " must be a string"))
  }
}

@target(erlang)
fn optional_int(
  arguments: glanty_value.Value,
  name: String,
) -> Result(Option(Int), core.ToolFailure) {
  use value <- result.try(lookup(arguments, name))
  case value {
    None -> Ok(None)
    Some(glanty_value.Integer(number)) -> Ok(Some(number))
    Some(_) -> Error(core.InvalidArguments(name <> " must be an integer"))
  }
}
