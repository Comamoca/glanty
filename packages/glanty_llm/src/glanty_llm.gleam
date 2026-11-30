//// A sans-IO client for OpenAI compatible Chat Completions.
////
//// This package performs no IO at all. `request` builds the HTTP request that
//// ought to be sent, some transport of the caller's choosing sends it, and
//// `response` turns what came back into a `glanty/core.ModelOutput`. Both
//// functions are pure, so the entire protocol layer — encoding, decoding,
//// stop reason mapping, truncation detection — is testable on both targets
//// without a network.
////
//// The transport seam is deliberately dumb: two records, `HttpRequest` and
//// `HttpResponse`. Anything that can move bytes can implement it, which is what
//// lets the same client run under Erlang's httpc and under Node.

import glanty/core
import glanty_value
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/string

/// Where to send the request, as which model.
///
/// `base_url` is the API root, such as `https://api.openai.com/v1`; a trailing
/// slash is fine. `max_tokens` is only sent when it is above zero.
pub type Endpoint {
  Endpoint(
    base_url: String,
    api_key: String,
    model: String,
    max_tokens: Int,
    /// Headers to add beyond content-type and authorization. Gateways differ:
    /// some want a session or a project id, and the client should not have to
    /// know about each of them.
    headers: List(#(String, String)),
    /// What to add to the history on every request. See `Steering`.
    steering: Steering,
  )
}

/// What a request carries beyond the stored history.
///
/// Both parts exist only on the wire. The history is never changed, so nothing
/// here is saved, compacted or replayed.
///
/// - `examples` are example turns placed right after the leading system
///   message. Roleplay work found example dialogue works better as real turns
///   than as text inside the system prompt (RoleLLM, arXiv 2310.00746).
/// - `reminder` is sent as a system message at the very end, after the newest
///   turn. A long conversation drifts away from its system prompt within about
///   eight rounds (arXiv 2402.10962), and a reminder placed late brings it back
///   (arXiv 2510.07777). Empty means none.
pub type Steering {
  Steering(examples: List(core.Message), reminder: String)
}

/// No examples and no reminder: the history goes out as it is.
pub const no_steering = Steering(examples: [], reminder: "")

/// The messages that go on the wire for a stored history.
///
/// A history with no messages stays empty, so there is nothing to steer.
pub fn steer(
  history: List(core.Message),
  steering: Steering,
) -> List(core.Message) {
  case history {
    [] -> []
    [core.SystemMessage(_) as system, ..rest] ->
      list.flatten([[system], steering.examples, rest, reminder(steering)])
    _ -> list.flatten([steering.examples, history, reminder(steering)])
  }
}

fn reminder(steering: Steering) -> List(core.Message) {
  case string.trim(steering.reminder) {
    "" -> []
    text -> [core.SystemMessage(text)]
  }
}

/// A request that has not been sent. Building one performs no IO.
pub type HttpRequest {
  HttpRequest(
    method: String,
    url: String,
    headers: List(#(String, String)),
    body: String,
  )
}

/// What a transport got back.
pub type HttpResponse {
  HttpResponse(status: Int, body: String)
}

pub type Error {
  /// A tool's `parameters` is not valid JSON, so no request was built.
  InvalidToolSchema(tool: String, reason: String)
  /// The provider answered with an `error` object.
  ProviderError(message: String)
  /// The provider answered with a status outside 2xx and no `error` object.
  HttpStatus(status: Int, body: String)
  /// The body was not shaped the way this client expects.
  MalformedResponse(reason: String)
}

/// Build the request for one model invocation.
///
/// Fails only when a tool schema is not valid JSON, which is worth catching
/// before spending a round trip.
pub fn request(
  endpoint: Endpoint,
  history: List(core.Message),
  tools: List(core.ToolDefinition),
) -> Result(HttpRequest, Error) {
  build_request(endpoint, history, tools, False)
}

/// Build a Chat Completions request that asks for an SSE response.
pub fn stream_request(
  endpoint: Endpoint,
  history: List(core.Message),
  tools: List(core.ToolDefinition),
) -> Result(HttpRequest, Error) {
  build_request(endpoint, history, tools, True)
}

fn build_request(
  endpoint: Endpoint,
  history: List(core.Message),
  tools: List(core.ToolDefinition),
  streaming: Bool,
) -> Result(HttpRequest, Error) {
  use declared <- result.try(encode_tools(tools))

  let fields = [
    #("model", json.string(endpoint.model)),
    #(
      "messages",
      json.preprocessed_array(list.map(
        steer(history, endpoint.steering),
        encode_message,
      )),
    ),
  ]
  let fields = case endpoint.max_tokens > 0 {
    True -> [#("max_tokens", json.int(endpoint.max_tokens)), ..fields]
    False -> fields
  }
  let fields = case streaming {
    True -> [#("stream", json.bool(True)), ..fields]
    False -> fields
  }
  let fields = case declared {
    [] -> fields
    _ -> [#("tools", json.preprocessed_array(declared)), ..fields]
  }

  Ok(HttpRequest(
    method: "POST",
    url: chat_url(endpoint.base_url),
    headers: [
      #("content-type", "application/json"),
      #("authorization", "Bearer " <> endpoint.api_key),
      ..endpoint.headers
    ],
    body: json.to_string(json.object(fields)),
  ))
}

/// Turn a transport's response into one model output.
pub fn response(http: HttpResponse) -> Result(core.ModelOutput, Error) {
  case http.status >= 200 && http.status < 300 {
    // Some gateways answer 200 with an error object, so the happy path is tried
    // first and the error shape second.
    True ->
      case json.parse(http.body, output_decoder()) {
        Ok(output) -> Ok(output)
        Error(reason) ->
          case json.parse(http.body, error_decoder()) {
            Ok(message) -> Error(ProviderError(message))
            Error(_) -> Error(MalformedResponse(glanty_value.describe(reason)))
          }
      }
    False ->
      case json.parse(http.body, error_decoder()) {
        Ok(message) -> Error(ProviderError(message))
        Error(_) -> Error(HttpStatus(http.status, http.body))
      }
  }
}

/// Whether a primary endpoint's answer should be retried on a backup one.
///
/// `status` is the HTTP status, with 0 meaning no HTTP response happened at all
/// (DNS, TLS, timeout). Those, rate and usage limits (429) and server errors
/// (5xx) are the provider being unavailable, which another provider can cover.
/// Any other status is about the request itself, and a backup would refuse it
/// for the same reason.
pub fn falls_back(status: Int) -> Bool {
  status == 0 || status == 429 || status >= 500
}

/// The headers as one `name: value` per line.
///
/// Pure rendering, and the shape both bundled transports hand to their FFI: it
/// keeps a Gleam list from having to cross the boundary.
pub fn header_lines(request: HttpRequest) -> String {
  request.headers
  |> list.map(fn(header) { header.0 <> ": " <> header.1 })
  |> string.join("\n")
}

/// Render an error as one line, for `glanty/runtime.Model`, which reports a
/// model failure as a string.
pub fn error_to_string(error: Error) -> String {
  case error {
    InvalidToolSchema(tool:, reason:) ->
      "invalid schema for tool " <> tool <> ": " <> reason
    ProviderError(message:) -> "provider error: " <> message
    HttpStatus(status:, body:) ->
      "http " <> int.to_string(status) <> ": " <> clip(body)
    MalformedResponse(reason:) -> "malformed response: " <> reason
  }
}

fn chat_url(base_url: String) -> String {
  let base = case string.ends_with(base_url, "/") {
    True -> string.drop_end(base_url, 1)
    False -> base_url
  }
  base <> "/chat/completions"
}

fn clip(text: String) -> String {
  use <- bool.guard(when: string.length(text) <= 300, return: text)
  string.slice(text, 0, 300) <> "..."
}

// --- Encoding ---------------------------------------------------------------

fn encode_message(message: core.Message) -> json.Json {
  case message {
    core.SystemMessage(content) -> said("system", content)
    core.UserMessage(content) -> said("user", content)
    core.AssistantMessage(content, []) -> said("assistant", content)
    core.AssistantMessage(content, calls) ->
      json.object([
        #("role", json.string("assistant")),
        #("content", json.string(content)),
        #(
          "tool_calls",
          json.preprocessed_array(list.map(calls, encode_tool_call)),
        ),
      ])
    // The wire format has no field for "this result is a failure": the text of
    // the result is what tells the model what went wrong.
    core.ToolResultMessage(tool_call_id:, content:, ..) ->
      json.object([
        #("role", json.string("tool")),
        #("tool_call_id", json.string(tool_call_id)),
        #("content", json.string(content)),
      ])
  }
}

fn said(role: String, content: String) -> json.Json {
  json.object([#("role", json.string(role)), #("content", json.string(content))])
}

fn encode_tool_call(call: core.ToolCall) -> json.Json {
  json.object([
    #("id", json.string(call.id)),
    #("type", json.string("function")),
    #(
      "function",
      json.object([
        #("name", json.string(call.name)),
        // `arguments` is a JSON document inside a string on the wire, which is
        // exactly how core carries it.
        #("arguments", json.string(call.arguments)),
      ]),
    ),
  ])
}

fn encode_tools(
  tools: List(core.ToolDefinition),
) -> Result(List(json.Json), Error) {
  list.try_map(tools, fn(tool) {
    case glanty_value.parse(tool.parameters) {
      Error(reason) -> Error(InvalidToolSchema(tool.name, reason))
      Ok(schema) ->
        Ok(
          json.object([
            #("type", json.string("function")),
            #(
              "function",
              json.object([
                #("name", json.string(tool.name)),
                #("description", json.string(tool.description)),
                #("parameters", glanty_value.to_json(schema)),
              ]),
            ),
          ]),
        )
    }
  })
}

// --- Decoding ---------------------------------------------------------------

fn output_decoder() -> decode.Decoder(core.ModelOutput) {
  use choices <- decode.field("choices", decode.list(choice_decoder()))
  case choices {
    [first, ..] -> decode.success(first)
    [] -> decode.failure(empty_output(), "at least one choice")
  }
}

fn choice_decoder() -> decode.Decoder(core.ModelOutput) {
  use finish <- decode.then(decode.optionally_at(
    ["finish_reason"],
    "",
    nullable_string(),
  ))
  use content <- decode.then(decode.optionally_at(
    ["message", "content"],
    "",
    nullable_string(),
  ))
  use calls <- decode.then(decode.optionally_at(
    ["message", "tool_calls"],
    [],
    nullable_list(call_decoder()),
  ))
  decode.success(core.ModelOutput(
    content: content,
    tool_calls: list.map(calls, to_tool_call),
    stop_reason: stop_reason(finish, calls),
  ))
}

fn call_decoder() -> decode.Decoder(#(String, String, String)) {
  use id <- decode.then(decode.optionally_at(["id"], "", decode.string))
  use name <- decode.then(decode.optionally_at(
    ["function", "name"],
    "",
    decode.string,
  ))
  use arguments <- decode.then(decode.optionally_at(
    ["function", "arguments"],
    "",
    decode.string,
  ))
  decode.success(#(id, name, arguments))
}

fn error_decoder() -> decode.Decoder(String) {
  decode.at(["error", "message"], decode.string)
}

fn to_tool_call(raw: #(String, String, String)) -> core.ToolCall {
  let #(id, name, arguments) = raw
  core.ToolCall(
    id: id,
    name: name,
    arguments: arguments,
    // Arguments that do not parse as JSON came in cut off. `complete: False`
    // is what stops the runtime from executing the call.
    complete: glanty_value.is_json(arguments),
  )
}

/// Maps the provider's `finish_reason` onto `core.StopReason`.
///
/// `stop` together with tool calls happens with more than one gateway, so the
/// presence of calls wins over the reported reason. Knowing that quirk is the
/// adapter's job, which is why core never sees it.
fn stop_reason(finish: String, calls: List(a)) -> core.StopReason {
  case finish, calls {
    "length", _ -> core.OutputTruncated
    "max_tokens", _ -> core.OutputTruncated
    _, [] -> core.EndTurn
    _, _ -> core.ToolUse
  }
}

fn nullable_string() -> decode.Decoder(String) {
  decode.map(decode.optional(decode.string), option.unwrap(_, ""))
}

fn nullable_list(inner: decode.Decoder(a)) -> decode.Decoder(List(a)) {
  decode.map(decode.optional(decode.list(inner)), option.unwrap(_, []))
}

fn empty_output() -> core.ModelOutput {
  core.ModelOutput(content: "", tool_calls: [], stop_reason: core.EndTurn)
}
