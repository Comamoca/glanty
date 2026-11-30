import glanty_agent/providers
import glanty_agent/settings
import gleam/option.{None, Some}
import gleam/string

const two =
  "{\"providers\": [
  {\"name\": \"opencode-go\", \"base_url\": \"https://opencode.ai/zen/go/v1\",
   \"model\": \"opencode-go/deepseek-v4.1-flash\", \"api_key_env\": \"OPENCODE_KEY\"},
  {\"base_url\": \"http://127.0.0.1:11434/v1\", \"model\": \"deepseek-v4.1-flash:cloud\",
   \"headers\": {\"x-extra\": \"1\"}}
]}"

pub fn parse_keeps_the_order_and_the_optional_fields_test() {
  let assert Ok([first, second]) = providers.parse(two)
  assert first.name == "opencode-go"
  assert first.api_key_env == Some("OPENCODE_KEY")
  // An unnamed provider is called by its url in messages.
  assert second.name == "http://127.0.0.1:11434/v1"
  assert second.api_key_env == None
  assert second.headers == [#("x-extra", "1")]
}

pub fn parse_rejects_an_empty_list_test() {
  let assert Error(_) = providers.parse("{\"providers\": []}")
}

pub fn parse_rejects_a_provider_without_a_model_test() {
  let assert Error(reason) =
    providers.parse("{\"providers\": [{\"base_url\": \"http://x/v1\"}]}")
  assert string.starts_with(reason, "invalid providers configuration")
}

pub fn a_named_key_variable_must_be_set_test() {
  let assert Ok(listed) = providers.parse(two)
  let assert Error(reason) = providers.with_keys(listed, fn(_) { "" }, no_files)
  assert string.contains(reason, "OPENCODE_KEY")
}

pub fn a_provider_without_a_key_variable_gets_a_placeholder_test() {
  let assert Ok(listed) = providers.parse(two)
  let assert Ok([#(_, "secret"), #(_, "none")]) =
    providers.with_keys(
      listed,
      fn(name) {
        case name {
          "OPENCODE_KEY" -> "secret"
          _ -> ""
        }
      },
      no_files,
    )
}

pub fn only_opencode_gets_the_session_header_test() {
  let assert Ok(listed) = providers.parse(two)
  let assert Ok([first, second]) =
    providers.with_keys(listed, fn(_) { "k" }, no_files)
  let opencode = settings.endpoint_of(first, 100)
  let ollama = settings.endpoint_of(second, 100)
  assert opencode.model == "deepseek-v4.1-flash"
  assert opencode.headers == [#("x-opencode-session", "glanty-agent-main")]
  assert ollama.headers == [#("x-extra", "1")]
  assert ollama.api_key == "none"
}

fn no_files(path: String) -> Result(String, String) {
  Error("no file " <> path)
}

const from_file =
  "{\"providers\": [
  {\"name\": \"ollama-cloud\", \"base_url\": \"https://ollama.com/v1\",
   \"model\": \"deepseek-v4.1-flash\", \"api_key_file\": \"/run/secrets/OLLAMA\"}
]}"

pub fn a_key_file_is_read_and_trimmed_test() {
  let assert Ok(listed) = providers.parse(from_file)
  let assert Ok([#(_, "abc")]) =
    providers.with_keys(listed, fn(_) { "" }, fn(path) {
      case path {
        "/run/secrets/OLLAMA" -> Ok("abc\n")
        _ -> Error("unexpected")
      }
    })
}

pub fn an_unreadable_or_empty_key_file_is_an_error_test() {
  let assert Ok(listed) = providers.parse(from_file)
  let assert Error(reason) = providers.with_keys(listed, fn(_) { "" }, no_files)
  assert string.contains(reason, "/run/secrets/OLLAMA")
  let assert Error(reason) =
    providers.with_keys(listed, fn(_) { "" }, fn(_) { Ok("  \n") })
  assert string.contains(reason, "is empty")
}

pub fn a_key_from_both_places_is_rejected_test() {
  let assert Ok([provider]) = providers.parse(from_file)
  let both = providers.Provider(..provider, api_key_env: Some("X"))
  let assert Error(reason) =
    providers.with_keys([both], fn(_) { "k" }, fn(_) { Ok("k") })
  assert string.contains(reason, "not both")
}

pub fn the_model_variable_replaces_only_the_first_providers_model_test() {
  let assert Ok(listed) = providers.parse(two)
  let assert Ok([first, _]) =
    providers.with_keys(listed, fn(_) { "k" }, no_files)
  let endpoint = settings.endpoint_of(first, 100)
  assert settings.override_model(endpoint, "").model == "deepseek-v4.1-flash"
  assert settings.override_model(endpoint, "opencode-go/kimi-k2.7-code").model
    == "kimi-k2.7-code"
}
