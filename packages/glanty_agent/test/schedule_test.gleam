@target(erlang)
import glanty/core
@target(erlang)
import glanty_agent/history
@target(erlang)
import glanty_agent/schedule.{Layout, Spec}
@target(erlang)
import glanty_agent/settings
@target(erlang)
import glanty_agent/workspace
@target(erlang)
import gleam/int
@target(erlang)
import gleam/option.{None, Some}
@target(erlang)
import gleam/string
@target(erlang)
import simplifile

@target(erlang)
fn spec() -> schedule.Spec {
  Spec(
    name: "brief",
    at: "08:00",
    timezone: Some("Asia/Tokyo"),
    prompt: "summarize \"today\" 100%",
    notify: settings.OnFailure,
    precheck: None,
  )
}

@target(erlang)
fn layout() -> schedule.Layout {
  Layout(
    unit_dir: "/home/u/.config/systemd/user",
    state_dir: "/home/u/.local/share/glanty/schedules",
    agent: "/nix/store/x/bin/glanty-agent",
    env_file: Some("/run/secrets/glanty-env"),
    history_dir: "/home/u/.local/share/glanty/.glanty",
    work_dir: "/home/u/.local/share/glanty",
    wrapper: Some("/run/current-system/sw/bin/glanty-sandbox-sh"),
    providers: Some("/etc/glanty/providers.json"),
  )
}

@target(erlang)
pub fn names_are_letters_digits_dash_and_underscore_test() {
  assert schedule.check_name("morning-brief_2") == Ok("morning-brief_2")
  assert schedule.check_name("") != Ok("")
  assert schedule.check_name("a b") != Ok("a b")
  assert schedule.check_name("../x") != Ok("../x")
  assert schedule.check_name("a\nExecStart=x") != Ok("a\nExecStart=x")
}

@target(erlang)
pub fn a_calendar_cannot_carry_a_newline_or_shell_syntax_test() {
  assert schedule.check_calendar("Sun 20:00") == Ok("Sun 20:00")
  assert schedule.check_calendar("*-*-01 09:00") == Ok("*-*-01 09:00")
  assert schedule.check_calendar("*:0/15") == Ok("*:0/15")
  assert schedule.check_calendar("08:00\n[Service]") != Ok("08:00\n[Service]")
  assert schedule.check_calendar("08:00; rm -rf ~") != Ok("08:00; rm -rf ~")
  assert schedule.check_calendar("  ") != Ok("")
}

@target(erlang)
pub fn a_time_zone_is_an_iana_name_test() {
  assert schedule.check_timezone("Asia/Tokyo") == Ok("Asia/Tokyo")
  assert schedule.check_timezone("Etc/GMT+9") == Ok("Etc/GMT+9")
  assert schedule.check_timezone("Asia/Tokyo\nx") != Ok("Asia/Tokyo\nx")
}

@target(erlang)
pub fn directories_with_systemd_specials_are_refused_test() {
  assert schedule.check_directory("/home/u/.config") == Ok("/home/u/.config")
  assert schedule.check_directory("/home/my user") != Ok("/home/my user")
  assert schedule.check_directory("/home/50%") != Ok("/home/50%")
  assert schedule.check_directory("relative") != Ok("relative")
}

@target(erlang)
pub fn the_timer_carries_the_calendar_and_catches_up_test() {
  let timer = schedule.timer_unit(spec(), Some(86_400))
  assert string.contains(timer, "OnCalendar=08:00 Asia/Tokyo\n")
  assert string.contains(timer, "Persistent=true\n")
  assert string.contains(timer, "Unit=glanty-sched-brief.service\n")
  assert string.contains(timer, "WantedBy=timers.target")
}

@target(erlang)
pub fn the_timer_spreads_runs_by_a_fixed_delay_test() {
  let timer = schedule.timer_unit(spec(), Some(600))
  assert string.contains(timer, "RandomizedDelaySec=120\n")
  assert string.contains(timer, "FixedRandomDelay=true\n")
  assert string.contains(timer, "AccuracySec=1s\n")
  // Without a period there is nothing to size the delay by.
  let plain = schedule.timer_unit(spec(), None)
  assert !string.contains(plain, "RandomizedDelaySec")
  assert !string.contains(plain, "AccuracySec")
}

@target(erlang)
pub fn the_delay_is_a_fifth_of_the_period_capped_test() {
  // Every two minutes: within 24 s, well inside the period.
  assert schedule.randomized_delay(120) == Some(24)
  assert schedule.randomized_delay(600) == Some(120)
  // Hourly and daily stop at five minutes.
  assert schedule.randomized_delay(3600) == Some(300)
  assert schedule.randomized_delay(86_400) == Some(300)
  assert schedule.randomized_delay(4) == None
}

@target(erlang)
const every_ten_minutes =
  "  Original form: *:0/10
Normalized form: *-*-* *:00/10:00
    Next elapse: Wed 2026-11-18 01:30:00 JST
       (in UTC): Tue 2026-11-17 16:30:00 UTC
       From now: 1min 7s left
   Iteration #2: Wed 2026-11-18 01:40:00 JST
       (in UTC): Tue 2026-11-17 16:40:00 UTC
       From now: 11min left
   Iteration #3: Wed 2026-11-18 01:50:00 JST
       (in UTC): Tue 2026-11-17 16:50:00 UTC
       From now: 21min left"

@target(erlang)
pub fn the_period_is_read_from_systemds_elapses_test() {
  assert schedule.period_of(every_ten_minutes) == Some(600)
  // Across a month and a year boundary, on a host in UTC (no "(in UTC)" line).
  let daily =
    "    Next elapse: Fri 2026-12-31 23:00:00 UTC
       From now: 6h left
   Iteration #2: Sat 2027-01-01 23:00:00 UTC
       From now: 1 day 6h left
   Iteration #3: Tue 2027-03-02 23:00:00 UTC"
  assert schedule.period_of(daily) == Some(86_400)
  // Leap day: 2028-02-28 to 2028-03-01 is two days.
  let leap =
    "       (in UTC): Mon 2028-02-28 00:00:00 UTC
       (in UTC): Wed 2028-03-01 00:00:00 UTC"
  assert schedule.period_of(leap) == Some(172_800)
  assert schedule.period_of("    Next elapse: Fri 2026-12-31 23:00:00 UTC")
    == None
  assert schedule.period_of("") == None
}

@target(erlang)
pub fn a_precheck_must_say_something_test() {
  assert schedule.check_precheck("  test -s inbox  ") == Ok("test -s inbox")
  assert schedule.check_precheck("   ") != Ok("")
  assert schedule.check_precheck(string.repeat("x", 4001)) != Ok("")
}

@target(erlang)
pub fn without_a_precheck_the_script_runs_the_model_directly_test() {
  let script = schedule.runner(spec(), layout())
  assert !string.contains(script, "precheck")
  assert string.starts_with(script, "GLANTY_PROMPT=")
}

@target(erlang)
pub fn a_precheck_is_read_from_a_file_and_runs_in_the_sandbox_test() {
  let checked = Spec(..spec(), precheck: Some("test -s inbox"))
  let script = schedule.runner(checked, layout())
  assert !string.contains(script, "test -s inbox")
  assert string.contains(
    script,
    "precheck=$(cat '/home/u/.local/share/glanty/schedules/brief/precheck')",
  )
  assert string.contains(
    script,
    "'/run/current-system/sw/bin/glanty-sandbox-sh' \"$precheck\"",
  )
  let plain = schedule.runner(checked, Layout(..layout(), wrapper: None))
  assert string.contains(plain, "/bin/sh -c \"$precheck\"")
}

@target(erlang)
/// Run the script `register` would write, with a stand-in agent that prints
/// `MODEL`, under a precheck that exits `status`.
fn run_gated(status: Int) -> Result(String, String) {
  let root = "build/schedule_precheck_test"
  let _ = simplifile.delete(root)
  let directory = root <> "/schedules/brief"
  let assert Ok(Nil) = simplifile.create_directory_all(directory)
  let assert Ok(Nil) = simplifile.write(directory <> "/prompt", "hi")
  let assert Ok(Nil) =
    simplifile.write(directory <> "/precheck", "exit " <> int.to_string(status))
  let agent = root <> "/agent"
  let assert Ok(Nil) =
    simplifile.write(agent, "#!/bin/sh\necho MODEL \"$GLANTY_PROMPT\"\n")
  let assert Ok(Nil) = simplifile.set_permissions_octal(agent, 0o755)
  let layout =
    Layout(
      ..layout(),
      state_dir: root <> "/schedules",
      agent: "./" <> agent,
      wrapper: None,
    )
  let script =
    schedule.runner(Spec(..spec(), precheck: Some("ignored")), layout)
  let assert Ok(Nil) = simplifile.write(root <> "/run.sh", script)
  workspace.run_shell("/bin/sh " <> root <> "/run.sh 2>&1", 10_000)
}

@target(erlang)
pub fn the_precheck_status_decides_whether_the_model_runs_test() {
  let assert Ok(ran) = run_gated(0)
  assert string.contains(ran, "MODEL [Scheduled run brief at ")
  // 1: nothing to do. A success, and the model is never started.
  let assert Ok(skipped) = run_gated(1)
  assert !string.contains(skipped, "MODEL")
  assert string.contains(skipped, "nothing to do")
  // Anything else: the precheck broke, which is a failure, still no model.
  let assert Error(broken) = run_gated(127)
  assert string.contains(broken, "status 127")
  assert !string.contains(broken, "MODEL")
}

@target(erlang)
pub fn without_a_time_zone_the_calendar_is_left_alone_test() {
  assert schedule.on_calendar(Spec(..spec(), timezone: None)) == "08:00"
}

@target(erlang)
pub fn the_service_is_a_oneshot_task_run_test() {
  let service = schedule.service_unit(spec(), layout())
  assert string.contains(service, "Type=oneshot\n")
  assert string.contains(service, "Environment=GLANTY_TASK=sched-brief\n")
  assert string.contains(service, "Environment=GLANTY_EPHEMERAL=0\n")
  assert string.contains(service, "Environment=GLANTY_NOTIFY=failure\n")
  assert string.contains(
    service,
    "Environment=GLANTY_HISTORY_DIR=/home/u/.local/share/glanty/.glanty\n",
  )
  assert string.contains(service, "EnvironmentFile=/run/secrets/glanty-env\n")
  assert string.contains(
    service,
    "ExecStart=/bin/sh /home/u/.local/share/glanty/schedules/brief/run.sh",
  )
  assert string.contains(service, "TimeoutStartSec=30min\n")
}

@target(erlang)
pub fn no_environment_file_means_no_line_for_it_test() {
  let service =
    schedule.service_unit(spec(), Layout(..layout(), env_file: None))
  assert !string.contains(service, "EnvironmentFile")
}

@target(erlang)
pub fn the_prompt_is_read_from_a_file_not_written_into_the_script_test() {
  let script = schedule.runner(spec(), layout())
  assert !string.contains(script, "100%")
  assert string.contains(
    script,
    "$(cat '/home/u/.local/share/glanty/schedules/brief/prompt')",
  )
  assert string.contains(script, "exec '/nix/store/x/bin/glanty-agent'")
}

@target(erlang)
pub fn shell_quoting_survives_a_single_quote_test() {
  assert schedule.shell_quote("it's") == "'it'\\''s'"
}

@target(erlang)
pub fn past_runs_are_read_back_from_the_schedules_session_test() {
  let directory = "build/schedule_history_test"
  let _ = simplifile.delete(directory)
  let store = history.jsonl_named(directory, schedule.session_name("brief"))
  let assert Ok(Nil) =
    store.save(
      core.Session(
        [
          core.UserMessage(
            "[Scheduled run brief at 2026-11-12 08:00 JST]\nweather",
          ),
          core.AssistantMessage("Tokyo is sunny, 21 degrees", []),
          core.UserMessage(
            "[Scheduled run brief at 2026-11-13 08:00 JST]\nweather",
          ),
          core.AssistantMessage("Tokyo is rainy, 14 degrees", []),
        ],
        [],
      ),
    )
  let assert Ok(found) =
    schedule.read_history_in(directory, "brief", "sunny", 5)
  assert string.contains(found, "Tokyo is sunny")
  assert !string.contains(found, "rainy")
  // Without a query the newest come first.
  let assert Ok(latest) = schedule.read_history_in(directory, "brief", "", 1)
  assert string.contains(latest, "rainy")
  assert schedule.read_history_in(directory, "nothing", "x", 5)
    == Error("no runs of nothing are stored yet")
  assert schedule.read_history_in(directory, "../x", "x", 5) != Ok("")
}

@target(erlang)
pub fn a_run_tries_the_providers_its_registrant_does_test() {
  let service = schedule.service_unit(spec(), layout())
  assert string.contains(
    service,
    "Environment=GLANTY_PROVIDERS_CONFIG=/etc/glanty/providers.json\n",
  )
  let plain = schedule.service_unit(spec(), Layout(..layout(), providers: None))
  assert !string.contains(plain, "GLANTY_PROVIDERS_CONFIG")
}
