import glanty/core
import glanty/runtime
import glanty_agent/connector_tools
import glanty_agent/tools
import glanty_connectors/config
import glanty_llm.{type HttpRequest, HttpResponse}
import gleam/list
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

fn env(_: String) -> String {
  "x"
}

fn parsed(control: String) -> config.Config {
  let assert Ok(c) =
    config.parse(
      "{\"sources\":[{\"type\":\"remo\",\"token_env\":\"R\"" <> control <> "}]}",
      env,
    )
  c
}

fn tool(tools: List(runtime.Tool), name: String) -> runtime.Tool {
  let assert Ok(found) = list.find(tools, fn(t) { t.definition.name == name })
  found
}

pub fn no_control_section_means_no_tools_test() {
  assert connector_tools.from_config(parsed(""), fn(_) { Error("no") }) == []
}

pub fn control_section_offers_the_four_tools_test() {
  let tools =
    connector_tools.from_config(
      parsed(",\"control\":{\"appliances\":[\"ac1\"]}"),
      fn(_) { Error("no") },
    )
  assert list.map(tools, fn(t) { t.definition.name })
    == ["remo_list", "remo_send_signal", "remo_set_aircon", "remo_light"]
}

pub fn aircon_call_reaches_remo_only_inside_the_fence_test() {
  let sent = fn(request: HttpRequest) {
    assert string.contains(request.url, "/appliances/ac1/aircon_settings")
    assert request.body == "button=&operation_mode=cool&temperature=26"
    Ok(HttpResponse(200, "{}"))
  }
  let tools =
    connector_tools.from_config(
      parsed(",\"control\":{\"appliances\":[\"ac1\"]}"),
      sent,
    )
  let aircon = tool(tools, "remo_set_aircon")
  assert aircon.run(
      "{\"appliance_id\":\"ac1\",\"power\":\"on\",\"mode\":\"cool\",\"temperature\":26}",
    )
    == Ok("air conditioner ac1 set: on")
}

pub fn a_remo_error_is_reported_to_the_model_test() {
  let tools =
    connector_tools.from_config(
      parsed(",\"control\":{\"signals\":[\"s\"]}"),
      fn(_) { Ok(HttpResponse(429, "slow down")) },
    )
  let assert Error(core.ToolFailed(reason)) =
    tool(tools, "remo_send_signal").run("{\"signal_id\":\"s\"}")
  assert string.contains(reason, "429")
}

pub fn refreshing_adds_a_tool_that_is_new_test() {
  let result = tools.replace_named([tools.sum()], [tools.word_count()])
  let names = list.map(result, fn(t) { t.definition.name })
  assert names == ["sum", "word_count"]
}
