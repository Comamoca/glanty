//// Turning a refresh token into an access token.
////
//// Google and Spotify access tokens last about an hour, and an agent that
//// wakes every few minutes cannot ask a person to sign in again. The one-off
//// consent happens outside (the user obtains a refresh token once); this is
//// the part that runs unattended. It builds the request and reads the answer;
//// keeping the access token for its lifetime is the host's business.

import glanty_connectors/web
import glanty_llm.{type HttpRequest, type HttpResponse, HttpRequest}
import gleam/bit_array
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/uri

pub type Provider {
  Google
  Spotify
}

pub type Credentials {
  Credentials(client_id: String, client_secret: String, refresh_token: String)
}

pub type Token {
  Token(access_token: String, expires_in: Int, rotated_refresh: Option(String))
}

pub fn refresh_request(
  provider: Provider,
  credentials: Credentials,
) -> HttpRequest {
  let form = fn(extra: List(#(String, String))) {
    uri.query_to_string([
      #("grant_type", "refresh_token"),
      #("refresh_token", credentials.refresh_token),
      ..extra
    ])
  }
  let content = #("content-type", "application/x-www-form-urlencoded")
  case provider {
    // Google takes the client in the body.
    Google ->
      HttpRequest(
        method: "POST",
        url: "https://oauth2.googleapis.com/token",
        headers: [content],
        body: form([
          #("client_id", credentials.client_id),
          #("client_secret", credentials.client_secret),
        ]),
      )
    // Spotify takes it as HTTP Basic.
    Spotify ->
      HttpRequest(
        method: "POST",
        url: "https://accounts.spotify.com/api/token",
        headers: [
          content,
          #(
            "authorization",
            "Basic "
              <> bit_array.base64_encode(
              bit_array.from_string(
                credentials.client_id <> ":" <> credentials.client_secret,
              ),
              True,
            ),
          ),
        ],
        body: form([]),
      )
  }
}

/// Read the token endpoint's answer. Spotify sometimes rotates the refresh
/// token; when it does the caller must store the new one.
pub fn read_token(response: HttpResponse) -> Result(Token, String) {
  web.read(response, {
    use access <- decode.field("access_token", decode.string)
    use expires <- decode.optional_field("expires_in", 3600, decode.int)
    use rotated <- decode.optional_field(
      "refresh_token",
      None,
      decode.optional(decode.string),
    )
    decode.success(Token(access, expires, rotated))
  })
}

/// Whether a stored token is still good, leaving a minute of slack.
pub fn is_fresh(obtained_at: Int, expires_in: Int, now: Int) -> Bool {
  now < obtained_at + expires_in - 60
}

pub fn rotated_or(token: Token, current: String) -> String {
  case token.rotated_refresh {
    Some(new) -> new
    None -> current
  }
}
