//// The voice check, judged without a network.
////
//// The sentences are the calibration set the gate was tuned on
//// (`tools/jev/calibrate.py` on the machine it was built on): every good one
//// must pass, and every bad one must fail for the reason it was written to
//// show, not merely fail. A check that fails everything would pass a test that
//// only asked for failures.

import glanty_agent/tone
import glanty_value
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import simplifile

const rules_file = "test/tone_rules.json"

fn config() -> tone.Config {
  let assert Ok(document) = simplifile.read(rules_file)
  let assert Ok(config) = tone.parse(document)
  config
}

pub fn a_failure_says_which_words_and_how_to_fix_them_test() {
  let verdict = tone.judge(config(), "私が明日の10時に伺います。", dict.new())
  assert list.contains(verdict.words, "ます")
  assert list.contains(verdict.fixes, "「です・ます・ございます」をやめて「〜する」「〜だ」で言い切る")
}

pub fn stiff_words_fail_only_when_dense_and_the_judge_agrees_test() {
  let config = config()
  let text = "本件の実装と設計の方針を共有する。"
  // Without a score the words alone are not enough.
  assert tone.judge(config, text, dict.new()).pass
  // With a low one, neither.
  assert tone.judge(config, text, dict.from_list([#("violates_tone", 0.3)])).pass
  let verdict =
    tone.judge(config, text, dict.from_list([#("violates_tone", 0.9)]))
  assert !verdict.pass
  let assert [reason] = verdict.reasons
  assert string.starts_with(reason, "硬い漢語が並んでいる")
}

pub fn a_rules_file_without_rules_is_refused_test() {
  assert tone.parse("{\"verdict\":\"x\"}") |> is_error
  assert tone.parse("not json") |> is_error
}

pub fn a_v1_card_is_already_the_character_test() {
  let card = glanty_value.Object([#("name", glanty_value.Text("広"))])
  assert tone.card_data(card) == card
}

pub fn the_gate_is_off_unless_configured_test() {
  assert tone.from_environment() == Ok(None)
}

fn is_error(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> False
    Error(_) -> True
  }
}

// ---------------------------------------------------------------------------
// Learning
// ---------------------------------------------------------------------------

fn line(at: Int, rule: String, word: String) -> String {
  "{\"at\":"
  <> int.to_string(at)
  <> ",\"rule\":\""
  <> rule
  <> "\",\"word\":\""
  <> word
  <> "\"}"
}

fn learning() -> tone.Learning {
  tone.Learning(..tone.default_learning, path: "unused")
}

pub fn the_reminder_leads_with_the_fix_and_shows_the_words_test() {
  let record =
    string.join([line(1, "desu_masu", "ます"), line(2, "desu_masu", "ました")], "\n")
  let text =
    tone.guidance(
      tone.default_style,
      tone.lessons_from(config(), learning(), record, 10),
    )
  assert string.starts_with(text, "# Voice reminders\n")
  assert string.ends_with(
    text,
    "\n- 「です・ます・ございます」をやめて「〜する」「〜だ」で言い切る (です・ます調になっている; 2 times, for example 「ました」「ます」)",
  )
  assert tone.guidance(tone.default_style, []) == ""
}

pub fn the_style_comes_from_the_rules_file_test() {
  let document =
    "{\"rules\":[{\"name\":\"sorry\",\"pattern\":\"(?i)sorry\",\"reason\":\"apologises\",\"fix\":\"drop the apology\"}],"
    <> "\"stiff\":{\"pattern\":\"(leverage|utilize)\",\"per_chars\":80,\"reason\":\"jargon piles up\"},"
    <> "\"warn_at\":0.0,"
    <> "\"style\":{\"quotes\":\"'[^']{0,60}'\",\"placeholder\":\"_\",\"separator\":\", \",\"word\":[\"<\",\">\"],\"aside\":[\" [\",\"]\"]}}"
  let assert Ok(config) = tone.parse(document)
  // Single quotes are quotations now, so a quoted "sorry" does not count.
  assert tone.strip_quotes(config.style, "say 'sorry' now") == "say _ now"
  assert tone.judge(config, "Say 'sorry' to them.", dict.new()).pass
  let verdict =
    tone.judge(
      config,
      "Sorry, we leverage and utilize it.",
      dict.from_list([#(tone.verdict_key, 1.0)]),
    )
  assert list.contains(verdict.reasons, "jargon piles up [leverage, utilize]")
  let record = line(1, "sorry", "Sorry")
  let text =
    tone.guidance(
      config.style,
      tone.lessons_from(config, learning(), record, 10),
    )
  assert string.ends_with(text, "for example <Sorry>)")
}

pub fn a_style_left_out_keeps_the_defaults_test() {
  assert config().style == tone.default_style
  let assert Ok(config) =
    tone.parse(
      "{\"rules\":[{\"name\":\"x\",\"pattern\":\"x\"}],\"style\":{\"separator\":\" / \"}}",
    )
  assert config.style == tone.Style(..tone.default_style, separator: " / ")
}
