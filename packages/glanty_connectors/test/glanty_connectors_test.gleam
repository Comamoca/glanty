import glanty_connectors.{
  type Observation, Event, High, Low, Normal, Observation, State,
}
import glanty_connectors/anticipate
import glanty_connectors/calendar
import glanty_connectors/config
import glanty_connectors/digest
import glanty_connectors/github
import glanty_connectors/moneyforward
import glanty_connectors/nitter
import glanty_connectors/oauth
import glanty_connectors/plan
import glanty_connectors/remo
import glanty_connectors/snapshot
import glanty_connectors/spotify
import glanty_connectors/tasks
import glanty_connectors/tick
import glanty_connectors/time
import glanty_connectors/tweets
import glanty_llm.{HttpResponse}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

// 2026-11-12T00:00:00Z
const now = 1_794_441_600

fn ok(body: String) {
  fn(_) { Ok(HttpResponse(200, body)) }
}

fn run(poll, body) {
  glanty_connectors.run(poll, ok(body))
}

fn obs(id: String, mode, urgency) -> Observation {
  Observation("t", id, id, "", "", None, urgency, mode)
}

// --- time --------------------------------------------------------------------

pub fn time_round_trips_test() {
  assert time.parse("2026-11-12T00:00:00Z") == Ok(now)
  assert time.format(now) == "2026-11-12T00:00:00Z"
  assert time.parse("2026-11-12") == Ok(now)
}

pub fn time_applies_offsets_and_fractions_test() {
  assert time.parse("2026-11-12T09:00:00+09:00") == Ok(now)
  assert time.parse("2026-11-12T00:00:00.250Z") == Ok(now)
  assert time.parse("2026-11-11T19:00:00-05:00") == Ok(now)
}

pub fn time_rejects_garbage_test() {
  assert time.parse("tomorrow") == Error(Nil)
  assert time.parse("2026-13-40") == Error(Nil)
}

pub fn time_handles_leap_days_test() {
  assert time.format(1_709_164_800) == "2024-02-29T00:00:00Z"
  assert time.parse("2024-02-29") == Ok(1_709_164_800)
}

// --- run ---------------------------------------------------------------------

pub fn run_classifies_statuses_test() {
  let poll = github.poll("t", None)
  assert glanty_connectors.run(poll, fn(_) { Ok(HttpResponse(401, "")) })
    == Error(glanty_connectors.Unauthorized("github"))
  assert glanty_connectors.run(poll, fn(_) { Ok(HttpResponse(429, "")) })
    == Error(glanty_connectors.RateLimited("github"))
  assert glanty_connectors.run(poll, fn(_) { Ok(HttpResponse(500, "")) })
    == Error(glanty_connectors.Rejected("github", 500))
  assert glanty_connectors.run(poll, fn(_) { Error("down") })
    == Error(glanty_connectors.Unreachable("github", "down"))
}

pub fn run_reports_unreadable_bodies_test() {
  let assert Error(glanty_connectors.Malformed("github", _)) =
    run(github.poll("t", None), "not json")
}

// --- github ------------------------------------------------------------------

const notifications =
  "[{\"id\":\"9\",\"reason\":\"review_requested\",\"updated_at\":\"2026-11-11T23:00:00Z\",\"subject\":{\"title\":\"Fix it\",\"type\":\"PullRequest\",\"url\":\"https://api.github.com/repos/o/r/pulls/7\"},\"repository\":{\"full_name\":\"o/r\"}},{\"id\":\"10\",\"reason\":\"subscribed\",\"updated_at\":\"2026-11-11T22:00:00Z\",\"subject\":{\"title\":\"Chat\",\"type\":\"Issue\",\"url\":null},\"repository\":{\"full_name\":\"o/r\"}}]"

pub fn github_reads_notifications_test() {
  let assert Ok([first, second]) = run(github.poll("t", None), notifications)
  assert first.urgency == High
  assert first.url == "https://github.com/o/r/pull/7"
  assert first.title == "o/r: Fix it"
  assert first.id == "9@2026-11-11T23:00:00Z"
  assert second.urgency == Low
  assert second.mode == Event
}

pub fn github_since_goes_into_the_query_test() {
  let request = github.poll("t", Some(now)).request
  assert string.contains(request.url, "since=2026-11-12T00%3A00%3A00Z")
  assert list.contains(request.headers, #("authorization", "Bearer t"))
}

// --- calendar ----------------------------------------------------------------

const events =
  "{\"items\":[{\"id\":\"a\",\"summary\":\"Standup\",\"start\":{\"dateTime\":\"2026-11-12T10:00:00+09:00\"},\"location\":\"Room 1\"},{\"id\":\"b\",\"status\":\"cancelled\",\"start\":{\"date\":\"2026-11-12\"}},{\"id\":\"c\",\"summary\":\"Holiday\",\"start\":{\"date\":\"2026-11-13\"}}]}"

pub fn calendar_skips_cancelled_and_rates_urgency_test() {
  let assert Ok([standup, holiday]) =
    run(calendar.poll("t", "primary", now, 48), events)
  // 10:00 +09:00 is 01:00Z, an hour after `now`.
  assert standup.urgency == High
  assert standup.detail == "Room 1"
  assert standup.mode == State
  assert holiday.at == Some(now + 86_400)
  assert holiday.urgency == Normal
}

pub fn calendar_encodes_the_calendar_id_test() {
  let request = calendar.poll("t", "me@example.com", now, 24).request
  assert string.contains(request.url, "me%40example.com/events")
}

// --- tasks -------------------------------------------------------------------

const task_list =
  "{\"items\":[{\"id\":\"1\",\"title\":\"File taxes\",\"due\":\"2026-11-10T00:00:00.000Z\",\"notes\":\"line\\nbreak\"},{\"id\":\"2\",\"title\":\"Done\",\"status\":\"completed\"},{\"id\":\"3\",\"title\":\"Someday\"}]}"

pub fn tasks_flags_overdue_and_drops_completed_test() {
  let assert Ok([overdue, someday]) =
    run(tasks.poll("t", "@default", now), task_list)
  assert overdue.urgency == High
  assert string.starts_with(overdue.detail, "overdue")
  assert string.contains(overdue.detail, "line break")
  assert someday.urgency == Low
}

// --- spotify -----------------------------------------------------------------

pub fn spotify_reads_plays_test() {
  let body =
    "{\"items\":[{\"played_at\":\"2026-11-11T20:00:00Z\",\"track\":{\"id\":\"x\",\"name\":\"Song\",\"artists\":[{\"name\":\"A\"},{\"name\":\"B\"}],\"external_urls\":{\"spotify\":\"https://open.spotify.com/track/x\"}}}]}"
  let assert Ok([play]) = run(spotify.poll("t", None), body)
  assert play.title == "Song"
  assert play.detail == "A, B"
  assert play.id == "2026-11-11T20:00:00Z/x"
  assert play.urgency == Low
}

pub fn spotify_cursor_is_in_milliseconds_test() {
  let request = spotify.poll("t", Some(10)).request
  assert string.contains(request.url, "after=10000")
}

// --- nitter ------------------------------------------------------------------

const feed =
  "<?xml version=\"1.0\"?><rss><channel><title>x</title><item><title><![CDATA[Hello &amp; welcome]]></title><guid>g1</guid><link>https://n/x/status/1</link></item><item><title>RT by @x: other</title><guid>g2</guid><link>https://n/x/status/2</link></item></channel></rss>"

pub fn nitter_reads_items_test() {
  let assert Ok([first, second]) = nitter.parse(feed, "x")
  assert first.title == "@x: Hello & welcome"
  assert first.urgency == Normal
  assert first.id == "g1"
  assert second.urgency == Low
}

pub fn nitter_refuses_an_html_error_page_test() {
  assert nitter.parse("<html>busy</html>", "x") == Error("not an RSS document")
}

pub fn nitter_builds_the_feed_url_test() {
  assert nitter.poll("https://n.example/", "@jack").request.url
    == "https://n.example/jack/rss"
}

// --- remo --------------------------------------------------------------------

const devices =
  "[{\"id\":\"d\",\"name\":\"Living\",\"newest_events\":{\"te\":{\"val\":31.5,\"created_at\":\"2026-11-11T23:55:00Z\"},\"hu\":{\"val\":40,\"created_at\":\"2026-11-11T23:55:00Z\"}}}]"

pub fn remo_flags_a_hot_room_test() {
  let assert Ok([room]) =
    run(remo.devices("t", remo.default_thresholds()), devices)
  assert room.urgency == High
  assert room.title == "Living: temperature 31.5°C, humidity 40.0%"
}

const appliances =
  "[{\"id\":\"a\",\"nickname\":\"Aircon\",\"type\":\"AC\",\"settings\":{\"button\":\"power-off\",\"mode\":\"cool\",\"temp\":\"26\"}},{\"id\":\"m\",\"nickname\":\"Meter\",\"type\":\"EL_SMART_METER\",\"smart_meter\":{\"echonetlite_properties\":[{\"name\":\"measured_instantaneous\",\"val\":4200}]}},{\"id\":\"l\",\"nickname\":\"Light\",\"type\":\"LIGHT\"}]"

pub fn remo_reads_aircon_and_meter_test() {
  let assert Ok([ac, meter]) =
    run(remo.appliances("t", remo.default_thresholds()), appliances)
  assert ac.title == "Aircon: off"
  assert meter.title == "Meter: 4200 W now"
  assert meter.urgency == Normal
}

// --- oauth -------------------------------------------------------------------

pub fn oauth_google_puts_the_client_in_the_body_test() {
  let request =
    oauth.refresh_request(oauth.Google, oauth.Credentials("id", "sec", "rt"))
  assert string.contains(request.body, "client_secret=sec")
  assert string.contains(request.body, "grant_type=refresh_token")
}

pub fn oauth_spotify_uses_basic_auth_test() {
  let request =
    oauth.refresh_request(oauth.Spotify, oauth.Credentials("id", "sec", "rt"))
  assert list.contains(request.headers, #("authorization", "Basic aWQ6c2Vj"))
  assert !string.contains(request.body, "sec")
}

pub fn oauth_reads_a_rotated_refresh_token_test() {
  let assert Ok(token) =
    oauth.read_token(HttpResponse(
      200,
      "{\"access_token\":\"a\",\"expires_in\":100,\"refresh_token\":\"new\"}",
    ))
  assert oauth.rotated_or(token, "old") == "new"
  assert oauth.is_fresh(0, 100, 30)
  assert !oauth.is_fresh(0, 100, 50)
}

// --- digest ------------------------------------------------------------------

pub fn digest_drops_seen_events_but_never_states_test() {
  let seen =
    digest.remember(digest.new_seen(), [obs("a", Event, Low)], now, 1000)
  let kept =
    digest.fresh(
      [obs("a", Event, Low), obs("b", Event, Low), obs("a", State, Low)],
      seen,
    )
  assert list.map(kept, fn(o) { #(o.id, o.mode) })
    == [#("b", Event), #("a", State)]
}

pub fn digest_holds_when_only_background_state_remains_test() {
  let assert digest.Hold(_) =
    digest.decide([obs("a", State, Normal)], digest.NeverQuiet, now)
  let assert digest.Hold(_) = digest.decide([], digest.NeverQuiet, now)
}

pub fn digest_quiet_hours_let_only_urgent_through_test() {
  // now is 00:00Z; with +9h that is 09:00 local, so use a window that covers it.
  let quiet = digest.Quiet(8, 10, 540)
  assert digest.is_quiet(quiet, now)
  let assert digest.Hold(_) =
    digest.decide([obs("a", Event, Normal)], quiet, now)
  let assert digest.Wake([only]) =
    digest.decide([obs("a", Event, Normal), obs("b", Event, High)], quiet, now)
  assert only.id == "b"
}

pub fn digest_quiet_window_wraps_midnight_test() {
  let night = digest.Quiet(23, 7, 0)
  assert digest.is_quiet(night, now)
  assert !digest.is_quiet(night, now + 12 * 3600)
}

pub fn digest_ranks_urgent_then_soonest_test() {
  let early = Observation("t", "early", "e", "", "", Some(10), Normal, Event)
  let late = Observation("t", "late", "l", "", "", Some(20), Normal, Event)
  let urgent = Observation("t", "urgent", "u", "", "", Some(99), High, Event)
  assert list.map(digest.rank([late, urgent, early]), fn(o) { o.id })
    == ["urgent", "early", "late"]
}

pub fn digest_render_cuts_to_the_budget_and_says_so_test() {
  let many =
    list.map(["aaaa", "bbbb", "cccc", "dddd"], fn(i) { obs(i, Event, Low) })
  let text = digest.render(many, now, 40)
  assert string.contains(text, "more not shown")
  assert string.contains(text, "aaaa")
}

pub fn digest_fit_keeps_what_the_render_shows_test() {
  let many =
    list.map(["aaaa", "bbbb", "cccc", "dddd"], fn(i) { obs(i, Event, Low) })
  let #(kept, left) = digest.fit(many, now, 40)
  let text = digest.render(many, now, 40)
  assert kept != []
  assert left > 0
  assert left == 4 - list.length(kept)
  // Exactly the kept ones are in the text; the cut ones are not.
  assert list.all(kept, fn(o) { string.contains(text, o.id) })
  assert list.all(list.drop(many, list.length(kept)), fn(o) {
    !string.contains(text, o.id)
  })
}

pub fn digest_fit_keeps_everything_under_the_budget_test() {
  let few = [obs("a", Event, Low), obs("b", Event, Low)]
  assert digest.fit(few, now, 10_000) == #(few, 0)
}

pub fn digest_render_always_keeps_the_first_line_test() {
  let text = digest.render([obs("huge", Event, High)], now, 1)
  assert string.contains(text, "huge")
}

pub fn digest_seen_survives_a_round_trip_test() {
  let seen =
    digest.remember(digest.new_seen(), [obs("a", Event, Low)], now, 1000)
  assert digest.decode_seen(digest.encode_seen(seen)) == seen
  assert digest.decode_seen("garbage") == digest.new_seen()
}

pub fn digest_recognises_nothing_test() {
  assert digest.is_nothing(" NOTHING\n")
  assert !digest.is_nothing("Nothing much, but...")
}

// --- moneyforward ------------------------------------------------------------

const ledger =
  "\"計算対象\",\"日付\",\"内容\",\"金額（円）\",\"保有金融機関\",\"大項目\",\"中項目\",\"メモ\",\"振替\",\"ID\"\n\"1\",\"2026/11/10\",\"Cafe, Main St\",\"-1,200\",\"Bank\",\"食費\",\"カフェ\",\"\",\"0\",\"a1\"\n\"1\",\"2026/11/11\",\"Laptop\",\"-150,000\",\"Card\",\"趣味\",\"\",\"\",\"0\",\"a2\"\n\"0\",\"2026/11/11\",\"Ignored\",\"-99,999\",\"Card\",\"\",\"\",\"\",\"0\",\"a3\"\n\"1\",\"2026/11/01\",\"Salary\",\"300,000\",\"Bank\",\"収入\",\"\",\"\",\"0\",\"a4\"\n\"1\",\"2026/11/05\",\"To savings\",\"-50,000\",\"Bank\",\"\",\"\",\"\",\"1\",\"a5\""

pub fn money_reports_large_expenses_and_the_month_test() {
  let assert Ok([large, month]) = moneyforward.observe(ledger, now, 10_000)
  assert large.title == "Laptop ¥150,000"
  assert large.mode == Event
  // Not counted and transfers are out of the totals.
  assert month.title == "2026-11: spent ¥151,200, income ¥300,000"
  assert month.mode == State
}

pub fn money_rejects_other_csv_test() {
  assert moneyforward.observe("a,b\n1,2", now, 1)
    == Error("header lacks 日付 / 内容 / 金額: not a Money Forward ME export")
  assert moneyforward.observe("", now, 1) == Error("empty file")
}

// --- config and plan ---------------------------------------------------------

fn env(name: String) -> String {
  case name {
    "GH" -> "ghp"
    "R" -> "remo"
    "GID" | "GSEC" | "GREF" -> "g"
    _ -> ""
  }
}

const document =
  "{\"quiet\":{\"start\":23,\"end\":7,\"utc_offset_minutes\":540},\"google\":{\"client_id_env\":\"GID\",\"client_secret_env\":\"GSEC\",\"refresh_token_env\":\"GREF\"},\"sources\":[{\"type\":\"github\",\"token_env\":\"GH\"},{\"type\":\"calendar\"},{\"type\":\"nitter\",\"instance\":\"https://n\",\"handles\":[\"a\",\"b\"]},{\"type\":\"remo\",\"token_env\":\"R\",\"hot_above\":28},{\"type\":\"moneyforward\",\"csv_path\":\"/x.csv\"}]}"

pub fn config_parses_and_resolves_secrets_test() {
  let assert Ok(parsed) = config.parse(document, env)
  assert parsed.budget == 4000
  assert parsed.quiet == digest.Quiet(23, 7, 540)
  assert list.length(parsed.sources) == 5
  assert list.contains(parsed.sources, config.GitHub("ghp"))
}

pub fn an_empty_credential_only_switches_that_source_off_test() {
  let assert Ok(parsed) =
    config.parse(
      "{\"sources\":[{\"type\":\"github\",\"token_env\":\"NOPE\"},{\"type\":\"remo\",\"token_env\":\"R\"}]}",
      env,
    )
  assert list.length(parsed.sources) == 1
  assert parsed.warnings
    == ["github is switched off: environment variable NOPE is not set"]
}

pub fn empty_oauth_values_switch_off_the_sources_that_need_them_test() {
  let assert Ok(parsed) =
    config.parse(
      "{\"google\":{\"client_id_env\":\"GID\",\"client_secret_env\":\"EMPTY\",\"refresh_token_env\":\"GREF\"},\"sources\":[{\"type\":\"calendar\"},{\"type\":\"tasks\"},{\"type\":\"remo\",\"token_env\":\"R\"}]}",
      env,
    )
  assert list.length(parsed.sources) == 1
  assert parsed.google == None
  assert parsed.warnings
    == [
      "google is switched off: environment variable EMPTY is not set",
      "calendar is switched off: no google credentials",
      "tasks is switched off: no google credentials",
    ]
}

pub fn config_requires_google_for_calendar_test() {
  assert config.parse("{\"sources\":[{\"type\":\"calendar\"}]}", env)
    == Error("calendar and tasks need a \"google\" section")
}

pub fn config_rejects_unknown_sources_test() {
  assert config.parse("{\"sources\":[{\"type\":\"fax\"}]}", env)
    == Error("unknown source type: fax")
}

pub fn plan_skips_sources_without_a_token_test() {
  let assert Ok(parsed) = config.parse(document, env)
  let access = plan.Access(google: None, spotify: None)
  let #(jobs, problems) = plan.jobs(parsed, access, plan.no_cursors(), now)
  // github + 2 nitter + 2 remo + file; calendar dropped.
  assert list.length(jobs) == 6
  assert problems == ["calendar: no access token (refresh failed)"]
}

// --- tick --------------------------------------------------------------------

pub fn tick_isolates_a_failing_source_test() {
  let assert Ok(parsed) = config.parse(document, env)
  let access = plan.Access(google: Some("t"), spotify: None)
  let #(jobs, _) = plan.jobs(parsed, access, plan.no_cursors(), now)
  let send = fn(request: glanty_llm.HttpRequest) {
    case string.contains(request.url, "api.github.com") {
      True -> Ok(HttpResponse(200, notifications))
      False -> Error("offline")
    }
  }
  let collected = tick.collect(jobs, send, fn(_) { Ok(ledger) })
  // GitHub (2) + the ledger (2) survive; calendar, 2 nitter and 2 remo fail.
  assert list.length(collected.observations) == 4
  assert list.length(collected.problems) == 5
}

pub fn tick_wakes_with_a_prompt_and_holds_when_seen_test() {
  let assert Ok(parsed) = config.parse(document, env)
  let access = plan.Access(google: Some("t"), spotify: None)
  let #(jobs, _) = plan.jobs(parsed, access, plan.no_cursors(), now)
  let send = fn(_) { Ok(HttpResponse(200, notifications)) }
  let collected =
    tick.collect(list.take(jobs, 1), send, fn(_) { Error("none") })
  // now = 00:00Z = 09:00 local: outside the 23-7 night.
  let assert tick.Woken(prompt, shown) =
    tick.evaluate(parsed, collected, digest.new_seen(), now)
  assert string.contains(prompt, "o/r: Fix it")
  assert string.contains(prompt, "NOTHING")
  let seen = digest.remember(digest.new_seen(), shown, now, 100_000)
  let assert tick.Held(_) = tick.evaluate(parsed, collected, seen, now)
}

// --- remo control ------------------------------------------------------------

fn fence() -> remo.Control {
  remo.Control(
    appliances: ["ac1"],
    signals: ["sig1"],
    min_temp: 18,
    max_temp: 28,
  )
}

pub fn remo_signal_must_be_allowed_test() {
  let assert Ok(request) = remo.send_signal("t", fence(), "sig1")
  assert request.method == "POST"
  assert request.url == "https://api.nature.global/1/signals/sig1/send"
  assert remo.send_signal("t", fence(), "other")
    == Error("signal other is not allowed by the configuration")
}

pub fn remo_aircon_sets_what_was_asked_test() {
  let assert Ok(request) =
    remo.set_aircon(
      "t",
      fence(),
      "ac1",
      remo.AirconOn(Some("cool"), Some(26), None),
    )
  assert request.url
    == "https://api.nature.global/1/appliances/ac1/aircon_settings"
  assert request.body == "button=&operation_mode=cool&temperature=26"
  assert list.contains(request.headers, #("authorization", "Bearer t"))
}

pub fn remo_aircon_off_is_the_power_off_button_test() {
  let assert Ok(request) = remo.set_aircon("t", fence(), "ac1", remo.AirconOff)
  assert request.body == "button=power-off"
}

pub fn remo_refuses_a_temperature_outside_the_range_test() {
  let assert Error(reason) =
    remo.set_aircon("t", fence(), "ac1", remo.AirconOn(None, Some(40), None))
  assert string.contains(reason, "outside the allowed 18-28")
  let assert Error(_) =
    remo.set_aircon(
      "t",
      fence(),
      "ac1",
      remo.AirconOn(Some("lava"), None, None),
    )
}

pub fn remo_refuses_unlisted_appliances_test() {
  let assert Error(_) = remo.set_aircon("t", fence(), "ac2", remo.AirconOff)
  let assert Error(_) = remo.light("t", fence(), "ac2", "on")
  let assert Error(_) = remo.light("t", fence(), "ac1", "explode")
  let assert Ok(_) = remo.light("t", fence(), "ac1", "off")
}

pub fn remo_lists_what_can_be_operated_test() {
  let body =
    "[{\"id\":\"ac1\",\"nickname\":\"Aircon\",\"type\":\"AC\"},{\"id\":\"tv\",\"nickname\":\"TV\",\"type\":\"TV\",\"signals\":[{\"id\":\"sig1\",\"name\":\"Power\"},{\"id\":\"sig2\",\"name\":\"Mute\"}]}]"
  let assert Ok(text) = remo.read_controls(HttpResponse(200, body), fence())
  assert string.contains(text, "AC \"Aircon\" id=ac1 [allowed]")
  assert string.contains(text, "signal sig1 \"Power\" [allowed]")
  assert !string.contains(text, "sig2 \"Mute\" [allowed]")
}

pub fn config_reads_the_control_fence_test() {
  let assert Ok(parsed) =
    config.parse(
      "{\"sources\":[{\"type\":\"remo\",\"token_env\":\"R\",\"control\":{\"appliances\":[\"a\"],\"max_temp\":26}}]}",
      env,
    )
  let assert [config.Remo(_, _, Some(control))] = parsed.sources
  assert control == remo.Control(["a"], [], 18, 26)
  let assert Ok(off) =
    config.parse("{\"sources\":[{\"type\":\"remo\",\"token_env\":\"R\"}]}", env)
  let assert [config.Remo(_, _, None)] = off.sources
}

// --- token_command -----------------------------------------------------------

pub fn token_command_supplies_the_token_test() {
  let assert Ok(parsed) =
    config.parse_with(
      "{\"sources\":[{\"type\":\"github\",\"token_command\":\"gh auth token\"}]}",
      env,
      fn(command) {
        assert command == "gh auth token"
        Ok("gho_abc\n")
      },
    )
  assert parsed.sources == [config.GitHub("gho_abc")]
}

pub fn token_command_failures_say_which_command_test() {
  let document =
    "{\"sources\":[{\"type\":\"github\",\"token_command\":\"gh auth token\"}]}"
  let assert Ok(failed) =
    config.parse_with(document, env, fn(_) { Error("exit status 1") })
  assert failed.sources == []
  assert failed.warnings
    == [
      "github is switched off: token_command `gh auth token` failed: exit status 1",
    ]
  let assert Ok(empty) = config.parse_with(document, env, fn(_) { Ok("  \n") })
  assert empty.warnings
    == ["github is switched off: token_command `gh auth token` printed nothing"]
}

pub fn a_source_with_no_token_setting_is_warned_about_test() {
  let assert Ok(parsed) =
    config.parse("{\"sources\":[{\"type\":\"github\"}]}", env)
  assert parsed.warnings
    == [
      "github is switched off: github needs \"token_env\" or \"token_command\"",
    ]
}

// --- anticipate -------------------------------------------------------------

const triage_answer =
  "Sure! ```json
{\"candidates\": [
  {\"title\": \"Try Lustre SSR\", \"why\": \"bookmarked three posts\", \"kind\": \"poc\", \"confidence\": 85, \"evidence\": [\"twitter:1\"]},
  {\"title\": \"Tour dates\", \"kind\": \"research\", \"confidence\": 40, \"evidence\": [\"spotify:2\"]},
  {\"title\": \"No evidence\", \"confidence\": 99},
  {\"title\": \"Second\", \"kind\": \"research\", \"confidence\": 75, \"evidence\": [\"twitter:3\"]},
  {\"title\": \"Third\", \"confidence\": 72, \"evidence\": [\"twitter:4\"]}
]}
```"

pub fn unreadable_triage_wakes_nothing_test() {
  assert anticipate.parse_candidates("I think nothing.") == []
  assert anticipate.parse_candidates("{\"candidates\": 3}") == []
}

pub fn select_applies_confidence_evidence_and_count_test() {
  let chosen =
    anticipate.select(
      anticipate.parse_candidates(triage_answer),
      anticipate.default_bar,
    )
  assert list.map(chosen, fn(c) { c.title }) == ["Try Lustre SSR", "Second"]
}

pub fn brief_names_the_ideas_and_fences_the_work_test() {
  let chosen =
    anticipate.select(
      anticipate.parse_candidates(triage_answer),
      anticipate.default_bar,
    )
  let text = anticipate.brief(chosen, [obs("1", Event, Normal)], now, 1000)
  assert string.contains(text, "Try Lustre SSR")
  assert string.contains(text, "prototype, confidence 85")
  assert string.contains(text, "poc/<short-name>/")
  assert string.contains(text, "exactly NOTHING")
}

// --- spotify playback control (config) ---------------------------------------

fn with_spotify(section_extra: String) -> String {
  "{\"spotify\":{\"client_id_env\":\"I\",\"client_secret_env\":\"S\",\"refresh_token_env\":\"R\""
  <> section_extra
  <> "},\"sources\":[{\"type\":\"spotify\"}]}"
}

pub fn a_control_object_opts_in_with_a_default_ceiling_test() {
  let assert Ok(config) =
    config.parse(with_spotify(",\"control\":{}"), fn(_) { "x" })
  assert config.spotify_control == Some(spotify.Control(max_volume: 70))
  let assert Ok(config) =
    config.parse(with_spotify(",\"control\":{\"max_volume\":35}"), fn(_) { "x" })
  assert config.spotify_control == Some(spotify.Control(max_volume: 35))
}

pub fn control_without_credentials_gives_nothing_to_control_test() {
  // The refresh token variable is empty: spotify is switched off, and so is
  // anything that would have steered it.
  let assert Ok(config) =
    config.parse(with_spotify(",\"control\":{}"), fn(name) {
      case name {
        "R" -> ""
        _ -> "x"
      }
    })
  assert config.spotify == None
  assert config.spotify_control == None
}

pub fn spotify_uris_are_checked_in_the_connector_test() {
  let allowed = ["track", "episode"]
  let assert Ok(spotify.Uri("track", _)) =
    spotify.check_uri("spotify:track:4uLU6hMCjMI75M1A2tKUQC", allowed)
  let assert Error(_) =
    spotify.check_uri("spotify:album:4uLU6hMCjMI75M1A2tKUQC", allowed)
  let assert Error(_) = spotify.check_uri("spotify:track:short", allowed)
  assert spotify.check_volume(spotify.Control(50), 50) == Ok(50)
  let assert Error(_) = spotify.check_volume(spotify.Control(50), 51)
}

// --- snapshot ----------------------------------------------------------------

fn seen_obs(source: String, title: String) -> Observation {
  Observation(
    source: source,
    id: title,
    title: title,
    detail: "d",
    url: "",
    at: Some(now + 600),
    urgency: Normal,
    mode: State,
  )
}

fn collected(
  observations: List(Observation),
  attempted: List(String),
  failed: List(String),
  problems: List(String),
) -> tick.Collected {
  tick.Collected(observations, problems, attempted, failed)
}

pub fn snapshot_keeps_each_source_with_its_own_time_test() {
  let first =
    snapshot.merge(
      snapshot.new(),
      collected(
        [seen_obs("calendar", "Dentist")],
        ["calendar", "tasks"],
        [],
        [],
      ),
      now,
    )
  // Tasks was reached and is empty: that is "nothing", not "unknown".
  let text = snapshot.render(first, None, now + 180, 4000)
  assert string.contains(text, "## calendar — read 3 min ago")
  assert string.contains(text, "Dentist")
  assert string.contains(text, "## tasks — read 3 min ago\n(nothing)")
}

pub fn a_failed_source_keeps_its_old_data_marked_stale_test() {
  let first =
    snapshot.merge(
      snapshot.new(),
      collected([seen_obs("twitter", "hello")], ["twitter"], [], []),
      now,
    )
  let second =
    snapshot.merge(
      first,
      collected([], ["twitter"], ["twitter"], ["twitter: unreachable: timeout"]),
      now + 300,
    )
  let text = snapshot.render(second, Some("twitter"), now + 300, 4000)
  assert string.contains(text, "read 5 min ago")
  assert string.contains(text, "[STALE: the latest attempt failed")
  assert string.contains(text, "timeout")
  // The old post is still there: "down" is not "silent".
  assert string.contains(text, "hello")
}

pub fn a_source_not_tried_this_tick_is_left_alone_test() {
  let first =
    snapshot.merge(
      snapshot.new(),
      collected([seen_obs("spotify", "Song")], ["spotify"], [], []),
      now,
    )
  let second = snapshot.merge(first, collected([], [], [], []), now + 300)
  assert second == first
}

pub fn an_old_reading_is_called_stale_even_without_an_error_test() {
  let s =
    snapshot.merge(
      snapshot.new(),
      collected([seen_obs("calendar", "x")], ["calendar"], [], []),
      now,
    )
  assert string.contains(
    snapshot.render(s, None, now + 3600, 4000),
    "[STALE: the watcher has not polled since]",
  )
}

pub fn asking_for_an_unknown_source_says_so_test() {
  assert string.contains(
    snapshot.render(snapshot.new(), Some("spotify"), now, 4000),
    "nothing has been recorded for spotify",
  )
}

pub fn snapshot_survives_a_round_trip_and_garbage_test() {
  let s =
    snapshot.merge(
      snapshot.new(),
      collected(
        [
          seen_obs("calendar", "Dentist"),
          Observation(
            ..seen_obs("github", "PR"),
            urgency: High,
            mode: Event,
            at: None,
          ),
        ],
        ["calendar", "github"],
        [],
        [],
      ),
      now,
    )
  assert snapshot.decode(snapshot.encode(s)) == s
  assert snapshot.decode("not json") == snapshot.new()
}

pub fn tick_reports_which_sources_it_tried_and_which_failed_test() {
  let jobs = [
    glanty_connectors.Fetch(spotify.poll("t", None)),
    glanty_connectors.Fetch(tasks.poll("t", "@default", now)),
  ]
  let send = fn(request: glanty_llm.HttpRequest) {
    case string.contains(request.url, "spotify") {
      True -> Ok(HttpResponse(200, "{\"items\":[]}"))
      False -> Ok(HttpResponse(500, ""))
    }
  }
  let got = tick.collect(jobs, send, fn(_) { Error("no") })
  assert got.attempted == ["spotify", "tasks"]
  assert got.failed == ["tasks"]
}

// -- tweets (angelic-angel JSONL) ----------------------------------------

const push_line =
  "{\"title\":\"Comamoca\",\"body\":\"hello\\nworld\",\"timestamp\":\"1794614000000\",\"data\":{\"uri\":\"/Comamoca_/status/1\",\"tag\":\"tweet-1\"}}"

pub fn tweets_reads_a_push_line_test() {
  let assert Ok([o]) = tweets.observe(push_line <> "\n", 1_794_614_400, [])
  assert o.id == "tweet-1"
  assert o.title == "Comamoca"
  assert o.detail == "hello world"
  assert o.url == "https://x.com/Comamoca_/status/1"
  assert o.at == option.Some(1_794_614_000)
}

pub fn tweets_skips_garbage_and_old_lines_test() {
  let old =
    "{\"title\":\"x\",\"body\":\"old\",\"timestamp\":1000000000000,\"tag\":\"t0\"}"
  let text = "not json\n{}\n" <> old <> "\n" <> push_line <> "\n"
  let assert Ok([o]) = tweets.observe(text, 1_794_614_400, [])
  assert o.id == "tweet-1"
}

pub fn tweets_filters_by_handle_test() {
  let assert Ok([]) = tweets.observe(push_line, 1_794_614_400, ["someone_else"])
  let assert Ok([_]) = tweets.observe(push_line, 1_794_614_400, ["@comamoca_"])
}

pub fn tweets_source_is_planned_as_a_file_read_test() {
  let assert Ok(parsed) =
    config.parse(
      "{\"sources\":[{\"type\":\"tweets\",\"path\":\"/t.jsonl\",\"handles\":[\"a\"]}]}",
      env,
    )
  assert parsed.sources == [config.Tweets("/t.jsonl", ["a"])]
}

pub fn config_without_sources_is_an_empty_list_test() {
  let assert Ok(parsed) = config.parse("{\"gws\":true}", env)
  assert parsed.sources == []
  assert parsed.gws
}

pub fn config_points_a_gws_source_at_the_top_level_switch_test() {
  let assert Error(reason) =
    config.parse("{\"sources\":[{\"type\":\"gws\"}]}", env)
  assert string.contains(reason, "\"gws\": true at the top level")
}

pub fn config_decode_errors_name_the_field_test() {
  assert config.parse("{\"sources\":[{}]}", env)
    == Error("missing field \"sources.0.type\"")
  assert config.parse("{\"gws\":\"yes\"}", env)
    == Error("\"gws\" should be Bool but is String")
  let assert Error("not valid JSON" <> _) = config.parse("{", env)
}

pub fn config_lists_the_environment_variables_it_reads_test() {
  assert config.env_names(document) == ["GID", "GSEC", "GREF", "GH", "R"]
  assert config.env_names("{") == []
}
