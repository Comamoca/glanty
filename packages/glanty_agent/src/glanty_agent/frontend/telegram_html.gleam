//// Model markdown to Telegram HTML, as pure functions.
////
//// Telegram has no table and no heading, and its MarkdownV2 parser rejects the
//// whole message over one unescaped character, which model output hits all the
//// time. Its HTML subset needs only `&`, `<` and `>` escaped, so that is the
//// target. The text is read into a small tree first (`Block` of `Inline`) and
//// printed from it, which is what keeps code content undecorated and every tag
//// closed.
////
//// Splitting happens on the printed lines, not on the source, so a message
//// never ends inside a tag: a code block that spans messages is closed at the
//// end of one and reopened at the start of the next.

import gleam/bool
import gleam/int
import gleam/list
import gleam/string

/// One line, or one run of lines, of the answer.
pub type Block {
  Heading(List(Inline))
  /// `depth` is the nesting level of the list item.
  Bullet(depth: Int, content: List(Inline))
  Paragraph(List(Inline))
  Blank
  /// A fenced block. `language` is empty when the fence named none.
  Code(language: String, lines: List(String))
  /// A markdown table, kept as the model aligned it.
  Table(lines: List(String))
}

/// Text within a line.
pub type Inline {
  Text(String)
  Bold(List(Inline))
  Italic(List(Inline))
  Strike(List(Inline))
  InlineCode(String)
  Link(label: List(Inline), url: String)
}

/// One message worth of output: the HTML to send, and the same content as plain
/// text for when Telegram refuses the HTML.
pub type Chunk {
  Chunk(html: String, plain: String)
}

/// Convert markdown to messages of at most `limit` characters of HTML.
pub fn convert(markdown: String, limit: Int) -> List(Chunk) {
  markdown |> parse |> render(limit)
}

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

pub fn parse(markdown: String) -> List(Block) {
  markdown
  |> string.replace("\r\n", "\n")
  |> string.split("\n")
  |> blocks([])
}

fn blocks(lines: List(String), done: List(Block)) -> List(Block) {
  case lines {
    [] -> list.reverse(done)
    [line, ..rest] -> {
      let trimmed = string.trim(line)
      case
        string.starts_with(trimmed, "```"),
        string.starts_with(trimmed, "|")
      {
        True, _ -> {
          let language = string.trim(string.drop_start(trimmed, 3))
          let #(body, after) = fenced(rest, [])
          blocks(after, [Code(language, body), ..done])
        }
        False, True -> {
          let #(rows, after) = table_rows(lines, [])
          blocks(after, [Table(rows), ..done])
        }
        False, False -> blocks(rest, [line_block(line, trimmed), ..done])
      }
    }
  }
}

/// Everything up to the closing fence. A fence the model never closed runs to
/// the end of the answer.
fn fenced(
  lines: List(String),
  body: List(String),
) -> #(List(String), List(String)) {
  case lines {
    [] -> #(list.reverse(body), [])
    [line, ..rest] ->
      case string.starts_with(string.trim(line), "```") {
        True -> #(list.reverse(body), rest)
        False -> fenced(rest, [line, ..body])
      }
  }
}

fn table_rows(
  lines: List(String),
  rows: List(String),
) -> #(List(String), List(String)) {
  case lines {
    [line, ..rest] ->
      case string.starts_with(string.trim(line), "|") {
        True -> table_rows(rest, [string.trim(line), ..rows])
        False -> #(list.reverse(rows), lines)
      }
    [] -> #(list.reverse(rows), [])
  }
}

fn line_block(line: String, trimmed: String) -> Block {
  case trimmed {
    "" -> Blank
    _ ->
      case heading(trimmed), bullet(line) {
        Ok(text), _ -> Heading(inlines(text))
        _, Ok(#(depth, text)) -> Bullet(depth, inlines(text))
        _, _ -> Paragraph(inlines(trimmed))
      }
  }
}

fn heading(trimmed: String) -> Result(String, Nil) {
  let rest = string.drop_start(trimmed, hashes(trimmed, 0))
  case hashes(trimmed, 0) {
    n if n >= 1 && n <= 6 ->
      case string.starts_with(rest, " ") {
        True -> Ok(string.trim(rest))
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn hashes(text: String, count: Int) -> Int {
  use <- bool.guard(when: !string.starts_with(text, "#"), return: count)
  hashes(string.drop_start(text, 1), count + 1)
}

fn bullet(line: String) -> Result(#(Int, String), Nil) {
  let body = string.trim_start(line)
  let indent = string.length(line) - string.length(body)
  case
    string.starts_with(body, "- ")
    || string.starts_with(body, "* ")
    || string.starts_with(body, "+ ")
  {
    True -> Ok(#(indent / 2, string.trim(string.drop_start(body, 2))))
    False -> Error(Nil)
  }
}

pub fn inlines(text: String) -> List(Inline) {
  scan(text, "", "", [])
}

/// Walk the text one character at a time. `plain` collects characters that have
/// no markup meaning; `before` is the character just read, which the underscore
/// rules need to leave `snake_case` alone.
fn scan(
  text: String,
  plain: String,
  before: String,
  done: List(Inline),
) -> List(Inline) {
  case string.pop_grapheme(text) {
    Error(Nil) -> finish(plain, done)
    Ok(#(char, rest)) -> {
      let literal = fn() { scan(rest, plain <> char, char, done) }
      let found = fn(inline, after) {
        scan(after, "", "", [inline, ..flush(plain, done)])
      }
      case char {
        "\\" ->
          escaped(rest, literal, fn(next, after) {
            scan(after, plain <> next, next, done)
          })
        "`" ->
          case string.split_once(rest, "`") {
            Ok(#(code, after)) if code != "" -> found(InlineCode(code), after)
            _ -> literal()
          }
        "*" | "_" -> emphasis(char, rest, before, literal, found)
        "~" -> strike(rest, literal, found)
        "[" ->
          case link(rest) {
            Ok(#(label, url, after)) -> found(Link(inlines(label), url), after)
            Error(Nil) -> literal()
          }
        _ -> literal()
      }
    }
  }
}

/// A backslash: the next character is taken literally when it is markup.
fn escaped(
  rest: String,
  literal: fn() -> List(Inline),
  keep: fn(String, String) -> List(Inline),
) -> List(Inline) {
  case string.pop_grapheme(rest) {
    Ok(#(next, after)) ->
      case string.contains("\\`*_[]()#~", next) {
        True -> keep(next, after)
        False -> literal()
      }
    Error(Nil) -> literal()
  }
}

/// `*` or `_`: bold when doubled, italic when single.
fn emphasis(
  char: String,
  rest: String,
  before: String,
  literal: fn() -> List(Inline),
  found: fn(Inline, String) -> List(Inline),
) -> List(Inline) {
  let double = char <> char
  let opens = char == "*" || !word_char(before)
  case string.starts_with(rest, char) && opens {
    True ->
      case enclosed(string.drop_start(rest, 1), double) {
        Ok(#(inner, after)) -> found(Bold(inlines(inner)), after)
        Error(Nil) -> literal()
      }
    False ->
      case opens {
        True ->
          case enclosed(rest, char) {
            Ok(#(inner, after)) -> found(Italic(inlines(inner)), after)
            Error(Nil) -> literal()
          }
        False -> literal()
      }
  }
}

/// `~~text~~`.
fn strike(
  rest: String,
  literal: fn() -> List(Inline),
  found: fn(Inline, String) -> List(Inline),
) -> List(Inline) {
  case string.starts_with(rest, "~") {
    True ->
      case enclosed(string.drop_start(rest, 1), "~~") {
        Ok(#(inner, after)) -> found(Strike(inlines(inner)), after)
        Error(Nil) -> literal()
      }
    False -> literal()
  }
}

fn flush(plain: String, done: List(Inline)) -> List(Inline) {
  case plain {
    "" -> done
    _ -> [Text(plain), ..done]
  }
}

fn finish(plain: String, done: List(Inline)) -> List(Inline) {
  list.reverse(flush(plain, done))
}

/// Text up to the closing `delimiter`, when it forms an emphasis span: not
/// empty, not padded with spaces, and for `_` not closed inside a word.
fn enclosed(text: String, delimiter: String) -> Result(#(String, String), Nil) {
  case string.split_once(text, delimiter) {
    // In `***`, the closing pair is the last two, so `*italic*` can end inside.
    Ok(#(inner, after)) -> {
      let #(inner, after) = case
        string.length(delimiter) == 2
        && string.starts_with(after, string.slice(delimiter, 0, 1))
      {
        True -> #(
          inner <> string.slice(delimiter, 0, 1),
          string.drop_start(after, 1),
        )
        False -> #(inner, after)
      }
      let padded =
        inner == ""
        || string.trim(inner) != inner
        || string.starts_with(inner, delimiter)
      let inside_word =
        string.starts_with(delimiter, "_")
        && case string.first(after) {
          Ok(next) -> word_char(next)
          Error(Nil) -> False
        }
      case padded || inside_word {
        True -> Error(Nil)
        False -> Ok(#(inner, after))
      }
    }
    Error(Nil) -> Error(Nil)
  }
}

fn link(text: String) -> Result(#(String, String, String), Nil) {
  use #(label, rest) <- try(string.split_once(text, "]("))
  use #(url, after) <- try(string.split_once(rest, ")"))
  case label != "" && !string.contains(label, "\n") && safe_url(url) {
    True -> Ok(#(label, url, after))
    False -> Error(Nil)
  }
}

fn try(
  result: Result(a, Nil),
  next: fn(a) -> Result(b, Nil),
) -> Result(b, Nil) {
  case result {
    Ok(value) -> next(value)
    Error(Nil) -> Error(Nil)
  }
}

fn safe_url(url: String) -> Bool {
  {
    string.starts_with(url, "http://")
    || string.starts_with(url, "https://")
    || string.starts_with(url, "mailto:")
    || string.starts_with(url, "tg://")
  }
  && !string.contains(url, " ")
}

fn word_char(char: String) -> Bool {
  char != "" && string.contains(word_characters, string.lowercase(char))
}

const word_characters = "abcdefghijklmnopqrstuvwxyz0123456789"

// ---------------------------------------------------------------------------
// Printing
// ---------------------------------------------------------------------------

/// Escape the three characters Telegram's HTML parser treats as markup.
pub fn escape(text: String) -> String {
  text
  |> string.replace("&", "&amp;")
  |> string.replace("<", "&lt;")
  |> string.replace(">", "&gt;")
}

fn escape_attribute(text: String) -> String {
  text |> escape |> string.replace("\"", "&quot;")
}

fn inline_html(content: List(Inline), bold: Bool) -> String {
  content
  |> list.map(fn(inline) {
    case inline {
      Text(text) -> escape(text)
      Bold(inner) ->
        case bold {
          True -> inline_html(inner, True)
          False -> "<b>" <> inline_html(inner, True) <> "</b>"
        }
      Italic(inner) -> "<i>" <> inline_html(inner, bold) <> "</i>"
      Strike(inner) -> "<s>" <> inline_html(inner, bold) <> "</s>"
      InlineCode(code) -> "<code>" <> escape(code) <> "</code>"
      Link(label, url) ->
        "<a href=\""
        <> escape_attribute(url)
        <> "\">"
        <> inline_html(label, bold)
        <> "</a>"
    }
  })
  |> string.concat
}

/// A line as it prints, with its markup stripped for the plain-text fallback.
type Line {
  Line(html: String, plain: String)
}

fn line_of(block: Block, source: String) -> Line {
  case block {
    Heading(content) ->
      Line("<b>" <> inline_html(content, True) <> "</b>", source)
    Bullet(depth, content) ->
      Line(
        string.repeat("  ", depth) <> "• " <> inline_html(content, False),
        source,
      )
    Paragraph(content) -> Line(inline_html(content, False), source)
    Blank | Code(_, _) | Table(_) -> Line("", "")
  }
}

/// What the packer has so far: finished messages (newest first), and the one
/// being filled with its length in characters.
type Pack {
  Pack(done: List(Chunk), html: String, plain: String, size: Int)
}

/// Print blocks as messages of at most `limit` characters of HTML.
pub fn render(blocks: List(Block), limit: Int) -> List(Chunk) {
  let limit = int.max(limit, 200)
  let packed =
    list.fold(blocks, Pack([], "", "", 0), fn(pack, block) {
      case block {
        Blank -> add_line(pack, Line("", ""), limit)
        Code(language, lines) ->
          add_pre(
            pack,
            "<pre><code" <> language_class(language) <> ">",
            "</code></pre>",
            lines,
            limit,
          )
        Table(lines) -> add_pre(pack, "<pre>", "</pre>", lines, limit)
        _ -> add_text(pack, block, limit)
      }
    })
  list.reverse(close(packed).done)
}

fn language_class(language: String) -> String {
  let name =
    language
    |> string.to_graphemes
    |> list.take(20)
    |> list.filter(fn(char) { word_char(char) || string.contains("-+_#", char) })
    |> string.concat
  case name {
    "" -> ""
    _ -> " class=\"language-" <> string.lowercase(name) <> "\""
  }
}

/// Finish the message being filled. Blank lines at its ends are dropped, and a
/// message with nothing left is not sent: Telegram refuses empty text.
fn close(pack: Pack) -> Pack {
  let html = string.trim_end(pack.html)
  let plain = string.trim_end(pack.plain)
  case string.trim(html) {
    "" -> Pack(..pack, html: "", plain: "", size: 0)
    _ -> Pack([Chunk(html, plain), ..pack.done], "", "", 0)
  }
}

fn add_line(pack: Pack, line: Line, limit: Int) -> Pack {
  let width = string.length(line.html)
  case pack.size == 0 && line.html == "" {
    True -> pack
    False -> {
      let extra = case pack.size {
        0 -> width
        _ -> width + 1
      }
      case pack.size + extra <= limit {
        True ->
          Pack(
            ..pack,
            html: join(pack.html, line.html),
            plain: join(pack.plain, line.plain),
            size: pack.size + extra,
          )
        False -> add_line(close(pack), line, limit)
      }
    }
  }
}

fn join(current: String, line: String) -> String {
  case current {
    "" -> line
    _ -> current <> "\n" <> line
  }
}

/// A heading, bullet or paragraph. One that cannot fit even alone is cut as
/// plain text, escaped, rather than between a tag's brackets.
fn add_text(pack: Pack, block: Block, limit: Int) -> Pack {
  let source = source_of(block)
  let line = line_of(block, source)
  case string.length(line.html) <= limit {
    True -> add_line(pack, line, limit)
    False ->
      cut(source, int.max(limit / 6, 1))
      |> list.fold(pack, fn(pack, piece) {
        add_line(pack, Line(escape(piece), piece), limit)
      })
  }
}

fn source_of(block: Block) -> String {
  case block {
    Heading(content) -> plain_of(content)
    Bullet(depth, content) ->
      string.repeat("  ", depth) <> "• " <> plain_of(content)
    Paragraph(content) -> plain_of(content)
    _ -> ""
  }
}

fn plain_of(content: List(Inline)) -> String {
  content
  |> list.map(fn(inline) {
    case inline {
      Text(text) -> text
      InlineCode(code) -> code
      Bold(inner) | Italic(inner) | Strike(inner) -> plain_of(inner)
      Link(label, url) -> plain_of(label) <> " (" <> url <> ")"
    }
  })
  |> string.concat
}

fn cut(text: String, size: Int) -> List(String) {
  case string.length(text) <= size {
    True -> [text]
    False -> [
      string.slice(text, 0, size),
      ..cut(string.drop_start(text, size), size)
    ]
  }
}

/// Lines inside `<pre>`. Each message gets its own open and close, so a block
/// that spans messages is closed and reopened rather than left dangling.
fn add_pre(
  pack: Pack,
  open: String,
  close_tag: String,
  lines: List(String),
  limit: Int,
) -> Pack {
  let overhead = string.length(open) + string.length(close_tag)
  // Escaping can turn one character into five, so a raw line this long always
  // fits a message by itself.
  let room = int.max({ limit - overhead } / 5, 1)
  let lines = list.flat_map(lines, fn(line) { cut(line, room) })
  pre_lines(pack, open, close_tag, lines, [], limit)
}

fn pre_lines(
  pack: Pack,
  open: String,
  close_tag: String,
  lines: List(String),
  group: List(String),
  limit: Int,
) -> Pack {
  case lines {
    [] -> emit_pre(pack, open, close_tag, group, limit)
    [line, ..rest] -> {
      let candidate = list.append(group, [line])
      let html = pre_html(open, close_tag, candidate)
      let extra = case pack.size {
        0 -> string.length(html)
        _ -> string.length(html) + 1
      }
      case pack.size + extra <= limit {
        True -> pre_lines(pack, open, close_tag, rest, candidate, limit)
        False ->
          case group {
            [] -> pre_lines(close(pack), open, close_tag, lines, [], limit)
            _ ->
              pre_lines(
                close(emit_pre(pack, open, close_tag, group, limit)),
                open,
                close_tag,
                lines,
                [],
                limit,
              )
          }
      }
    }
  }
}

fn pre_html(open: String, close_tag: String, lines: List(String)) -> String {
  open <> escape(string.join(lines, "\n")) <> close_tag
}

fn emit_pre(
  pack: Pack,
  open: String,
  close_tag: String,
  group: List(String),
  limit: Int,
) -> Pack {
  case group {
    [] -> pack
    _ ->
      add_line(
        pack,
        Line(pre_html(open, close_tag, group), string.join(group, "\n")),
        limit,
      )
  }
}
