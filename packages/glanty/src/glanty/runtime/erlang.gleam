//// The execution adapter for the Erlang target.
////
//// All it does is hand the pure loop (`glanty/runtime.run`) the side effects
//// of the Erlang target: standard error and a monotonic clock. The definitions
//// that touch those effects are guarded by `@target(erlang)`, so this module
//// still compiles on the JavaScript target.

import glanty/core
import glanty/runtime
import gleam/int
@target(erlang)
import gleam/io

@target(erlang)
/// Write one trace line to standard error.
///
/// Kept as a named function rather than used inline so that `glanty` can pass
/// it around as the emitter for `runtime.traced`.
pub fn trace(line: String) -> Nil {
  io.println_error(line)
}

@target(erlang)
@external(erlang, "glanty_ffi", "monotonic_ms")
fn monotonic_ms() -> Int

@target(erlang)
/// Run the loop with tracing on, then print the outcome and the elapsed time.
pub fn run(config: runtime.Config, history: List(core.Message)) -> core.Run {
  let started = monotonic_ms()
  let run = runtime.run(runtime.traced(config, trace), history)
  trace(summary_line(run, monotonic_ms() - started))
  run
}

/// Builds the outcome line. It touches no clock, so it works on both targets.
pub fn summary_line(run: core.Run, elapsed: Int) -> String {
  runtime.summary(run) <> " (" <> int.to_string(elapsed) <> "ms)"
}
