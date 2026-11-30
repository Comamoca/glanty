//// What the agent tells an operator about itself: counters an HTTP scrape
//// reads, and events written as one JSON line each on stderr, where the
//// journal keeps them next to everything else the process printed.
////
//// Nothing here changes what the agent does. A counter that cannot be kept or
//// an endpoint that cannot listen is reported once and otherwise ignored.
////
//// Counters and the endpoint are Erlang only. On JavaScript the counters are
//// dropped and the events are still written.

import glanty_llm/host
import gleam/bool
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/string

/// Add one to the counter `name` with these labels. `name` ends in `_total`.
pub fn count(name: String, labels: List(#(String, String))) -> Nil {
  add("counter", name, labels, 1)
}

/// Record that something took `milliseconds`: `<name>_seconds_sum` grows by
/// that much and `<name>_seconds_count` by one.
pub fn observe(
  name: String,
  labels: List(#(String, String)),
  milliseconds: Int,
) -> Nil {
  add("seconds", name, labels, milliseconds * 1000)
  add("counter", name <> "_seconds_count", labels, 1)
}

/// Run `work` and `observe` how long it took.
pub fn timed(
  name: String,
  labels: List(#(String, String)),
  work: fn() -> a,
) -> #(a, Int) {
  let started = monotonic_ms()
  let value = work()
  let took = monotonic_ms() - started
  observe(name, labels, took)
  #(value, took)
}

/// Write one event to stderr as a line of JSON:
/// `{"glanty_event":"turn_finished","ts":1731900000000,...}`.
///
/// The `glanty_event` field is what a log pipeline keys on to tell these lines
/// from the rest of the output. `ts` is wall-clock milliseconds.
///
/// Events are written when the process's output goes to the journal, which
/// systemd says by setting `JOURNAL_STREAM` to the device and inode of that
/// stream. The variable is inherited by whatever a service starts, a terminal
/// included, so it counts only when stderr is that very stream. A person at a
/// terminal does not
/// see JSON between the agent's lines. `GLANTY_EVENTS=1` or `0` decides
/// instead.
pub fn event(kind: String, fields: List(#(String, json.Json))) -> Nil {
  use <- bool.guard(
    !events_wanted(
      host.getenv("GLANTY_EVENTS"),
      host.getenv("JOURNAL_STREAM"),
      stderr_identity(),
    ),
    Nil,
  )
  json.object([
    #("glanty_event", json.string(kind)),
    #("ts", json.int(system_ms())),
    ..fields
  ])
  |> json.to_string
  |> io.println_error
}

/// Whether to write events, from `GLANTY_EVENTS` and `JOURNAL_STREAM`.
pub fn events_wanted(
  setting: String,
  journal_stream: String,
  stderr: String,
) -> Bool {
  case string.lowercase(string.trim(setting)) {
    "1" | "on" | "true" -> True
    "0" | "off" | "false" -> False
    _ -> journal_stream != "" && journal_stream == stderr
  }
}

/// A string shortened to `limit` characters, for a field that would otherwise
/// carry a whole tool output into the log.
pub fn clip(text: String, limit: Int) -> String {
  case string.length(text) > limit {
    True -> string.slice(text, 0, limit) <> "…"
    False -> text
  }
}

/// Start the `/metrics` endpoint when `GLANTY_METRICS_ADDR` asks for one, as
/// `host:port` or `:port` (all interfaces). Unset means no endpoint.
pub fn serve_from_environment() -> Nil {
  case parse_address(string.trim(host.getenv("GLANTY_METRICS_ADDR"))) {
    Ok(#(ip, port)) ->
      case serve(ip, port) {
        Ok(Nil) ->
          io.println_error(
            "metrics: serving /metrics on " <> ip <> ":" <> int.to_string(port),
          )
        Error(reason) ->
          io.println_error("metrics: could not listen: " <> reason)
      }
    Error("") -> Nil
    Error(reason) -> io.println_error("metrics: " <> reason)
  }
}

/// Put what the process is doing into the log without anyone asking:
///
/// - a `vm_stats` event every `GLANTY_STATS_INTERVAL` seconds (60 when unset,
///   `0` for none) with the process count, memory (the VM's own account and
///   the kernel's resident set), run queue, the longest mailbox, and the five
///   processes holding the most memory, so the numbers are there when nobody
///   scrapes `/metrics`;
/// - an `erlang_error` event, and one more on `erlang_logged_errors_total`,
///   for everything the VM logs at error level: chiefly a process that
///   crashed with nobody linked to it to notice.
///
/// Events follow the same rule as `event`: off at a terminal.
pub fn report_from_environment() -> Nil {
  watch_errors(fn(level, text) {
    add("counter", "erlang_logged_errors_total", [#("level", level)], 1)
    event("erlang_error", [
      #("level", json.string(level)),
      #("reason", json.string(clip(text, 1000))),
    ])
  })
  case stats_interval(host.getenv("GLANTY_STATS_INTERVAL")) {
    Ok(seconds) if seconds > 0 -> start_ticker(seconds * 1000, write_vm_stats)
    Ok(_) -> Nil
    Error(reason) -> io.println_error("metrics: " <> reason)
  }
}

/// Seconds between `vm_stats` events, from `GLANTY_STATS_INTERVAL`. Unset is
/// 60. Zero is `Ok(0)`, and `every` is never called with it.
pub fn stats_interval(setting: String) -> Result(Int, String) {
  case string.trim(setting) {
    "" -> Ok(60)
    text ->
      case int.parse(text) {
        Ok(seconds) if seconds >= 0 -> Ok(seconds)
        _ -> Error("GLANTY_STATS_INTERVAL is not a number of seconds: " <> text)
      }
  }
}

fn write_vm_stats() -> Nil {
  let #(numbers, longest) = vm_stats()
  event("vm_stats", [
    #("longest_queue_process", json.string(longest)),
    #("top_processes", json.array(top_processes(5), process_json)),
    ..list.map(numbers, fn(pair) { #(pair.0, json.int(pair.1)) })
  ])
}

fn process_json(process: #(String, Int, Int, Int)) -> json.Json {
  let #(name, bytes, queue, reductions) = process
  json.object([
    #("process", json.string(name)),
    #("memory_bytes", json.int(bytes)),
    #("queue", json.int(queue)),
    #("reductions", json.int(reductions)),
  ])
}

/// The `count` processes holding the most memory, as name, bytes, mailbox
/// length and reductions. A process is named by its label (`set_label`), its
/// registered name, or the function it is in. Empty on JavaScript.
@external(erlang, "glanty_agent_telemetry_ffi", "top_processes")
@external(javascript, "./ffi.mjs", "telemetryTopProcesses")
pub fn top_processes(count: Int) -> List(#(String, Int, Int, Int))

/// Name the calling process in `/metrics` and in `vm_stats`. Nothing on
/// JavaScript, which has no processes.
@external(erlang, "glanty_agent_telemetry_ffi", "set_label")
@external(javascript, "./ffi.mjs", "telemetrySetLabel")
pub fn set_label(label: String) -> Nil

/// `host:port` or `:port` as an IP and a port. An empty address is
/// `Error("")`: nothing was asked for.
pub fn parse_address(address: String) -> Result(#(String, Int), String) {
  case address {
    "" -> Error("")
    _ ->
      case string.split(address, ":") |> list.reverse {
        [port, ..host_parts] ->
          case int.parse(port), string.join(list.reverse(host_parts), ":") {
            Ok(port), "" if port > 0 && port < 65_536 -> Ok(#("0.0.0.0", port))
            Ok(port), ip if port > 0 && port < 65_536 -> Ok(#(ip, port))
            _, _ -> Error("GLANTY_METRICS_ADDR is not host:port: " <> address)
          }
        [] -> Error("GLANTY_METRICS_ADDR is not host:port: " <> address)
      }
  }
}

/// The text a scrape of `/metrics` returns now.
@external(erlang, "glanty_agent_telemetry_ffi", "render")
@external(javascript, "./ffi.mjs", "telemetryRender")
pub fn render() -> String

@external(erlang, "glanty_agent_telemetry_ffi", "add")
@external(javascript, "./ffi.mjs", "telemetryAdd")
fn add(
  kind: String,
  name: String,
  labels: List(#(String, String)),
  value: Int,
) -> Nil

@external(erlang, "glanty_agent_telemetry_ffi", "serve")
@external(javascript, "./ffi.mjs", "telemetryServe")
fn serve(ip: String, port: Int) -> Result(Nil, String)

/// What the VM looks like now, as named numbers, and the process with the
/// longest mailbox. Empty on JavaScript.
@external(erlang, "glanty_agent_telemetry_ffi", "vm_stats")
@external(javascript, "./ffi.mjs", "telemetryVmStats")
pub fn vm_stats() -> #(List(#(String, Int)), String)

/// `every`, linked to the caller and started at most once.
@external(erlang, "glanty_agent_telemetry_ffi", "start_ticker")
@external(javascript, "./ffi.mjs", "telemetryEvery")
fn start_ticker(milliseconds: Int, work: fn() -> Nil) -> Nil

@external(erlang, "glanty_agent_telemetry_ffi", "watch_errors")
@external(javascript, "./ffi.mjs", "telemetryWatchErrors")
fn watch_errors(report: fn(String, String) -> Nil) -> Nil

@external(erlang, "glanty_agent_telemetry_ffi", "monotonic_ms")
@external(javascript, "./ffi.mjs", "telemetryMonotonicMs")
pub fn monotonic_ms() -> Int

@external(erlang, "glanty_agent_telemetry_ffi", "system_ms")
@external(javascript, "./ffi.mjs", "telemetrySystemMs")
fn system_ms() -> Int

@external(erlang, "glanty_agent_telemetry_ffi", "stderr_identity")
@external(javascript, "./ffi.mjs", "telemetryStderrIdentity")
fn stderr_identity() -> String
