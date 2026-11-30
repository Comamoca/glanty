//// Character Card V2 (`chara_card_v2`) as a source of system prompts.
////
//// A card is a JSON file that describes a roleplay character. This module
//// reads one and renders it into the text of a system prompt, following the
//// field semantics of the spec
//// (https://github.com/malfoyslastname/character-card-spec-v2):
////
//// - `system_prompt` replaces the default prompt, and `{{original}}` inside it
////   stands for the default prompt.
//// - `description`, `personality`, `scenario` and `mes_example` describe the
////   character.
//// - `post_history_instructions` closes the prompt, where the spec wants the
////   instructions with the most weight.
////
//// V1 cards (the same fields at the top level, with no `spec`) are accepted
//// too. `first_mes`, `alternate_greetings`, `character_book`, `tags` and the
//// other fields that have no meaning in a system prompt are ignored.
////
//// `{{char}}` becomes the card's name and `{{user}}` becomes `user`.

import glanty/core
import glanty_llm
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/string

pub type Card {
  Card(
    name: String,
    description: String,
    personality: String,
    scenario: String,
    mes_example: String,
    system_prompt: String,
    post_history_instructions: String,
  )
}

/// Read a card from JSON text. A V2 card has its fields under `data`; a V1 card
/// has them at the top level. A card needs a non-empty `name`.
pub fn parse(text: String) -> Result(Card, String) {
  let flat = {
    use name <- decode.field("name", decode.string)
    use description <- decode.optional_field("description", "", decode.string)
    use personality <- decode.optional_field("personality", "", decode.string)
    use scenario <- decode.optional_field("scenario", "", decode.string)
    use mes_example <- decode.optional_field("mes_example", "", decode.string)
    use system_prompt <- decode.optional_field(
      "system_prompt",
      "",
      decode.string,
    )
    use post_history <- decode.optional_field(
      "post_history_instructions",
      "",
      decode.string,
    )
    decode.success(Card(
      name:,
      description:,
      personality:,
      scenario:,
      mes_example:,
      system_prompt:,
      post_history_instructions: post_history,
    ))
  }
  let decoder = {
    use spec <- decode.optional_field("spec", "", decode.string)
    case spec {
      "" -> flat
      "chara_card_v2" -> decode.field("data", flat, decode.success)
      other -> decode.failure(empty(), "chara_card_v2, not " <> other)
    }
  }
  case json.parse(text, decoder) {
    Error(error) -> Error("not a character card: " <> describe(error))
    Ok(card) ->
      case string.trim(card.name) {
        "" -> Error("not a character card: name is empty")
        _ -> Ok(card)
      }
  }
}

fn empty() -> Card {
  Card("", "", "", "", "", "", "")
}

fn describe(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "unexpected end of input"
    json.UnexpectedByte(byte) -> "unexpected byte " <> byte
    json.UnexpectedSequence(sequence) -> "unexpected sequence " <> sequence
    json.UnableToDecode(errors) ->
      errors
      |> list.map(fn(error) {
        "expected "
        <> error.expected
        <> " but found "
        <> error.found
        <> " at "
        <> string.join(error.path, ".")
      })
      |> string.join("; ")
  }
}

/// Render a card as the text of a system prompt. `original` is the prompt the
/// card's `{{original}}` stands for.
pub fn to_prompt(card: Card, original original: String) -> String {
  let substitute = fn(text) {
    text
    |> string.replace("{{original}}", original)
    |> string.replace("{{char}}", card.name)
    |> string.replace("{{user}}", "user")
    |> string.trim
  }
  let section = fn(title, body) {
    case substitute(body) {
      "" -> []
      text -> [title <> "\n" <> text]
    }
  }
  list.flatten([
    case substitute(card.system_prompt) {
      "" -> []
      text -> [text]
    },
    ["# " <> card.name],
    section("## Description", card.description),
    section("## Personality", card.personality),
    section("## Scenario", card.scenario),
    section("## Example dialogue", card.mes_example),
    section("## Instructions", card.post_history_instructions),
  ])
  |> string.join("\n\n")
}

/// What the card asks a request to carry beyond the system prompt: the
/// `mes_example` dialogue as real turns, and `post_history_instructions` as a
/// reminder after the newest turn (see `glanty_llm.Steering` for why).
pub fn steering(card: Card) -> glanty_llm.Steering {
  glanty_llm.Steering(
    examples: example_turns(card),
    reminder: substitute(card, card.post_history_instructions),
  )
}

/// Turns out of `mes_example`. The text is split into dialogues at `<START>`
/// and each line opening with `{{char}}:` or `{{user}}:` begins a turn; a line
/// with no speaker continues the turn before it. Text before the first speaker
/// belongs to no turn and is dropped. An empty `mes_example` gives no turns.
pub fn example_turns(card: Card) -> List(core.Message) {
  card.mes_example
  |> string.replace("\r\n", "\n")
  |> string.split("\n")
  |> list.fold(#([], False), fn(state, line) {
    let #(turns, started) = state
    let line = string.trim(line)
    case line {
      "<START>" -> #(turns, started)
      "{{char}}:" <> text -> #([#(Char, text), ..turns], True)
      "{{user}}:" <> text -> #([#(User, text), ..turns], True)
      _ ->
        case turns, started, line {
          _, _, "" -> state
          [#(speaker, text), ..rest], True, _ -> #(
            [#(speaker, text <> "\n" <> line), ..rest],
            True,
          )
          _, _, _ -> state
        }
    }
  })
  |> fn(state) { list.reverse(state.0) }
  |> list.filter_map(fn(turn) {
    let text = string.trim(substitute(card, turn.1))
    case turn.0, text {
      _, "" -> Error(Nil)
      Char, text -> Ok(core.AssistantMessage(text, []))
      User, text -> Ok(core.UserMessage(text))
    }
  })
}

type Speaker {
  Char
  User
}

fn substitute(card: Card, text: String) -> String {
  text
  |> string.replace("{{char}}", card.name)
  |> string.replace("{{user}}", "user")
  |> string.trim
}
