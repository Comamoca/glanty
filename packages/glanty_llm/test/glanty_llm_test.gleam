import glanty/core
import glanty_llm
import glanty_llm/host
import glanty_llm/stream
import glanty_value
import gleam/list
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn stream_request_enables_sse_test() {
  let assert Ok(request) = glanty_llm.stream_request(endpoint(), [], [])
  let body = body_of(request)
  assert field(body, "stream") == glanty_value.Boolean(True)
}

pub fn stream_reassembles_content_and_tool_calls_across_chunks_test() {
  let first =
    "data: {\"choices\":[{\"delta\":{\"content\":\"こん\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"weather\",\"arguments\":\"{\\\"city\\\":\\\"\"}}]},\"finish_reason\":null}]}\n\n"
  let second =
    "data: {\"choices\":[{\"delta\":{\"content\":\"にちは\",\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"東京\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n"
  let #(state, early) = stream.feed(stream.new(), string.slice(first, 0, 10))
  assert early == []
  let #(state, pieces) =
    stream.feed(state, string.drop_start(first, 10) <> second)
  assert pieces == ["こん", "にちは"]
  let #(state, _) = stream.feed(state, "data: [DONE]\n\n")
  let assert Ok(output) = stream.finish(state)
  assert output.content == "こんにちは"
  assert output.stop_reason == core.ToolUse
  assert output.tool_calls
    == [core.ToolCall("call_1", "weather", "{\"city\":\"東京\"}", True)]
}

pub fn stream_accepts_text_without_finish_reason_test() {
  let #(state, _) =
    stream.feed(
      stream.new(),
      "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n",
    )
  let assert Ok(output) = stream.finish(state)
  assert output.content == "partial"
  assert output.stop_reason == core.EndTurn
}

pub fn stream_rejects_empty_stream_test() {
  assert stream.finish(stream.new())
    == Error("stream ended before a complete model response")
}

pub fn stream_rejects_cut_off_tool_call_test() {
  let #(state, _) =
    stream.feed(
      stream.new(),
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"w\",\"arguments\":\"{\\\"ci\"}}]}}]}\n\n",
    )
  assert stream.finish(state)
    == Error("stream ended before a complete model response")
}

fn endpoint() -> glanty_llm.Endpoint {
  glanty_llm.Endpoint(
    base_url: "https://example.test/v1",
    api_key: "sk-test",
    model: "test-model",
    max_tokens: 256,
    headers: [],
    steering: glanty_llm.no_steering,
  )
}

fn weather_tool() -> core.ToolDefinition {
  core.ToolDefinition(
    name: "weather",
    description: "current weather",
    parameters: "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}",
  )
}

/// Looks a key up in a parsed JSON object. Objects come back as an unordered
/// list of pairs, so the tests never depend on key order.
fn field(document: glanty_value.Value, name: String) -> glanty_value.Value {
  case document {
    glanty_value.Object(entries) ->
      case list.key_find(entries, name) {
        Ok(found) -> found
        Error(Nil) -> glanty_value.Null
      }
    _ -> glanty_value.Null
  }
}

fn body_of(request: glanty_llm.HttpRequest) -> glanty_value.Value {
  let assert Ok(parsed) = glanty_value.parse(request.body)
  parsed
}

// --- Building a request (no IO) ----------------------------------------------

pub fn request_targets_the_chat_completions_endpoint_test() {
  let assert Ok(request) = glanty_llm.request(endpoint(), [], [])

  assert request.method == "POST"
  assert request.url == "https://example.test/v1/chat/completions"
  assert list.key_find(request.headers, "authorization") == Ok("Bearer sk-test")
  assert list.key_find(request.headers, "content-type")
    == Ok("application/json")
}

pub fn request_tolerates_a_trailing_slash_in_the_base_url_test() {
  let with_slash =
    glanty_llm.Endpoint(..endpoint(), base_url: "https://example.test/v1/")
  let assert Ok(request) = glanty_llm.request(with_slash, [], [])

  assert request.url == "https://example.test/v1/chat/completions"
}

pub fn request_encodes_the_history_test() {
  let history = [
    core.SystemMessage("be brief"),
    core.UserMessage("hi"),
    core.AssistantMessage("", [core.ToolCall("call_1", "weather", "{}", True)]),
    core.ToolResultMessage("call_1", "weather", "sunny", False),
  ]
  let assert Ok(request) = glanty_llm.request(endpoint(), history, [])
  let body = body_of(request)

  assert field(body, "model") == glanty_value.Text("test-model")
  assert field(body, "max_tokens") == glanty_value.Integer(256)

  let assert glanty_value.Array([system, user, assistant, tool]) =
    field(body, "messages")
  assert field(system, "role") == glanty_value.Text("system")
  assert field(user, "content") == glanty_value.Text("hi")
  assert field(assistant, "role") == glanty_value.Text("assistant")
  assert field(tool, "role") == glanty_value.Text("tool")
  assert field(tool, "tool_call_id") == glanty_value.Text("call_1")

  let assert glanty_value.Array([call]) = field(assistant, "tool_calls")
  assert field(call, "id") == glanty_value.Text("call_1")
  assert field(call, "type") == glanty_value.Text("function")
  assert field(field(call, "function"), "name") == glanty_value.Text("weather")
  // arguments stay a JSON document inside a string, as the wire format wants
  assert field(field(call, "function"), "arguments") == glanty_value.Text("{}")
}

pub fn request_embeds_the_tool_schema_as_json_test() {
  let assert Ok(request) = glanty_llm.request(endpoint(), [], [weather_tool()])
  let assert glanty_value.Array([tool]) = field(body_of(request), "tools")

  assert field(tool, "type") == glanty_value.Text("function")
  let function = field(tool, "function")
  assert field(function, "name") == glanty_value.Text("weather")
  // the schema is nested JSON, not a string holding JSON
  let assert glanty_value.Object(_) = field(function, "parameters")
  assert field(field(function, "parameters"), "type")
    == glanty_value.Text("object")
}

pub fn request_omits_absent_optional_fields_test() {
  let bare = glanty_llm.Endpoint(..endpoint(), max_tokens: 0)
  let assert Ok(request) = glanty_llm.request(bare, [], [])
  let body = body_of(request)

  assert field(body, "max_tokens") == glanty_value.Null
  assert field(body, "tools") == glanty_value.Null
}

pub fn request_rejects_an_invalid_tool_schema_test() {
  let broken = core.ToolDefinition("broken", "bad schema", "{not json")
  let result = glanty_llm.request(endpoint(), [], [broken])

  let assert Error(glanty_llm.InvalidToolSchema(tool:, reason: _)) = result
  assert tool == "broken"
}

// --- Reading a response (no IO) ----------------------------------------------

fn ok_body(body: String) -> glanty_llm.HttpResponse {
  glanty_llm.HttpResponse(200, body)
}

pub fn response_reads_tool_calls_with_their_ids_test() {
  let body =
    "{\"choices\":[{\"message\":{\"content\":null,\"tool_calls\":["
    <> "{\"id\":\"call_a\",\"type\":\"function\",\"function\":{\"name\":\"weather\",\"arguments\":\"{\\\"city\\\":\\\"tokyo\\\"}\"}},"
    <> "{\"id\":\"call_b\",\"type\":\"function\",\"function\":{\"name\":\"weather\",\"arguments\":\"{\\\"city\\\":\\\"osaka\\\"}\"}}"
    <> "]},\"finish_reason\":\"tool_calls\"}]}"

  assert glanty_llm.response(ok_body(body))
    == Ok(core.ModelOutput(
      "",
      [
        core.ToolCall("call_a", "weather", "{\"city\":\"tokyo\"}", True),
        core.ToolCall("call_b", "weather", "{\"city\":\"osaka\"}", True),
      ],
      core.ToolUse,
    ))
}

pub fn response_marks_cut_off_arguments_as_incomplete_test() {
  let body =
    "{\"choices\":[{\"message\":{\"content\":\"\",\"tool_calls\":["
    <> "{\"id\":\"call_a\",\"function\":{\"name\":\"weather\",\"arguments\":\"{\\\"city\\\":\"}}"
    <> "]},\"finish_reason\":\"length\"}]}"

  assert glanty_llm.response(ok_body(body))
    == Ok(core.ModelOutput(
      "",
      [core.ToolCall("call_a", "weather", "{\"city\":", False)],
      core.OutputTruncated,
    ))
}

pub fn response_survives_a_missing_finish_reason_test() {
  let body = "{\"choices\":[{\"message\":{\"content\":\"hello\"}}]}"

  assert glanty_llm.response(ok_body(body))
    == Ok(core.ModelOutput("hello", [], core.EndTurn))
}

pub fn response_reports_a_provider_error_test() {
  let body =
    "{\"error\":{\"message\":\"rate limited\",\"type\":\"rate_limit\"}}"

  assert glanty_llm.response(glanty_llm.HttpResponse(429, body))
    == Error(glanty_llm.ProviderError("rate limited"))
}

pub fn response_reports_a_bare_http_failure_test() {
  assert glanty_llm.response(glanty_llm.HttpResponse(502, "<html>nope</html>"))
    == Error(glanty_llm.HttpStatus(502, "<html>nope</html>"))
}

pub fn response_reports_an_error_object_sent_with_status_200_test() {
  let body = "{\"error\":{\"message\":\"bad key\"}}"

  assert glanty_llm.response(ok_body(body))
    == Error(glanty_llm.ProviderError("bad key"))
}

pub fn errors_render_as_one_line_test() {
  assert glanty_llm.error_to_string(glanty_llm.ProviderError("boom"))
    == "provider error: boom"
  assert glanty_llm.error_to_string(glanty_llm.HttpStatus(500, "oops"))
    == "http 500: oops"
  assert string.starts_with(
    glanty_llm.error_to_string(glanty_llm.InvalidToolSchema("t", "bad")),
    "invalid schema for tool t: ",
  )
}

// --- The JSON value tree ----------------------------------------------------

pub fn value_round_trips_a_schema_test() {
  let assert Ok(parsed) = glanty_value.parse(weather_tool().parameters)
  let assert Ok(again) = glanty_value.parse(glanty_value.to_string(parsed))

  assert field(again, "type") == glanty_value.Text("object")
  assert field(field(field(again, "properties"), "city"), "type")
    == glanty_value.Text("string")
  assert field(again, "required")
    == glanty_value.Array([glanty_value.Text("city")])
}

pub fn value_reads_every_json_shape_test() {
  let assert Ok(parsed) =
    glanty_value.parse(
      "{\"a\":1,\"b\":1.5,\"c\":true,\"d\":null,\"e\":[\"x\"]}",
    )

  assert sorted(parsed)
    == glanty_value.Object([
      #("a", glanty_value.Integer(1)),
      #("b", glanty_value.Number(1.5)),
      #("c", glanty_value.Boolean(True)),
      #("d", glanty_value.Null),
      #("e", glanty_value.Array([glanty_value.Text("x")])),
    ])
    |> sorted
}

pub fn value_rejects_a_broken_document_test() {
  assert glanty_value.is_json("{}") == True
  assert glanty_value.is_json("{\"a\":") == False
}

/// Object entries come from a Dict, so the order is not fixed. The tests sort
/// them before comparing.
fn sorted(document: glanty_value.Value) -> glanty_value.Value {
  case document {
    glanty_value.Object(entries) ->
      glanty_value.Object(
        list.sort(entries, fn(a, b) { string.compare(a.0, b.0) })
        |> list.map(fn(entry) { #(entry.0, sorted(entry.1)) }),
      )
    glanty_value.Array(values) -> glanty_value.Array(list.map(values, sorted))
    other -> other
  }
}

// --- The host side ----------------------------------------------------------
//
// These are the only tests that do IO. They aim at a closed port on localhost,
// so they never leave the machine: whatever goes wrong — a refused connection,
// a port the runtime declines to dial — the transport has to report it as an
// error rather than crash, and the reason must not carry the API key.

fn unreachable() -> glanty_llm.HttpRequest {
  let assert Ok(request) =
    glanty_llm.request(
      glanty_llm.Endpoint(
        base_url: "http://127.0.0.1:1/v1",
        api_key: "sk-must-not-appear",
        model: "test-model",
        max_tokens: 16,
        headers: [],
        steering: glanty_llm.no_steering,
      ),
      [core.UserMessage("hi")],
      [],
    )
  request
}

pub fn host_reports_a_transport_failure_test() {
  let assert Error(reason) = host.send(unreachable())

  assert reason != ""
}

pub fn host_reads_the_environment_test() {
  assert host.getenv("GLANTY_LLM_SURELY_UNSET_VARIABLE") == ""
}

// Steering shapes only what goes on the wire.

fn roles(messages: List(core.Message)) -> List(String) {
  list.map(messages, fn(message) {
    case message {
      core.SystemMessage(text) -> "system:" <> text
      core.UserMessage(text) -> "user:" <> text
      core.AssistantMessage(text, _) -> "assistant:" <> text
      core.ToolResultMessage(_, _, text, _) -> "tool:" <> text
    }
  })
}

fn steering() -> glanty_llm.Steering {
  glanty_llm.Steering(
    examples: [core.UserMessage("hi"), core.AssistantMessage("hello", [])],
    reminder: "stay in tone",
  )
}

pub fn examples_follow_the_system_message_and_the_reminder_comes_last_test() {
  let history = [
    core.SystemMessage("persona"),
    core.UserMessage("q"),
    core.AssistantMessage("a", []),
    core.UserMessage("q2"),
  ]
  assert roles(glanty_llm.steer(history, steering()))
    == [
      "system:persona",
      "user:hi",
      "assistant:hello",
      "user:q",
      "assistant:a",
      "user:q2",
      "system:stay in tone",
    ]
}

pub fn no_steering_leaves_the_history_alone_test() {
  let history = [core.SystemMessage("persona"), core.UserMessage("q")]
  assert glanty_llm.steer(history, glanty_llm.no_steering) == history
}

pub fn a_blank_reminder_adds_nothing_test() {
  let history = [core.SystemMessage("persona"), core.UserMessage("q")]
  let blank = glanty_llm.Steering(examples: [], reminder: "  \n")
  assert glanty_llm.steer(history, blank) == history
}

pub fn an_empty_history_is_not_steered_test() {
  assert glanty_llm.steer([], steering()) == []
}

// --- Falling back --------------------------------------------------------------

pub fn falls_back_when_the_provider_is_unavailable_test() {
  // 0 is "no HTTP response at all": DNS, TLS, timeout.
  assert glanty_llm.falls_back(0)
  assert glanty_llm.falls_back(429)
  assert glanty_llm.falls_back(500)
  assert glanty_llm.falls_back(503)
}

pub fn does_not_fall_back_on_a_rejected_request_test() {
  // A backup would refuse a malformed request or a bad key for the same reason.
  assert !glanty_llm.falls_back(200)
  assert !glanty_llm.falls_back(400)
  assert !glanty_llm.falls_back(401)
  assert !glanty_llm.falls_back(404)
}

pub fn model_chain_moves_to_the_backup_when_the_first_is_unreachable_test() {
  // Port 1 refuses the connection, so the first endpoint answers status 0 and
  // the chain moves on. The backup is unreachable too, which shows in the error
  // that both were tried, in order.
  let first =
    glanty_llm.Endpoint(
      base_url: "http://127.0.0.1:1/first",
      api_key: "none",
      model: "a",
      max_tokens: 0,
      headers: [],
      steering: glanty_llm.no_steering,
    )
  let second =
    glanty_llm.Endpoint(..first, base_url: "http://127.0.0.1:1/second")
  let assert Error(reason) =
    host.model_chain(first, [second])([core.UserMessage("hi")], [])
  assert string.starts_with(reason, "http://127.0.0.1:1/first: ")
}
