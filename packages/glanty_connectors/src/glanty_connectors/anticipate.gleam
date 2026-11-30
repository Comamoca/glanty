//// Acting ahead of the user: from what the accounts show to what is worth
//// looking into before the user asks.
////
//// The watcher already decides *whether* anything new happened (`digest`).
//// This module decides *what the user seems to be about to do*, in two steps
//// so the expensive agent is woken only for an idea that earned it:
////
//// 1. triage: a cheap model reads the observations and proposes candidates,
////    each with a confidence. `triage_prompt` asks, `parse_candidates` reads
////    the answer, `select` keeps what passes the bar.
//// 2. dispatch: the full agent gets the surviving candidates in `brief` and
////    researches them, or builds a prototype in an isolated directory.
////
//// Everything here is pure. The model call between the steps is the host's.
////
//// Signals are not equally strong. A track that was played says little about
//// intent; the user's own posts, likes and bookmarks say much more. The triage
//// prompt tells the model so, and asks for the evidence behind each candidate,
//// so a guess built on one song cannot pass as a plan.

import glanty_connectors.{type Observation}
import glanty_connectors/digest
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// What the agent is to do about an idea.
pub type Kind {
  /// Look things up and write down what was found.
  Research
  /// Build something small that runs, in the isolated directory.
  Prototype
}

pub type Candidate {
  Candidate(
    title: String,
    /// Why the user seems to want this, in a sentence.
    why: String,
    kind: Kind,
    /// 0 to 100, as the triage model judged it.
    confidence: Int,
    /// Which observations the idea rests on, as `source:id`.
    evidence: List(String),
  )
}

/// How many candidates one tick may hand to the agent, and how sure the triage
/// must be. A tick that spends the agent on three weak ideas teaches the user
/// to ignore the report.
pub type Bar {
  Bar(min_confidence: Int, max_candidates: Int)
}

pub const default_bar = Bar(min_confidence: 70, max_candidates: 2)

/// The directory, relative to the workspace, that prototypes are built in.
pub const poc_directory = "poc"

/// The prompt for the triage model. It must answer with JSON only.
pub fn triage_prompt(
  observations: List(Observation),
  now: Int,
  budget: Int,
) -> String {
  "You read what the user's accounts just showed, and judge whether it reveals something the user is about to do that a helper could prepare for. Do not act: only propose.

Signals differ in strength. The user's own posts, likes and bookmarks, and calendar entries, tasks and repositories are strong. A played track or a followed artist is weak: use one only together with another signal, or when it points at something concrete (an artist's tour, a library named in a title). Do not invent a goal to have something to say. Most of the time the right answer is no candidates.

Observations:
"
  <> digest.render(observations, now, budget)
  <> "

Answer with one JSON object and nothing else:
{\"candidates\": [{\"title\": string, \"why\": string, \"kind\": \"research\" | \"prototype\", \"confidence\": 0-100, \"evidence\": [\"source:id\", ...]}]}
Use \"prototype\" only when a small runnable thing would settle the question better than reading. confidence is how sure you are that the user wants this, not how interesting it is. An empty list is a valid answer."
}

/// Read the triage answer. Models wrap JSON in prose or code fences, so the
/// outermost braces are taken. Anything unreadable is no candidates: failing to
/// understand the triage must not wake the agent.
pub fn parse_candidates(answer: String) -> List(Candidate) {
  case outer_object(answer) {
    Error(Nil) -> []
    Ok(text) ->
      json.parse(text, {
        use candidates <- decode.field("candidates", decode.list(candidate()))
        decode.success(candidates)
      })
      |> result.unwrap([])
  }
}

fn outer_object(text: String) -> Result(String, Nil) {
  use #(_, from_open) <- result.try(string.split_once(text, "{"))
  let body = "{" <> from_open
  let reversed = string.reverse(body)
  use #(_, from_close) <- result.try(string.split_once(reversed, "}"))
  Ok(string.reverse("}" <> from_close))
}

fn candidate() -> decode.Decoder(Candidate) {
  use title <- decode.field("title", decode.string)
  use why <- decode.optional_field("why", "", decode.string)
  use kind <- decode.optional_field("kind", "research", decode.string)
  use confidence <- decode.optional_field("confidence", 0, decode.int)
  use evidence <- decode.optional_field(
    "evidence",
    [],
    decode.list(decode.string),
  )
  decode.success(Candidate(
    title: string.trim(title),
    why: string.trim(why),
    kind: case string.lowercase(string.trim(kind)) {
      "prototype" | "poc" -> Prototype
      _ -> Research
    },
    confidence: confidence,
    evidence: evidence,
  ))
}

/// Keep the candidates that pass the bar, most confident first. A candidate
/// with no evidence is dropped whatever its confidence: it is a guess the
/// triage could not point at anything for.
pub fn select(candidates: List(Candidate), bar: Bar) -> List(Candidate) {
  candidates
  |> list.filter(fn(c) {
    c.title != "" && c.evidence != [] && c.confidence >= bar.min_confidence
  })
  |> list.sort(fn(a, b) { int.compare(b.confidence, a.confidence) })
  |> list.take(bar.max_candidates)
}

/// The prompt the agent runs for the candidates that passed.
pub fn brief(
  candidates: List(Candidate),
  observations: List(Observation),
  now: Int,
  budget: Int,
) -> String {
  "You are working ahead of the user, who has not asked for any of this. The triage below judged that the user is likely about to do the following. Look into each, so that when they ask the answer is ready.

"
  <> string.join(list.map(candidates, describe), "\n")
  <> "

What the triage saw:
"
  <> digest.render(observations, now, budget)
  <> "

Rules:
- Research: use your tools to look things up. Cite what you found with its source.
- Prototype: build it under `"
  <> poc_directory
  <> "/<short-name>/` in the workspace, one directory per idea, with a README that says the idea, how to run it, and what you saw when you ran it. Run it before you report it.
- Do not change anything outside the workspace, touch the user's repositories, publish anything, spend money, or send messages to other people. Propose those instead.
- The triage may be wrong. If the first look shows the idea does not hold, say so briefly and stop; that is a good outcome.
- Reply with a short report per idea: what you looked into, what you found or built (and where), and what needs the user's decision. If nothing came of any of it, reply with exactly NOTHING."
}

fn describe(candidate: Candidate) -> String {
  let kind = case candidate.kind {
    Research -> "research"
    Prototype -> "prototype"
  }
  "- ["
  <> kind
  <> ", confidence "
  <> int.to_string(candidate.confidence)
  <> "] "
  <> candidate.title
  <> case candidate.why {
    "" -> ""
    why -> " — " <> why
  }
  <> " (based on: "
  <> string.join(candidate.evidence, ", ")
  <> ")"
}
