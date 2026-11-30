//// When a heartbeat goes out and what counts as having nothing to say.

import glanty_agent/frontend
import glanty_agent/heartbeat
import gleam/option.{None, Some}
import gleam/string

fn config() -> heartbeat.Config {
  heartbeat.Config(
    every: 1_800_000,
    active: None,
    target: "42",
    file: "HEARTBEAT.md",
    ack: heartbeat.default_ack,
    ack_max: 20,
  )
}

pub fn intervals_read_hours_minutes_and_seconds_test() {
  assert heartbeat.interval("30m") == Ok(1_800_000)
  assert heartbeat.interval("1h") == Ok(3_600_000)
  assert heartbeat.interval("90s") == Ok(90_000)
  assert heartbeat.interval(" 45 ") == Ok(2_700_000)
  assert heartbeat.interval("2H") == Ok(7_200_000)
}

pub fn an_interval_under_a_minute_or_unreadable_is_refused_test() {
  assert heartbeat.interval("30s") == Error(Nil)
  assert heartbeat.interval("0m") == Error(Nil)
  assert heartbeat.interval("soon") == Error(Nil)
  assert heartbeat.interval("") == Error(Nil)
}

pub fn active_hours_are_read_as_minutes_test() {
  assert heartbeat.window("08:00-23:30") == Ok(#(480, 1410))
  assert heartbeat.window("22:00-06:00") == Ok(#(1320, 360))
  assert heartbeat.window("08:00-08:00") == Error(Nil)
  assert heartbeat.window("8-23") == Error(Nil)
  assert heartbeat.window("25:00-26:00") == Error(Nil)
}

pub fn active_hours_include_the_start_and_not_the_end_test() {
  let day = Some(#(480, 1410))
  assert heartbeat.within(day, 480)
  assert heartbeat.within(day, 1409)
  assert !heartbeat.within(day, 1410)
  assert !heartbeat.within(day, 479)
  assert heartbeat.within(None, 0)
}

pub fn active_hours_can_run_past_midnight_test() {
  let night = Some(#(1320, 360))
  assert heartbeat.within(night, 1380)
  assert heartbeat.within(night, 0)
  assert heartbeat.within(night, 359)
  assert !heartbeat.within(night, 360)
  assert !heartbeat.within(night, 720)
}

pub fn a_beat_goes_out_when_due_and_the_next_is_one_interval_on_test() {
  assert heartbeat.plan(
      config(),
      now: 1000,
      due: 1000,
      minutes: 600,
      busy: False,
    )
    == heartbeat.Beat(1_801_000)
}

pub fn nothing_happens_before_the_beat_is_due_test() {
  assert heartbeat.plan(
      config(),
      now: 999,
      due: 1000,
      minutes: 600,
      busy: False,
    )
    == heartbeat.Idle(1000)
}

pub fn outside_active_hours_the_beat_waits_for_them_test() {
  let config = heartbeat.Config(..config(), active: Some(#(480, 1410)))
  // At three in the morning nothing goes out, and it looks again in a minute
  // rather than a whole interval, so the first beat of the day is not late.
  assert heartbeat.plan(config, now: 5000, due: 1000, minutes: 180, busy: False)
    == heartbeat.Idle(5000 + heartbeat.recheck)
  assert heartbeat.plan(config, now: 5000, due: 1000, minutes: 480, busy: False)
    == heartbeat.Beat(5000 + config.every)
}

pub fn a_checklist_of_headings_and_blank_lines_is_empty_test() {
  assert heartbeat.checklist("") == Error(Nil)
  assert heartbeat.checklist("# Heartbeat\n\n## Morning\n   \n") == Error(Nil)
  assert heartbeat.checklist("# Heartbeat\n- 雨なら傘を勧める\n")
    == Ok("# Heartbeat\n- 雨なら傘を勧める")
}

pub fn the_beat_is_a_direct_message_from_the_heartbeat_test() {
  let beat = heartbeat.beat(config(), "2026-11-15 15:30", "- 予定を見る")
  assert beat.conversation.id == "42"
  assert beat.sender.origin == frontend.Heartbeat
  assert beat.audience == frontend.Direct
  let assert frontend.Say(text) = beat.body
  assert string.starts_with(text, "[Heartbeat 2026-11-15 15:30]\n")
  assert string.contains(text, "answer with HEARTBEAT_OK")
  assert string.ends_with(text, "---\n- 予定を見る")
}

pub fn the_token_alone_or_with_a_short_remark_is_an_acknowledgement_test() {
  let config = config()
  assert heartbeat.is_ack(config, "HEARTBEAT_OK")
  assert heartbeat.is_ack(config, "  HEARTBEAT_OK\n")
  assert heartbeat.is_ack(config, "**HEARTBEAT_OK**")
  assert heartbeat.is_ack(config, "`HEARTBEAT_OK`。")
  assert heartbeat.is_ack(config, "HEARTBEAT_OK ふふ")
  assert heartbeat.is_ack(config, "特になし。HEARTBEAT_OK")
  // Saying nothing is having nothing to say.
  assert heartbeat.is_ack(config, "")
}

pub fn an_answer_with_something_to_say_is_not_test() {
  let config = config()
  assert !heartbeat.is_ack(config, "雨が降りそう。傘を持っていくといい、よ。")
  assert !heartbeat.is_ack(
    config,
    "HEARTBEAT_OK と言いたいところだけど、10時の打ち合わせの資料がまだ無い。",
  )
  // The token in the middle is not the answer.
  assert !heartbeat.is_ack(config, "メモ: HEARTBEAT_OK は返さない")
}

pub fn the_heartbeat_is_off_unless_configured_test() {
  assert heartbeat.from_environment(Some("1")) == Ok(None)
}
