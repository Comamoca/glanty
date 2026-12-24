import glanty/core
import glanty/runtime
import glanty_agent/nango_tools
import glanty_llm.{type HttpRequest, type HttpResponse, HttpResponse}
import gleam/list
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

const sample_config =
  "{\"connections\":[{\"name\":\"work\",\"integration_id\":\"demo-integration\",\"connection_id\":\"demo-connection\"}]}"

fn find_tool(tools: List(runtime.Tool), name: String) -> runtime.Tool {
  let assert Ok(found) =
    list.find(tools, fn(tool) { tool.definition.name == name })
  found
}

pub fn config_requires_an_api_key_test() {
  let assert Error(_) = nango_tools.parse(sample_config, "")
  let assert Ok(_) = nango_tools.parse(sample_config, "dummy-token")
}

pub fn configured_tool_sends_a_get_through_nango_test() {
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let send = fn(request: HttpRequest) {
    assert request.method == "GET"
    assert request.url == "https://api.nango.dev/proxy/v1/me?limit=5"
    assert list.contains(request.headers, #(
      "authorization",
      "Bearer dummy-token",
    ))
    assert list.contains(request.headers, #(
      "provider-config-key",
      "demo-integration",
    ))
    assert list.contains(request.headers, #("connection-id", "demo-connection"))
    Ok(HttpResponse(200, "{\"id\":\"user-1\"}"))
  }
  let tool =
    find_tool(nango_tools.from_config(config, send), "nango_proxy_request")
  assert tool.run(
      "{\"connection\":\"work\",\"method\":\"GET\",\"path\":\"/v1/me?limit=5\"}",
    )
    == Ok("Nango Proxy returned HTTP 200: {\"id\":\"user-1\"}")
}

pub fn configured_mutating_request_encodes_json_body_test() {
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let send = fn(request: HttpRequest) {
    assert request.method == "POST"
    assert request.url == "https://api.nango.dev/proxy/v1/items"
    assert request.body == "{\"name\":\"test\"}"
    Ok(HttpResponse(201, "{\"id\":\"created\"}"))
  }
  let tool =
    find_tool(nango_tools.from_config(config, send), "nango_proxy_request")
  let assert Ok(answer) =
    tool.run(
      "{\"connection\":\"work\",\"method\":\"POST\",\"path\":\"/v1/items\",\"body\":\"{\\\"name\\\":\\\"test\\\"}\"}",
    )
  assert string.contains(answer, "201")
}

pub fn tool_cannot_use_an_unconfigured_connection_test() {
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let tool =
    find_tool(
      nango_tools.from_config(config, fn(_) { panic as "must not send" }),
      "nango_proxy_request",
    )
  let assert Error(core.InvalidArguments(_)) =
    tool.run(
      "{\"connection\":\"other\",\"method\":\"GET\",\"path\":\"/v1/me\"}",
    )
}

pub fn path_cannot_escape_the_proxy_origin_test() {
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let tool =
    find_tool(
      nango_tools.from_config(config, fn(_) { panic as "must not send" }),
      "nango_proxy_request",
    )
  let assert Error(core.InvalidArguments(_)) =
    tool.run(
      "{\"connection\":\"work\",\"method\":\"GET\",\"path\":\"//evil.example/x\"}",
    )
  let assert Error(core.InvalidArguments(_)) =
    tool.run(
      "{\"connection\":\"work\",\"method\":\"GET\",\"path\":\"/v1/../admin\"}",
    )
  let assert Error(core.InvalidArguments(_)) =
    tool.run(
      "{\"connection\":\"work\",\"method\":\"GET\",\"path\":\"/v1/me#fragment\"}",
    )
}

pub fn failing_proxy_status_is_reported_test() {
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let tool =
    find_tool(
      nango_tools.from_config(config, fn(_) {
        Ok(HttpResponse(401, "unauthorized"))
      }),
      "nango_proxy_request",
    )
  let assert Error(core.ToolFailed(message)) =
    tool.run("{\"connection\":\"work\",\"method\":\"GET\",\"path\":\"/v1/me\"}")
  assert string.contains(message, "401")
}

fn expect_method(
  expected_method: String,
  request: HttpRequest,
) -> Result(HttpResponse, String) {
  assert request.method == expected_method
  Ok(HttpResponse(204, ""))
}

pub fn configured_mutating_methods_are_forwarded_test() {
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let tool =
    find_tool(
      nango_tools.from_config(config, fn(request) {
        expect_method("PUT", request)
      }),
      "nango_proxy_request",
    )
  let assert Ok(_) =
    tool.run(
      "{\"connection\":\"work\",\"method\":\"PUT\",\"path\":\"/v1/items/1\",\"body\":\"{\\\"name\\\":\\\"new\\\"}\"}",
    )
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let tool =
    find_tool(
      nango_tools.from_config(config, fn(request) {
        expect_method("PATCH", request)
      }),
      "nango_proxy_request",
    )
  let assert Ok(_) =
    tool.run(
      "{\"connection\":\"work\",\"method\":\"PATCH\",\"path\":\"/v1/items/1\",\"body\":\"{\\\"name\\\":\\\"new\\\"}\"}",
    )
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let tool =
    find_tool(
      nango_tools.from_config(config, fn(request) {
        expect_method("DELETE", request)
      }),
      "nango_proxy_request",
    )
  let assert Ok(_) =
    tool.run(
      "{\"connection\":\"work\",\"method\":\"DELETE\",\"path\":\"/v1/items/1\"}",
    )
}

pub fn get_request_with_body_is_rejected_test() {
  let assert Ok(config) = nango_tools.parse(sample_config, "dummy-token")
  let tool =
    find_tool(
      nango_tools.from_config(config, fn(_) { panic as "must not send" }),
      "nango_proxy_request",
    )
  let assert Error(core.InvalidArguments(_)) =
    tool.run(
      "{\"connection\":\"work\",\"method\":\"GET\",\"path\":\"/v1/me\",\"body\":\"{}\"}",
    )
}

pub fn placeholder_connection_ids_are_rejected_test() {
  let document =
    "{\"connections\":[{\"name\":\"work\",\"integration_id\":\"REPLACE_WITH_INTEGRATION\",\"connection_id\":\"demo-connection\"}]}"
  let assert Error(reason) = nango_tools.parse(document, "dummy-token")
  assert string.contains(reason, "REPLACE_WITH")
}

pub fn duplicate_connection_aliases_are_rejected_test() {
  let document =
    "{\"connections\":[{\"name\":\"work\",\"integration_id\":\"first\",\"connection_id\":\"one\"},{\"name\":\"work\",\"integration_id\":\"second\",\"connection_id\":\"two\"}]}"
  let assert Error(reason) = nango_tools.parse(document, "dummy-token")
  assert string.contains(reason, "unique")
}
