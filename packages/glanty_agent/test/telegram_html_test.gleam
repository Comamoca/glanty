//// Tests for turning model markdown into Telegram HTML.

import glanty_agent/frontend
import glanty_agent/frontend/telegram
import glanty_agent/frontend/telegram_html.{type Chunk}
import gleam/list
import gleam/string

fn html(markdown: String) -> String {
  case telegram_html.convert(markdown, 3900) {
    [only] -> only.html
    _ -> panic as "expected one message"
  }
}

fn htmls(chunks: List(Chunk)) -> List(String) {
  list.map(chunks, fn(chunk) { chunk.html })
}

pub fn markup_characters_in_text_are_escaped_test() {
  assert html("a < b && c > d") == "a &lt; b &amp;&amp; c &gt; d"
}

pub fn bold_inside_a_heading_is_not_nested_test() {
  assert html("# The **big** plan") == "<b>The big plan</b>"
}

pub fn bullets_get_a_bullet_character_and_keep_their_nesting_test() {
  assert html("- one\n* two\n  - inner") == "• one\n• two\n  • inner"
}

pub fn emphasis_is_translated_test() {
  assert html("**bold**, *italic*, _also italic_ and ~~gone~~")
    == "<b>bold</b>, <i>italic</i>, <i>also italic</i> and <s>gone</s>"
}

pub fn emphasis_can_nest_test() {
  assert html("**bold *and italic***") == "<b>bold <i>and italic</i></b>"
}

pub fn inline_code_is_escaped_and_not_decorated_test() {
  assert html("run `a<b> **x**` now") == "run <code>a&lt;b&gt; **x**</code> now"
}

pub fn a_link_becomes_an_anchor_test() {
  assert html("see [the docs](https://example.com/a?x=1&y=2)")
    == "see <a href=\"https://example.com/a?x=1&amp;y=2\">the docs</a>"
}

pub fn a_link_with_an_unsafe_scheme_stays_text_test() {
  assert html("[x](javascript:alert(1))") == "[x](javascript:alert(1))"
}

pub fn stray_markers_stay_literal_test() {
  assert html("2 * 3 * 4, snake_case_name, a_b and **unclosed")
    == "2 * 3 * 4, snake_case_name, a_b and **unclosed"
}

pub fn a_backslash_escapes_a_marker_test() {
  assert html("\\*not italic\\*") == "*not italic*"
}

pub fn a_fenced_block_is_pre_and_its_content_is_left_alone_test() {
  assert html("before\n```gleam\nlet x = \"<a>\" // **no**\n```\nafter")
    == "before\n<pre><code class=\"language-gleam\">let x = \"&lt;a&gt;\" // **no**</code></pre>\nafter"
}

pub fn a_fence_without_a_language_has_no_class_test() {
  assert html("```\nplain\n```") == "<pre><code>plain</code></pre>"
}

pub fn a_table_becomes_a_pre_block_test() {
  assert html("| a | b |\n|---|---|\n| 1 | <2> |\ndone")
    == "<pre>| a | b |\n|---|---|\n| 1 | &lt;2&gt; |</pre>\ndone"
}

pub fn blank_lines_at_the_ends_do_not_produce_empty_messages_test() {
  assert telegram_html.convert("\n\n", 3900) == []
  assert html("\nhi\n\n") == "hi"
}

pub fn the_plain_form_drops_markup_but_keeps_the_words_test() {
  let assert [chunk] =
    telegram_html.convert("# Title\n**bold** [site](https://e.com)", 3900)
  assert chunk.plain == "Title\nbold site (https://e.com)"
}

fn numbered(count: Int) -> String {
  list.repeat("line " <> string.repeat("x", 30), count)
  |> string.join("\n")
}

pub fn a_long_answer_is_split_within_the_limit_test() {
  let chunks = telegram_html.convert(numbered(200), 500)
  assert list.length(chunks) > 1
  assert list.all(chunks, fn(chunk) { string.length(chunk.html) <= 500 })
  assert string.join(htmls(chunks), "\n") == numbered(200)
}

pub fn a_code_block_split_across_messages_is_closed_and_reopened_test() {
  let body = string.join(list.repeat("let a = 1 < 2", 100), "\n")
  let chunks = telegram_html.convert("```gleam\n" <> body <> "\n```", 500)
  assert list.length(chunks) > 1
  assert list.all(chunks, fn(chunk) {
    string.length(chunk.html) <= 500
    && string.starts_with(chunk.html, "<pre><code class=\"language-gleam\">")
    && string.ends_with(chunk.html, "</code></pre>")
  })
  let lines =
    chunks
    |> list.flat_map(fn(chunk) { string.split(chunk.plain, "\n") })
  assert lines == list.repeat("let a = 1 < 2", 100)
}

pub fn text_after_a_split_code_block_does_not_inherit_its_tags_test() {
  let body = string.join(list.repeat("y", 400), "\n")
  let chunks = telegram_html.convert("```\n" <> body <> "\n```\n**tail**", 500)
  let assert Ok(last) = list.last(chunks)
  assert string.ends_with(last.html, "<b>tail</b>")
  assert list.all(chunks, fn(chunk) {
    count(chunk.html, "<pre>") == count(chunk.html, "</pre>")
    && count(chunk.html, "<b>") == count(chunk.html, "</b>")
  })
}

pub fn a_line_longer_than_the_limit_is_cut_without_breaking_a_tag_test() {
  let line = "**" <> string.repeat("word ", 400) <> "**"
  let chunks = telegram_html.convert(line, 500)
  assert list.length(chunks) > 1
  assert list.all(chunks, fn(chunk) {
    string.length(chunk.html) <= 500
    && count(chunk.html, "<b>") == count(chunk.html, "</b>")
  })
}

fn count(text: String, needle: String) -> Int {
  list.length(string.split(text, needle)) - 1
}

pub fn an_html_request_names_its_parse_mode_and_keeps_the_place_test() {
  let config =
    telegram.Config(
      token: "123:AA",
      api_base: "https://api.telegram.org",
      poll_seconds: 25,
      allowed_users: [1],
      identity: telegram.unknown,
    )
  let conversation =
    frontend.Conversation(
      id: "-100",
      label: "x",
      thread: 9,
      reply_to: 42,
      route: "",
    )
  let request = telegram.send_html(config, conversation, "<b>hi</b>", True)
  assert string.contains(request.body, "\"parse_mode\":\"HTML\"")
  assert string.contains(request.body, "\"message_thread_id\":9")
  assert string.contains(request.body, "reply_parameters")
  assert !string.contains(
    telegram.send_to(config, conversation, "hi", True).body,
    "parse_mode",
  )
}
