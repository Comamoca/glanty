//// Turning bytes from outside into text the agent can carry.
////
//// A Gleam `String` is UTF-8 by definition, and everything downstream relies
//// on that: `gleam/json` encodes a message by walking its characters, and it
//// raises — not returns an error, raises — when it meets a byte sequence that
//// is not UTF-8. A shell command is under no such obligation. `git log` with a
//// Latin-1 commit message, a program that writes raw bytes, `cat` on anything
//// binary: each of those produces output that is not text.
////
//// Letting those bytes through as a `String` put the failure a long way from
//// its cause. The tool returned, the loop stored the result, and the crash
//// came on the next model call, inside JSON encoding, taking the whole agent
//// with it. So the conversion happens here instead, at the edge, where the
//// bytes arrive.
////
//// The decoding is written out rather than handed to each target's own
//// decoder, because the two do not agree: Erlang's `utf8_codepoint` pattern is
//// not available on JavaScript at all, and `TextDecoder` would mean FFI on
//// both sides for something that is a few lines of arithmetic. Written once in
//// Gleam, the agent mangles a bad byte the same way wherever it runs.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/string

/// The character shown in place of bytes that are not valid UTF-8.
pub const replacement = "\u{FFFD}"

/// Decode bytes as UTF-8, replacing anything that is not.
///
/// Output that is already text — nearly all of it — takes the first branch and
/// is not examined further. The rest is decoded a character at a time, which
/// keeps the readable parts of a mostly-text output rather than discarding the
/// lot: a stray byte in a file listing should not cost the agent the listing.
pub fn to_text(bytes: BitArray) -> String {
  case bit_array.to_string(bytes) {
    Ok(text) -> text
    Error(Nil) -> scrub(bytes, "")
  }
}

/// Whether these bytes are text as they stand.
pub fn is_text(bytes: BitArray) -> Bool {
  case bit_array.to_string(bytes) {
    Ok(_) -> True
    Error(Nil) -> False
  }
}

/// Read one character, or give up one byte and try again.
///
/// The guards are Table 3-7 of the Unicode standard, which is the list of byte
/// sequences UTF-8 actually allows. The ranges are narrower than "a leading
/// byte followed by continuation bytes" in three places, and each narrowing
/// rules out a sequence that decodes to something real but must still be
/// refused:
///
/// - `C0` and `C1`, and `E0` followed by less than `A0`, and `F0` followed by
///   less than `90`, are overlong: a longer spelling of a character a shorter
///   sequence already covers. Accepting them is how a byte gets past a filter
///   that only looked for the short spelling.
/// - `ED` followed by `A0` or more is a surrogate, which is not a character.
/// - `F4` followed by more than `8F` is past U+10FFFF.
///
/// A sequence that fails any of this matches no clause, and so does one the
/// input cuts short. Either way the leading byte falls through to the single
/// byte clause and becomes one replacement, and the bytes after it are
/// reconsidered from scratch — which is what the standard recommends, and what
/// stops one bad byte from swallowing the good ones behind it.
fn scrub(bytes: BitArray, taken: String) -> String {
  case bytes {
    <<>> -> taken

    // One byte: ASCII.
    <<value, rest:bits>> if value < 0x80 -> keep(value, rest, taken)

    // Two bytes.
    <<lead, second, rest:bits>>
      if lead >= 0xC2 && lead <= 0xDF && second >= 0x80 && second <= 0xBF
    -> keep(join(lead, 0x1F, [second]), rest, taken)

    // Three bytes.
    <<lead, second, third, rest:bits>>
      if third >= 0x80
      && third <= 0xBF
      && {
        { lead == 0xE0 && second >= 0xA0 && second <= 0xBF }
        || { lead >= 0xE1 && lead <= 0xEC && second >= 0x80 && second <= 0xBF }
        || { lead == 0xED && second >= 0x80 && second <= 0x9F }
        || { lead >= 0xEE && lead <= 0xEF && second >= 0x80 && second <= 0xBF }
      }
    -> keep(join(lead, 0x0F, [second, third]), rest, taken)

    // Four bytes.
    <<lead, second, third, fourth, rest:bits>>
      if third >= 0x80
      && third <= 0xBF
      && fourth >= 0x80
      && fourth <= 0xBF
      && {
        { lead == 0xF0 && second >= 0x90 && second <= 0xBF }
        || { lead >= 0xF1 && lead <= 0xF3 && second >= 0x80 && second <= 0xBF }
        || { lead == 0xF4 && second >= 0x80 && second <= 0x8F }
      }
    -> keep(join(lead, 0x07, [second, third, fourth]), rest, taken)

    // A byte that begins nothing the clauses above allow.
    <<_unusable, rest:bits>> -> scrub(rest, taken <> replacement)

    // Fewer than eight bits left. No byte oriented source produces this.
    _ -> taken <> replacement
  }
}

/// Add the character for `value` and carry on.
///
/// The guards above have already established that `value` is a character, so
/// `string.utf_codepoint` should not refuse it. It is checked anyway: if the
/// table were ever mistyped, the result should be a replacement character, not
/// a crash in the middle of a tool result.
fn keep(value: Int, rest: BitArray, taken: String) -> String {
  case string.utf_codepoint(value) {
    Ok(character) ->
      scrub(rest, taken <> string.from_utf_codepoints([character]))
    Error(Nil) -> scrub(rest, taken <> replacement)
  }
}

/// The value a sequence spells: the low bits of the leading byte, then six
/// more from each continuation byte.
fn join(lead: Int, mask: Int, continuations: List(Int)) -> Int {
  list.fold(continuations, int.bitwise_and(lead, mask), fn(value, byte) {
    int.bitwise_or(
      int.bitwise_shift_left(value, 6),
      int.bitwise_and(byte, 0x3F),
    )
  })
}
