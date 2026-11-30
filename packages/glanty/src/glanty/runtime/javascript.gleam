//// The execution adapter for the JavaScript target.
////
//// Same shape as `glanty/runtime/erlang`, with the side effects swapped for
//// the JavaScript ones. The definitions that touch those effects are guarded
//// by `@target(javascript)`, so this module still compiles on the Erlang
//// target.

import glanty/core
import glanty/runtime
import gleam/int
@target(javascript)
import gleam/io

@target(javascript)
/// Write one trace line to standard error.
///
/// Kept as a named function rather than used inline so that `glanty` can pass
/// it around as the emitter for `runtime.traced`.
pub fn trace(line: String) -> Nil {
  io.println_error(line)
}

@target(javascript)
@external(javascript, "./ffi.mjs", "monotonicMs")
fn monotonic_ms() -> Int

@target(javascript)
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
