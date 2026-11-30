import glanty_agent/telemetry
@target(erlang)
import gleam/list
@target(erlang)
import gleam/string

pub fn an_address_is_host_and_port_test() {
  assert telemetry.parse_address("100.90.33.15:9568")
    == Ok(#("100.90.33.15", 9568))
  assert telemetry.parse_address(":9568") == Ok(#("0.0.0.0", 9568))
  assert telemetry.parse_address("") == Error("")
  let assert Error(_) = telemetry.parse_address("localhost")
  let assert Error(_) = telemetry.parse_address("1.2.3.4:99999")
}

pub fn a_long_field_is_clipped_test() {
  assert telemetry.clip("abcdef", 3) == "abc…"
  assert telemetry.clip("abc", 3) == "abc"
}

@target(erlang)
pub fn counters_and_durations_appear_in_the_scrape_test() {
  telemetry.count("glanty_test_things_total", [#("kind", "a\"b")])
  telemetry.count("glanty_test_things_total", [#("kind", "a\"b")])
  telemetry.observe("glanty_test_wait", [], 1500)
  let text = telemetry.render()
  assert string.contains(text, "glanty_test_things_total{kind=\"a\\\"b\"} 2\n")
  assert string.contains(text, "glanty_test_wait_seconds_sum 1.5\n")
  assert string.contains(text, "glanty_test_wait_seconds_count 1\n")
  assert string.contains(text, "erlang_vm_memory_bytes{kind=\"total\"}")
}

@target(erlang)
pub fn the_endpoint_answers_a_scrape_test() {
  let assert Ok(Nil) = serve_for_test("127.0.0.1", 19_568)
  telemetry.count("glanty_test_scraped_total", [])
  let assert Ok(body) = get("127.0.0.1", 19_568, "/metrics")
  assert string.contains(body, "HTTP/1.1 200 OK")
  assert string.contains(body, "glanty_test_scraped_total 1")
  let assert Ok(missing) = get("127.0.0.1", 19_568, "/nope")
  assert string.contains(missing, "404")
}

@target(erlang)
@external(erlang, "glanty_agent_telemetry_ffi", "serve")
fn serve_for_test(ip: String, port: Int) -> Result(Nil, String)

@target(erlang)
@external(erlang, "telemetry_test_ffi", "get")
fn get(ip: String, port: Int, path: String) -> Result(String, Nil)

pub fn events_go_to_the_journal_unless_told_otherwise_test() {
  assert telemetry.events_wanted("", "8:12345", "8:12345")
  // Inherited from a service that started this terminal: not our stderr.
  assert !telemetry.events_wanted("", "8:12345", "8:999")
  assert !telemetry.events_wanted("", "", "")
  assert telemetry.events_wanted("1", "", "8:999")
  assert !telemetry.events_wanted("off", "8:12345", "8:12345")
}

pub fn the_stats_interval_defaults_to_a_minute_test() {
  assert telemetry.stats_interval("") == Ok(60)
  assert telemetry.stats_interval(" 15 ") == Ok(15)
  assert telemetry.stats_interval("0") == Ok(0)
  let assert Error(_) = telemetry.stats_interval("-1")
  let assert Error(_) = telemetry.stats_interval("soon")
}

@target(erlang)
pub fn vm_stats_count_the_processes_test() {
  let #(numbers, _longest) = telemetry.vm_stats()
  let assert Ok(count) = list.key_find(numbers, "process_count")
  assert count > 0
  let assert Ok(_) = list.key_find(numbers, "memory_total_bytes")
  let assert Ok(_) = list.key_find(numbers, "longest_queue")
}

@target(erlang)
pub fn errors_the_vm_logs_are_counted_test() {
  telemetry.report_from_environment()
  log_error("glanty telemetry test: a deliberate error")
  // The logger hands the event to handlers in the calling process, so it is
  // counted by the time `log_error` returns.
  assert string.contains(
    telemetry.render(),
    "erlang_logged_errors_total{level=\"error\"}",
  )
}

@target(erlang)
@external(erlang, "telemetry_test_ffi", "log_error")
fn log_error(text: String) -> Nil
