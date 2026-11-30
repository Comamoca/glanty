//// Tests for the byte to text boundary.
////
//// The decoding is written by hand, so it is checked against the cases that
//// matter: the text that must survive untouched, and the malformed input that
//// used to take the whole agent down with a raise from inside JSON encoding.

import glanty_agent/bytes
import glanty_agent/workspace
import gleam/bit_array
import gleam/json
import gleam/list

const bad = "\u{FFFD}"

// ---------------------------------------------------------------------------
// Text goes through unchanged
// ---------------------------------------------------------------------------

pub fn ascii_is_unchanged_test() {
  assert bytes.to_text(<<"hello\n":utf8>>) == "hello\n"
}

pub fn japanese_is_unchanged_test() {
  assert bytes.to_text(<<"合計は 55 だよ。":utf8>>) == "合計は 55 だよ。"
}

pub fn every_sequence_length_survives_test() {
  // One, two, three and four byte characters in one string.
  let text = "a é 日 🎉"
  assert bytes.to_text(<<text:utf8>>) == text
}

pub fn nothing_is_nothing_test() {
  assert bytes.to_text(<<>>) == ""
}

// ---------------------------------------------------------------------------
// Malformed input is replaced, not raised on
// ---------------------------------------------------------------------------

pub fn an_overlong_encoding_is_rejected_test() {
  // C0 80 spells U+0000, which one byte already covers. Accepting it is how a
  // NUL gets past a filter that only looked for the single byte form.
  assert bytes.to_text(<<0xC0, 0x80>>) == bad <> bad
  // E0 80 80 is the three byte spelling of the same thing.
  assert bytes.to_text(<<0xE0, 0x80, 0x80>>) == bad <> bad <> bad
}

pub fn a_surrogate_is_rejected_test() {
  // ED A0 80 is U+D800, which is not a character. Each byte is reconsidered
  // on its own, so each becomes a replacement.
  assert bytes.to_text(<<0xED, 0xA0, 0x80>>) == bad <> bad <> bad
}

pub fn a_value_past_the_last_character_is_rejected_test() {
  // F5 88 80 80 would be U+140000, past U+10FFFF.
  assert bytes.to_text(<<0xF5, 0x88, 0x80, 0x80>>) == bad <> bad <> bad <> bad
}

// ---------------------------------------------------------------------------
// The property that matters
// ---------------------------------------------------------------------------

pub fn output_is_always_valid_utf8_test() {
  // This is the whole point: whatever a command writes, what comes back can be
  // put in a String, and so can be encoded as JSON.
  let inputs = [
    <<>>,
    <<0xFF>>,
    <<0xE9>>,
    <<0xC0, 0x80>>,
    <<0xED, 0xA0, 0x80>>,
    <<0xF5, 0x88, 0x80, 0x80>>,
    <<0xE3, 0x81>>,
    <<"mixed ":utf8, 0xFF, 0xFE, " 日本語 ":utf8, 0x80>>,
  ]
  list.each(inputs, fn(input) {
    let text = bytes.to_text(input)
    assert bit_array.to_string(<<text:utf8>>) == Ok(text)
  })
}

pub fn is_text_reports_what_to_text_had_to_do_test() {
  assert bytes.is_text(<<"plain":utf8>>)
  assert !bytes.is_text(<<0xFF>>)
}

// ---------------------------------------------------------------------------
// The boundary, through the tool that crosses it
// ---------------------------------------------------------------------------

pub fn a_command_writing_bytes_that_are_not_text_still_returns_test() {
  // The crash this all started from: the tool returned, the result went into
  // the history, and the next model call raised inside JSON encoding.
  let assert Ok(output) = workspace.run_shell("printf 'caf\\xe9'", 30_000)
  assert output == "caf" <> bad
  assert json.to_string(json.string(output)) != ""
}
