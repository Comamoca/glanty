import glanty/core
import glanty_agent/character_card
import glanty_agent/system_prompt
import glanty_llm
import gleam/dict
import gleam/list
import gleam/result
import gleam/string

const v2 =
  "{
  \"spec\": \"chara_card_v2\",
  \"spec_version\": \"2.0\",
  \"data\": {
    \"name\": \"Alice\",
    \"description\": \"{{char}} calls {{user}} friend.\",
    \"personality\": \"calm\",
    \"system_prompt\": \"{{original}} Stay in character.\",
    \"post_history_instructions\": \"Never break tone.\",
    \"first_mes\": \"ignored\",
    \"tags\": [\"a\"]
  }
}"

pub fn a_v2_card_renders_every_section_in_order_test() {
  let assert Ok(card) = character_card.parse(v2)
  assert character_card.to_prompt(card, original: "BASE")
    == "BASE Stay in character.\n\n# Alice\n\n## Description\nAlice calls user friend.\n\n## Personality\ncalm\n\n## Instructions\nNever break tone."
}

pub fn a_v1_card_has_its_fields_at_the_top_level_test() {
  let assert Ok(card) =
    character_card.parse("{\"name\": \"Old\", \"description\": \"d\"}")
  assert character_card.to_prompt(card, original: "")
    == "# Old\n\n## Description\nd"
}

pub fn a_card_without_a_name_is_refused_test() {
  let assert Error(reason) = character_card.parse("{\"name\": \" \"}")
  assert string.contains(reason, "name is empty")
}

pub fn another_spec_is_refused_test() {
  let assert Error(_) =
    character_card.parse("{\"spec\": \"chara_card_v9\", \"data\": {}}")
}

pub fn text_that_is_not_json_is_refused_test() {
  let assert Error(reason) = character_card.parse("You are a helpful bot.")
  assert string.contains(reason, "not a character card")
}

pub fn a_json_prompt_file_is_rendered_as_a_card_test() {
  let files = dict.from_list([#("alice.json", v2)])
  let assert Ok(resolution) =
    system_prompt.resolve(
      fn(name) {
        case name {
          "GLANTY_SYSTEM_PROMPT_FILE" -> "alice.json"
          _ -> ""
        }
      },
      fn(path) { dict.get(files, path) |> result_error },
      fn() { Ok("BASE") },
    )
  assert string.starts_with(resolution.prompt.text, "BASE Stay in character.")
  assert resolution.prompt.origin == system_prompt.File("alice.json")
}

fn result_error(result: Result(String, Nil)) -> Result(String, String) {
  case result {
    Ok(text) -> Ok(text)
    Error(_) -> Error("enoent")
  }
}

const with_examples =
  "{
  \"name\": \"Alice\",
  \"mes_example\": \"<START>\\n{{user}}: hello\\n{{char}}: hi, {{user}}\\nsecond line\\n<START>\\n{{char}}: bye\",
  \"post_history_instructions\": \"Keep the tone.\"
}"

pub fn mes_example_becomes_turns_test() {
  let assert Ok(card) = character_card.parse(with_examples)
  assert character_card.example_turns(card)
    == [
      core.UserMessage("hello"),
      core.AssistantMessage("hi, user\nsecond line", []),
      core.AssistantMessage("bye", []),
    ]
}

fn steering_with(
  variables: List(#(String, String)),
  contents: List(#(String, String)),
) -> glanty_llm.Steering {
  let table = dict.from_list(variables)
  let files = dict.from_list(contents)
  system_prompt.steering(
    fn(name) { result.unwrap(dict.get(table, name), "") },
    fn(path) { dict.get(files, path) |> result.replace_error("enoent") },
  )
}

pub fn a_json_prompt_file_steers_the_cli_test() {
  let steering =
    steering_with([#("GLANTY_SYSTEM_PROMPT_FILE", "alice.json")], [
      #("alice.json", with_examples),
    ])
  assert steering.reminder == "Keep the tone."
  assert list.length(steering.examples) == 3
}

pub fn a_named_agent_is_not_steered_by_the_shared_file_test() {
  let steering =
    steering_with(
      [
        #("GLANTY_SYSTEM_PROMPT_FILE", "alice.json"),
        #("GLANTY_AGENT_NAME", "bot"),
      ],
      [#("alice.json", with_examples)],
    )
  assert steering == glanty_llm.no_steering
}

pub fn text_in_the_variable_wins_over_the_file_test() {
  let steering =
    steering_with(
      [
        #("GLANTY_SYSTEM_PROMPT_FILE", "alice.json"),
        #("GLANTY_SYSTEM_PROMPT", "plain"),
      ],
      [#("alice.json", with_examples)],
    )
  assert steering == glanty_llm.no_steering
}

pub fn a_plain_text_file_or_a_broken_card_does_not_steer_test() {
  assert steering_with([#("GLANTY_SYSTEM_PROMPT_FILE", "p.txt")], [
      #("p.txt", "You are a bot."),
    ])
    == glanty_llm.no_steering
  assert steering_with([#("GLANTY_SYSTEM_PROMPT_FILE", "b.json")], [
      #("b.json", "{"),
    ])
    == glanty_llm.no_steering
}
