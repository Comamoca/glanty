//// A check on how an answer sounds, made before it is sent.
////
//// An agent with a character card drifts: after a long tool run it starts
//// writing like a report, with the formal endings and stiff vocabulary the
//// card says the character never uses. This module finds that drift in a
//// finished answer, and `serve` sends the answer back to be rewritten in the
//// character's voice — same content, different wording — before the user sees
//// it.
////
//// Which words give the drift away belongs to the character, not to the agent,
//// so the rules come from a file (`GLANTY_TONE_RULES`). Each rule is a regular
//// expression and the reason and fix to report when it matches. The match is
//// what decides: a rule whose pattern is found fails the answer.
////
//// An external judge, Jev (`api.typesafe.ai`), can be asked as well. It reads
//// the card and the answer and scores each question from 0 to 1. Its scores
//// were measured to be wrong in both directions — a plain "確認した。" scored
//// high for politeness and "組み込みました。" scored low — so a score alone
//// never fails an answer that a pattern did not. Scores only confirm a run of
//// stiff words, and raise a warning that is logged. When Jev cannot be reached,
//// the patterns still apply: they run locally and cannot be down.
////
//// Quoted text is not the speaker's own voice, so it is removed before any
//// pattern is matched: an answer that explains the word "です" must not fail
//// for containing it.
////
//// What counts as quoted, and the punctuation used when words are listed back
//// to the model, depend on the language the character speaks. They come from
//// the rules file's `style` as well (see `Style`); the defaults suit Japanese.

import filepath
import glanty_agent/pattern
import glanty_llm.{type HttpRequest, HttpRequest}
import glanty_llm/host
import glanty_value
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import simplifile

/// One way an answer can fall out of character.
pub type Rule {
  Rule(
    /// The key Jev's answer comes back under, and the name logged.
    name: String,
    /// What Jev is asked about this rule, or `""` not to ask.
    question: String,
    /// A regular expression whose match fails the answer, or `""` for a rule
    /// that is decided by Jev's score alone.
    pattern: String,
    /// The score at which a rule without a pattern fails the answer.
    threshold: Float,
    /// Why the answer failed, as told to the model that rewrites it.
    reason: String,
    /// How to fix it, likewise.
    fix: String,
  )
}

/// Stiff vocabulary: words that are fine one at a time and a report when
/// they pile up. It fails an answer only when the words are dense and Jev's
/// overall score agrees, because a long answer naturally holds a few.
pub type Stiff {
  Stiff(pattern: String, per_chars: Int, reason: String, fix: String)
}

/// How to reach Jev.
pub type Judge {
  Judge(url: String, key: String, model: String)
}

pub type Config {
  Config(
    rules: List(Rule),
    stiff: Option(Stiff),
    /// The overall question Jev is asked, under the name `violates_tone`.
    verdict: String,
    /// The overall score that confirms stiff words, and that raises a warning
    /// on an answer no pattern failed.
    warn_at: Float,
    /// How many rewrites an answer gets before it is sent as it stands.
    attempts: Int,
    /// The character card, given to Jev so it judges against the character
    /// rather than against plain Japanese.
    card: Option(glanty_value.Value),
    judge: Option(Judge),
    /// A file every verdict is appended to as one JSON line, for measuring how
    /// often answers are sent back and for what.
    log: Option(String),
    /// What the gate remembers of the answers it sent back, so the next ones
    /// are written in character to begin with.
    learning: Option(Learning),
    /// Language-dependent punctuation.
    style: Style,
  )
}

/// The punctuation the gate relies on, which depends on the language the
/// character speaks.
pub type Style {
  Style(
    /// A regular expression for stretches that are not the speaker's own
    /// words (quotations, code), removed before any pattern is matched.
    quotes: String,
    /// What each removed stretch is replaced with.
    placeholder: String,
    /// Between words when several are listed.
    separator: String,
    /// Around one example word.
    word_open: String,
    word_close: String,
    /// Around the stiff words added to the stiff reason.
    aside_open: String,
    aside_close: String,
  )
}

/// Quoted stretches, which are someone else's words or words talked about.
/// The bound keeps a stray opening bracket from swallowing the whole answer.
/// A fenced code block is not speech either, whatever its length: a `# `
/// comment or a `- ` in YAML would otherwise read as a heading or a list. It
/// comes first so its backticks are not taken for inline code.
pub const default_quotes =
  "```[\\s\\S]*?```|「[^」]{0,60}」|『[^』]{0,60}』|\"[^\"]{0,60}\"|`[^`]{0,60}`"

/// Punctuation for a character that speaks Japanese.
pub const default_style =
  Style(
    quotes: default_quotes,
    placeholder: "〓",
    separator: "、",
    word_open: "「",
    word_close: "」",
    aside_open: "（",
    aside_close: "）",
  )

/// Learning from what was sent back.
///
/// Every answer that fails leaves one line per rule that fired in `path`. Each
/// turn reads the recent ones back, counts them by rule, and puts the most
/// frequent fixes into the system prompt, so the model is warned about its own
/// habits before it writes rather than corrected after.
///
/// Only recent failures count — the last `window` lines, and none older than
/// `days` — so a habit the model has dropped stops being mentioned. The file
/// is only ever appended to, which is what lets turns running at the same time
/// all record what they saw without overwriting each other.
pub type Learning {
  Learning(path: String, days: Int, top: Int, window: Int)
}

/// Where the lessons are kept when `GLANTY_TONE_KNOWLEDGE` does not say,
/// relative to the working directory.
pub const default_knowledge = ".glanty/tone-knowledge.jsonl"

pub const default_learning =
  Learning(path: default_knowledge, days: 30, top: 5, window: 200)

/// One rule that fired, by name, with the stretch of text that made it fire
/// (`""` when it was a score and not a word). Stiff vocabulary fires as
/// `stiff`.
pub type Hit {
  Hit(rule: String, word: String)
}

/// The name stiff vocabulary is recorded under.
pub const stiff_rule = "stiff"

/// The name Jev's overall score comes back under.
pub const verdict_key = "violates_tone"

pub const default_attempts = 3

pub const default_warn_at = 0.75

pub const default_judge_url = "https://api.typesafe.ai/v1/systemone"

pub const default_judge_model = "jev-latest"

/// What came of checking one answer.
pub type Verdict {
  Verdict(
    pass: Bool,
    /// Why it failed, one per rule that fired.
    reasons: List(String),
    /// How to fix it, in the same order, without repeats.
    fixes: List(String),
    /// The stretches of text that made the rules fire.
    words: List(String),
    /// A note on an answer that passed but that Jev found off.
    warning: Option(String),
    /// Jev's scores, empty when it was not asked or could not answer.
    scores: Dict(String, Float),
    /// Why Jev could not be asked, when it was meant to be.
    trouble: Option(String),
    /// Which rules fired, in the order of `reasons`.
    hits: List(Hit),
  )
}

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

/// Read the gate from the environment.
///
///   GLANTY_TONE_RULES           the rules file. Unset disables the gate
///   GLANTY_TONE_CARD            the character card to give Jev. Defaults to
///                               the rules file's `card`, then to
///                               GLANTY_SYSTEM_PROMPT_FILE when it is a `.json`
///   GLANTY_JEV_API_KEY          Jev's key, or
///   GLANTY_JEV_API_KEY_FILE     a file holding it. Without a key, Jev is not
///                               asked and the patterns decide alone
///   GLANTY_JEV_URL              default https://api.typesafe.ai/v1/systemone
///   GLANTY_JEV_MODEL            default jev-latest
///   GLANTY_TONE_LOG             a file to append every verdict to
///   GLANTY_TONE_KNOWLEDGE       where to keep what was sent back, which is
///                               fed into later turns. Default
///                               .glanty/tone-knowledge.jsonl; `off` stops
///                               the learning
pub fn from_environment() -> Result(Option(Config), String) {
  case env("GLANTY_TONE_RULES") {
    "" -> Ok(None)
    path -> {
      use document <- result.try(read(path))
      use config <- result.try(
        parse(document)
        |> result.map_error(fn(reason) { path <> ": " <> reason }),
      )
      use card <- result.try(card_from_environment(config.card))
      use judge <- result.try(judge_from_environment())
      Ok(Some(
        Config(
          ..config,
          card: card,
          judge: judge,
          log: case env("GLANTY_TONE_LOG") {
            "" -> None
            log -> Some(log)
          },
          learning: case config.learning, env("GLANTY_TONE_KNOWLEDGE") {
            None, _ | _, "off" -> None
            Some(learning), "" -> Some(learning)
            Some(learning), path -> Some(Learning(..learning, path: path))
          },
        ),
      ))
    }
  }
}

/// Read a rules file.
///
///     {
///       "verdict": "the card's way of speaking is not kept",
///       "warn_at": 0.75,
///       "attempts": 3,
///       "card": "cards/someone.json",
///       "rules": [
///         {"name": "desu_masu", "question": "...", "pattern": "(です|ます)",
///          "reason": "...", "fix": "..."}
///       ],
///       "stiff": {"pattern": "(本件|実施)", "per_chars": 80,
///                 "reason": "...", "fix": "..."},
///       "learning": {"days": 30, "top": 5},
///       "style": {"quotes": "\"[^\"]{0,60}\"", "placeholder": "_",
///                 "separator": ", ", "word": ["\"", "\""],
///                 "aside": [" (", ")"]}
///     }
///
/// The card named here is only a path; `from_environment` reads it.
/// Every field of `style` is optional and falls back to `default_style`.
/// `learning` may be `false` to keep the gate from learning; left out, it
/// learns with the defaults.
pub fn parse(document: String) -> Result(Config, String) {
  let rule = {
    use name <- decode.field("name", decode.string)
    use question <- decode.optional_field("question", "", decode.string)
    use pattern <- decode.optional_field("pattern", "", decode.string)
    use threshold <- decode.optional_field("threshold", 0.8, number())
    use reason <- decode.optional_field("reason", name, decode.string)
    use fix <- decode.optional_field("fix", "", decode.string)
    decode.success(Rule(name:, question:, pattern:, threshold:, reason:, fix:))
  }
  let stiff = {
    use pattern <- decode.field("pattern", decode.string)
    use per_chars <- decode.optional_field("per_chars", 80, decode.int)
    use reason <- decode.optional_field(
      "reason",
      "stiff words pile up",
      decode.string,
    )
    use fix <- decode.optional_field("fix", "", decode.string)
    decode.success(Stiff(pattern:, per_chars:, reason:, fix:))
  }
  let decoder = {
    use rules <- decode.optional_field("rules", [], decode.list(rule))
    use stiff <- decode.optional_field("stiff", None, decode.map(stiff, Some))
    use verdict <- decode.optional_field(
      "verdict",
      "the character's way of speaking is not kept",
      decode.string,
    )
    use warn_at <- decode.optional_field("warn_at", default_warn_at, number())
    use attempts <- decode.optional_field(
      "attempts",
      default_attempts,
      decode.int,
    )
    use card <- decode.optional_field("card", "", decode.string)
    use learning <- decode.optional_field(
      "learning",
      Some(default_learning),
      learning_decoder(),
    )
    use style <- decode.optional_field("style", default_style, style_decoder())
    decode.success(#(
      rules,
      stiff,
      verdict,
      warn_at,
      attempts,
      card,
      learning,
      style,
    ))
  }
  case json.parse(document, decoder) {
    Error(_) -> Error("not a tone rules file")
    Ok(#([], None, _, _, _, _, _, _)) -> Error("the rules file has no rules")
    Ok(#(rules, stiff, verdict, warn_at, attempts, card, learning, style)) ->
      Ok(Config(
        rules: rules,
        stiff: stiff,
        verdict: verdict,
        warn_at: warn_at,
        attempts: int.max(attempts, 0),
        card: case card {
          "" -> None
          path -> Some(glanty_value.Text(path))
        },
        judge: None,
        log: None,
        learning: learning,
        style: style,
      ))
  }
}

/// An object whose fields override `default_style`. `word` and `aside` are
/// each a pair of strings: what goes before and what goes after.
fn style_decoder() -> decode.Decoder(Style) {
  let pair = fn(default: #(String, String)) {
    use found <- decode.then(decode.list(decode.string))
    case found {
      [open, close] -> decode.success(#(open, close))
      _ -> decode.failure(default, "a pair of strings")
    }
  }
  let defaults = default_style
  use quotes <- decode.optional_field("quotes", defaults.quotes, decode.string)
  use placeholder <- decode.optional_field(
    "placeholder",
    defaults.placeholder,
    decode.string,
  )
  use separator <- decode.optional_field(
    "separator",
    defaults.separator,
    decode.string,
  )
  let word_default = #(defaults.word_open, defaults.word_close)
  use word <- decode.optional_field("word", word_default, pair(word_default))
  let aside_default = #(defaults.aside_open, defaults.aside_close)
  use aside <- decode.optional_field(
    "aside",
    aside_default,
    pair(aside_default),
  )
  decode.success(Style(
    quotes:,
    placeholder:,
    separator:,
    word_open: word.0,
    word_close: word.1,
    aside_open: aside.0,
    aside_close: aside.1,
  ))
}

/// `false` for no learning, or an object whose fields override the defaults.
fn learning_decoder() -> decode.Decoder(Option(Learning)) {
  let settings = {
    use days <- decode.optional_field("days", default_learning.days, decode.int)
    use top <- decode.optional_field("top", default_learning.top, decode.int)
    use window <- decode.optional_field(
      "window",
      default_learning.window,
      decode.int,
    )
    decode.success(Some(
      Learning(
        ..default_learning,
        days: int.max(days, 1),
        top: int.max(top, 1),
        window: int.max(window, 1),
      ),
    ))
  }
  decode.one_of(settings, [
    decode.bool
    |> decode.map(fn(on) {
      case on {
        True -> Some(default_learning)
        False -> None
      }
    }),
  ])
}

fn number() -> decode.Decoder(Float) {
  decode.one_of(decode.float, [decode.map(decode.int, int.to_float)])
}

/// The card to give Jev: `GLANTY_TONE_CARD`, the rules file's own, or the
/// system prompt when that is a card. `named` holds the rules file's path, if
/// it gave one, as a `Text`.
fn card_from_environment(
  named: Option(glanty_value.Value),
) -> Result(Option(glanty_value.Value), String) {
  let prompt = env("GLANTY_SYSTEM_PROMPT_FILE")
  let path = case env("GLANTY_TONE_CARD"), named {
    "", Some(glanty_value.Text(path)) -> path
    "", _ ->
      case string.ends_with(string.lowercase(prompt), ".json") {
        True -> prompt
        False -> ""
      }
    path, _ -> path
  }
  case path {
    "" -> Ok(None)
    path -> {
      use document <- result.try(read(path))
      use card <- result.try(
        glanty_value.parse(document)
        |> result.map_error(fn(reason) { path <> ": " <> reason }),
      )
      Ok(Some(card_data(card)))
    }
  }
}

/// A V2 card keeps the character under `data`; a V1 card is the character.
/// Jev is given the character itself: wrapped, it judges far more leniently.
pub fn card_data(card: glanty_value.Value) -> glanty_value.Value {
  case card {
    glanty_value.Object(fields) ->
      case list.key_find(fields, "data") {
        Ok(glanty_value.Object(_) as data) -> data
        _ -> card
      }
    _ -> card
  }
}

fn judge_from_environment() -> Result(Option(Judge), String) {
  use key <- result.try(case env("GLANTY_JEV_API_KEY") {
    "" ->
      case env("GLANTY_JEV_API_KEY_FILE") {
        "" -> Ok("")
        path -> read(path) |> result.map(string.trim)
      }
    key -> Ok(key)
  })
  case key {
    "" -> Ok(None)
    key ->
      Ok(
        Some(
          Judge(
            key: key,
            url: case env("GLANTY_JEV_URL") {
              "" -> default_judge_url
              url -> url
            },
            model: case env("GLANTY_JEV_MODEL") {
              "" -> default_judge_model
              model -> model
            },
          ),
        ),
      )
  }
}

fn env(name: String) -> String {
  string.trim(host.getenv(name))
}

fn read(path: String) -> Result(String, String) {
  simplifile.read(path)
  |> result.map_error(fn(error) {
    "could not read " <> path <> ": " <> simplifile.describe_error(error)
  })
}

// ---------------------------------------------------------------------------
// Judging, as pure functions
// ---------------------------------------------------------------------------

/// `text` with every stretch `style.quotes` matches replaced by the
/// placeholder.
pub fn strip_quotes(style: Style, text: String) -> String {
  pattern.replace(style.quotes, text, style.placeholder)
}

/// Decide on an answer, given whatever scores Jev returned (none at all when
/// it was not asked).
pub fn judge(
  config: Config,
  text: String,
  scores: Dict(String, Float),
) -> Verdict {
  let style = config.style
  let clean = strip_quotes(style, text)
  let fired =
    list.filter_map(config.rules, fn(rule) {
      case rule.pattern {
        "" ->
          case dict.get(scores, rule.name) {
            Ok(score) if score >=. rule.threshold ->
              Ok(#(rule.reason, rule.fix, "", rule.name))
            _ -> Error(Nil)
          }
        expression ->
          pattern.find(expression, clean)
          |> result.map(fn(found) {
            #(rule.reason, rule.fix, string.trim(found), rule.name)
          })
      }
    })
  let overall = dict.get(scores, verdict_key) |> result.unwrap(0.0)
  let fired = case config.stiff {
    None -> fired
    Some(stiff) -> {
      let words = pattern.all(stiff.pattern, clean)
      let count = list.length(words)
      case
        count >= 2
        && count * stiff.per_chars >= string.length(text)
        && overall >=. config.warn_at
      {
        True ->
          list.append(fired, [
            #(
              stiff.reason
                <> style.aside_open
                <> string.join(
                list.take(list.unique(words), 3),
                style.separator,
              )
                <> style.aside_close,
              stiff.fix,
              string.join(list.unique(words), style.separator),
              stiff_rule,
            ),
          ])
        False -> fired
      }
    }
  }
  let pass = fired == []
  Verdict(
    pass: pass,
    reasons: list.map(fired, fn(hit) { hit.0 }),
    fixes: fired
      |> list.map(fn(hit) { hit.1 })
      |> list.filter(fn(fix) { fix != "" })
      |> list.unique,
    words: fired
      |> list.map(fn(hit) { hit.2 })
      |> list.filter(fn(word) { word != "" }),
    warning: case pass && overall >=. config.warn_at {
      True ->
        Some(
          config.verdict
          <> " (overall "
          <> float.to_string(float.to_precision(overall, 2))
          <> "; no word gives it away, so it is sent)",
        )
      False -> None
    },
    scores: scores,
    trouble: None,
    hits: list.map(fired, fn(hit) { Hit(rule: hit.3, word: hit.2) }),
  )
}

/// The questions Jev is asked: the overall one and every rule that has one.
pub fn questions(config: Config) -> json.Json {
  let noul = fn(instructions) {
    json.object([
      #("type", json.string("noul")),
      #("instructions", json.string(instructions)),
    ])
  }
  json.object([
    #(verdict_key, noul(config.verdict)),
    ..list.filter_map(config.rules, fn(rule) {
      case rule.question {
        "" -> Error(Nil)
        question -> Ok(#(rule.name, noul(question)))
      }
    })
  ])
}

/// The request that asks Jev about an answer.
pub fn request(config: Config, judge: Judge, text: String) -> HttpRequest {
  let card = case config.card {
    Some(card) -> glanty_value.to_json(card)
    None -> json.object([])
  }
  HttpRequest(
    method: "POST",
    url: judge.url,
    headers: [
      #("content-type", "application/json"),
      #("authorization", "Bearer " <> judge.key),
    ],
    body: json.to_string(
      json.object([
        #("model", json.string(judge.model)),
        #(
          "state",
          json.object([#("card", card), #("candidate", json.string(text))]),
        ),
        #("questions", questions(config)),
      ]),
    ),
  )
}

/// Read Jev's answer: one score per question.
pub fn scores_of(body: String) -> Result(Dict(String, Float), String) {
  let score = {
    use value <- decode.optional_field("noul", 0.0, number())
    decode.success(value)
  }
  json.parse(body, decode.at(["answers"], decode.dict(decode.string, score)))
  |> result.replace_error("jev answered in an unexpected shape")
}

/// What the model that rewrites an answer is told.
pub fn brief(config: Config, verdict: Verdict, draft: String) -> String {
  let lines =
    list.flatten([
      ["Your reply below breaks the character's way of speaking. Why:"],
      list.map(verdict.reasons, fn(reason) { "- " <> reason }),
      case verdict.words {
        [] -> []
        words -> [
          "- the words that gave it away: "
          <> string.join(words, config.style.separator),
        ]
      },
      case verdict.fixes {
        [] -> []
        fixes -> ["How to fix it:", ..list.map(fixes, fn(fix) { "- " <> fix })]
      },
      [
        "Rewrite it. Keep every fact, figure, name, link and code block exactly as it is, and change only endings and word choice. Answer with the rewritten reply alone, with no preface.",
        "---",
        draft,
      ],
    ])
  string.join(lines, "\n")
}

// ---------------------------------------------------------------------------
// Learning, as pure functions
// ---------------------------------------------------------------------------

/// A habit the model was corrected for recently.
pub type Lesson {
  Lesson(
    rule: String,
    reason: String,
    fix: String,
    /// How often it was sent back for this within the window.
    count: Int,
    /// What it actually wrote, newest first, without repeats.
    words: List(String),
    /// When it last happened, in milliseconds since the epoch.
    last: Int,
  )
}

/// The lines to record for an answer that was sent back: one per rule that
/// fired, with the time and the words.
pub fn lesson_lines(verdict: Verdict, now: Int) -> List(String) {
  list.map(verdict.hits, fn(hit) {
    json.to_string(
      json.object([
        #("at", json.int(now)),
        #("rule", json.string(hit.rule)),
        #("word", json.string(hit.word)),
      ]),
    )
  })
}

/// The lessons in a record, most frequent first.
///
/// Only the last `window` lines count, and only those from the last `days`
/// days. A rule the rules file no longer has is left out: its fix would be
/// advice about a rule nobody checks any more. Lines that cannot be read are
/// skipped, so a torn write costs one lesson and not the rest.
pub fn lessons_from(
  config: Config,
  learning: Learning,
  record: String,
  now: Int,
) -> List(Lesson) {
  let since = now - learning.days * 86_400_000
  let entry = {
    use at <- decode.field("at", decode.int)
    use rule <- decode.field("rule", decode.string)
    use word <- decode.optional_field("word", "", decode.string)
    decode.success(#(at, rule, word))
  }
  string.split(record, "\n")
  |> list.filter(fn(line) { string.trim(line) != "" })
  |> list.reverse
  |> list.take(learning.window)
  // Newest first from here on, so words and `last` come out newest first.
  |> list.filter_map(fn(line) { json.parse(line, entry) })
  |> list.filter(fn(entry) { entry.0 >= since })
  |> list.fold(dict.new(), fn(found, entry) {
    let #(at, rule, word) = entry
    case dict.get(found, rule) {
      Error(Nil) -> {
        use #(reason, fix) <- result_or(advice(config, rule), found)
        dict.insert(
          found,
          rule,
          Lesson(rule:, reason:, fix:, count: 1, words: words([word]), last: at),
        )
      }
      Ok(lesson) ->
        dict.insert(
          found,
          rule,
          Lesson(
            ..lesson,
            count: lesson.count + 1,
            words: words(list.append(lesson.words, [word])),
          ),
        )
    }
  })
  |> dict.values
  |> list.sort(fn(a, b) {
    case int.compare(b.count, a.count) {
      order.Eq -> int.compare(b.last, a.last)
      other -> other
    }
  })
  |> list.take(learning.top)
}

fn result_or(found: Result(a, Nil), otherwise: b, next: fn(a) -> b) -> b {
  case found {
    Ok(value) -> next(value)
    Error(Nil) -> otherwise
  }
}

/// At most three examples, without repeats or blanks.
fn words(words: List(String)) -> List(String) {
  words
  |> list.filter(fn(word) { word != "" })
  |> list.unique
  |> list.take(3)
}

/// The reason and fix the rules file gives a rule.
fn advice(config: Config, rule: String) -> Result(#(String, String), Nil) {
  case rule == stiff_rule, config.stiff {
    True, Some(stiff) -> Ok(#(stiff.reason, stiff.fix))
    True, None -> Error(Nil)
    False, _ ->
      list.find(config.rules, fn(found) { found.name == rule })
      |> result.map(fn(found) { #(found.reason, found.fix) })
  }
}

/// What the system prompt is given about recent habits, or `""` when there
/// are none.
///
/// It says what to do, not only what went wrong: the fix comes first, and
/// the reason and the words the model actually used follow, so it can
/// recognise its own phrasing.
pub fn guidance(style: Style, lessons: List(Lesson)) -> String {
  case lessons {
    [] -> ""
    lessons ->
      string.join(
        [
          "# Voice reminders",
          "Recent replies were sent back for breaking the character's way of speaking. Before you send anything, check it against these, most frequent first:",
          ..list.map(lessons, fn(lesson) {
            let fix = case lesson.fix {
              "" -> lesson.reason
              fix -> fix
            }
            "- "
            <> fix
            <> " ("
            <> lesson.reason
            <> "; "
            <> int.to_string(lesson.count)
            <> case lesson.count {
              1 -> " time"
              _ -> " times"
            }
            <> case lesson.words {
              [] -> ""
              words ->
                ", for example "
                <> string.join(
                  list.map(words, fn(word) {
                    style.word_open <> word <> style.word_close
                  }),
                  "",
                )
            }
            <> ")"
          })
        ],
        "\n",
      )
  }
}

// ---------------------------------------------------------------------------
// Effects
// ---------------------------------------------------------------------------

/// What the gate has learned, ready for the system prompt: `""` when it does
/// not learn or has nothing to say. Reading fails quietly, because a missing
/// record is the normal state of a gate that has never sent anything back.
pub fn learned(config: Config) -> String {
  case config.learning {
    None -> ""
    Some(learning) ->
      case simplifile.read(learning.path) {
        Ok(record) ->
          guidance(config.style, lessons_from(config, learning, record, now()))
        Error(simplifile.Enoent) -> ""
        Error(error) -> {
          log(
            "could not read the lessons in "
            <> learning.path
            <> ": "
            <> simplifile.describe_error(error),
          )
          ""
        }
      }
  }
}

/// Add an answer that was sent back to the record.
fn remember(config: Config, verdict: Verdict) -> Nil {
  case config.learning, verdict.pass {
    Some(learning), False -> {
      let lines = lesson_lines(verdict, now())
      let written =
        simplifile.create_directory_all(filepath.directory_name(learning.path))
        |> result.try(fn(_) {
          simplifile.append(learning.path, string.join(lines, "\n") <> "\n")
        })
      case written {
        Ok(Nil) -> Nil
        Error(error) ->
          log(
            "could not record a lesson in "
            <> learning.path
            <> ": "
            <> simplifile.describe_error(error),
          )
      }
    }
    _, _ -> Nil
  }
}

@external(erlang, "glanty_agent_ffi", "wall_ms")
@external(javascript, "./ffi.mjs", "wallMs")
fn now() -> Int

/// Check an answer: ask Jev if it is configured, then judge.
///
/// Jev failing is not the answer failing. The patterns are judged without
/// scores and the trouble is recorded, because an answer held back by a
/// judge that is down is worse than an answer in the wrong voice.
pub fn check(config: Config, text: String) -> Verdict {
  let #(scores, trouble) = case config.judge {
    None -> #(dict.new(), None)
    Some(judge) ->
      case
        host.send(request(config, judge, text))
        |> result.try(fn(response) {
          case response.status {
            200 -> scores_of(response.body)
            status ->
              Error(
                "jev answered "
                <> int.to_string(status)
                <> ": "
                <> string.slice(response.body, 0, 200),
              )
          }
        })
      {
        Ok(scores) -> #(scores, None)
        Error(reason) -> #(dict.new(), Some(reason))
      }
  }
  let verdict = Verdict(..judge(config, text, scores), trouble: trouble)
  record(config, text, verdict)
  remember(config, verdict)
  verdict
}

/// Log a verdict to the terminal, and append it to the log file if there is
/// one. Neither may fail the turn.
fn record(config: Config, text: String, verdict: Verdict) -> Nil {
  case verdict.trouble {
    Some(reason) -> log("jev skipped, patterns only: " <> reason)
    None -> Nil
  }
  case verdict.pass, verdict.warning {
    True, None -> Nil
    True, Some(warning) -> log("passed with a warning: " <> warning)
    False, _ -> log("sent back: " <> string.join(verdict.reasons, ", "))
  }
  case config.log {
    None -> Nil
    Some(path) -> {
      let line =
        json.to_string(
          json.object([
            #("pass", json.bool(verdict.pass)),
            #("reasons", json.array(verdict.reasons, json.string)),
            #("words", json.array(verdict.words, json.string)),
            #("warning", json.nullable(verdict.warning, json.string)),
            #("scores", json.dict(verdict.scores, fn(key) { key }, json.float)),
            #("error", json.nullable(verdict.trouble, json.string)),
            #("text", json.string(text)),
          ]),
        )
      case simplifile.append(path, line <> "\n") {
        Ok(Nil) -> Nil
        Error(error) ->
          log(
            "could not write "
            <> path
            <> ": "
            <> simplifile.describe_error(error),
          )
      }
    }
  }
}

fn log(line: String) -> Nil {
  io.println("tone> " <> line)
}
