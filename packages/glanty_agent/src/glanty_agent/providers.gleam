//// The model providers an agent may use, in the order it tries them.
////
//// `GLANTY_PROVIDERS_CONFIG` names a JSON file listing them:
////
////     {
////       "providers": [
////         {
////           "name": "opencode-go",
////           "base_url": "https://opencode.ai/zen/go/v1",
////           "model": "deepseek-v4.1-flash",
////           "api_key_env": "OPENAI_API_KEY"
////         },
////         {
////           "name": "ollama-cloud",
////           "base_url": "http://127.0.0.1:11434/v1",
////           "model": "deepseek-v4.1-flash:cloud"
////         }
////       ]
////     }
////
//// The first provider answers every call. Each one after it is a backup, tried
//// only when the one before it is unavailable (see `glanty_llm.falls_back`).
////
//// The file holds no secrets, so it can live in a Nix store. The key comes from
//// elsewhere: `api_key_env` names an environment variable that holds it, or
//// `api_key_file` a file that does (such as a sops-nix secret under
//// /run/secrets). A provider with neither is sent the placeholder key `none`,
//// which local servers such as Ollama accept.
//// `headers` is an optional object of extra headers.
////
//// Parsing is pure and separate from reading the file and the environment, so
//// it is tested without either.

import glanty_value
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// One provider as the file describes it, before any key is looked up.
pub type Provider {
  Provider(
    name: String,
    base_url: String,
    model: String,
    api_key_env: Option(String),
    api_key_file: Option(String),
    headers: List(#(String, String)),
  )
}

/// Read the provider list from the text of a configuration file.
///
/// An empty list is an error: a configuration file that names no provider is
/// a mistake, not a request to fall back to the environment.
pub fn parse(text: String) -> Result(List(Provider), String) {
  use providers <- result.try(
    json.parse(text, decode.at(["providers"], decode.list(provider_decoder())))
    |> result.map_error(fn(error) {
      "invalid providers configuration: " <> glanty_value.describe(error)
    }),
  )
  case providers {
    [] -> Error("the providers configuration lists no provider")
    _ -> Ok(providers)
  }
}

fn provider_decoder() -> decode.Decoder(Provider) {
  use base_url <- decode.field("base_url", decode.string)
  use model <- decode.field("model", decode.string)
  use name <- decode.optional_field("name", base_url, decode.string)
  use api_key_env <- decode.optional_field(
    "api_key_env",
    None,
    decode.map(decode.string, Some),
  )
  use api_key_file <- decode.optional_field(
    "api_key_file",
    None,
    decode.map(decode.string, Some),
  )
  use headers <- decode.optional_field(
    "headers",
    [],
    decode.map(decode.dict(decode.string, decode.string), dict.to_list),
  )
  decode.success(Provider(
    name: name,
    base_url: string.trim(base_url),
    model: string.trim(model),
    api_key_env: api_key_env,
    api_key_file: api_key_file,
    headers: headers,
  ))
}

/// The key a provider is sent, looked up with `getenv` or read with
/// `read_file`.
///
/// A provider that names a variable which is unset, or a file which cannot be
/// read or is empty, is an error rather than a silent `none`: sending no key to
/// a provider that wants one fails every call with a 401 that says nothing
/// about where the key should have come from.
pub fn api_key(
  provider: Provider,
  getenv: fn(String) -> String,
  read_file: fn(String) -> Result(String, String),
) -> Result(String, String) {
  let missing = fn(what) { Error("provider " <> provider.name <> ": " <> what) }
  case provider.api_key_env, provider.api_key_file {
    None, None -> Ok("none")
    Some(_), Some(_) -> missing("give api_key_env or api_key_file, not both")
    Some(variable), None ->
      case string.trim(getenv(variable)) {
        "" -> missing("set " <> variable <> " to its key")
        key -> Ok(key)
      }
    None, Some(path) ->
      case read_file(path) {
        Error(reason) -> missing("could not read " <> path <> ": " <> reason)
        Ok(text) ->
          case string.trim(text) {
            "" -> missing(path <> " is empty")
            key -> Ok(key)
          }
      }
  }
}

/// Every provider with its key, in order, or the first one whose key is
/// missing.
pub fn with_keys(
  providers: List(Provider),
  getenv: fn(String) -> String,
  read_file: fn(String) -> Result(String, String),
) -> Result(List(#(Provider, String)), String) {
  list.try_map(providers, fn(provider) {
    api_key(provider, getenv, read_file)
    |> result.map(fn(key) { #(provider, key) })
  })
}
