//// The host side of the sans-IO split: the only module in this package that
//// performs IO synchronously.
////
//// `glanty_llm` builds a request and reads a response without touching the
//// world; this module moves the bytes and reads the process environment. The
//// environment and the command line come from `envoy` and `argv`, which cover
//// both targets in Gleam, so what is left behind an `@external` here is the
//// transport and standard input — the two the ecosystem does not cover.
////
//// Everything is synchronous, because `glanty/runtime.run` is synchronous. On
//// Erlang that is `httpc`. On Node it is `fetch` on a worker thread, with the
//// calling thread parked in `Atomics.wait` until the answer comes back through
//// shared memory, since Node cannot await a Promise from inside a synchronous
//// call. For a driver that awaits promises rather than blocking on them, see
//// `glanty_llm/async`.

import argv
import envoy
@target(erlang)
import glanty/core
import glanty/runtime
import glanty_llm.{type HttpRequest, type HttpResponse}
@target(erlang)
import glanty_llm/stream
import gleam/result

/// Send a request and wait for the response.
///
/// A transport level failure (DNS, TLS, timeout) comes back as `Error` with the
/// reason; an HTTP status the server actually sent — including 500 — comes back
/// as `Ok`, because that is a response the client can read.
pub fn send(request: HttpRequest) -> Result(HttpResponse, String) {
  case
    send_raw(
      request.method,
      request.url,
      glanty_llm.header_lines(request),
      request.body,
    )
  {
    // Status 0 is the agreed marker for "no HTTP response happened at all".
    #(0, reason) -> Error(reason)
    #(status, body) -> Ok(glanty_llm.HttpResponse(status: status, body: body))
  }
}

/// An environment variable, or `""` when it is unset.
///
/// Callers treat unset and empty the same way — both mean "not configured" —
/// so the `Result` is flattened here rather than at every call site.
pub fn getenv(name: String) -> String {
  envoy.get(name) |> result.unwrap("")
}

/// The arguments after `--`, as passed to `gleam run`.
pub fn argv() -> List(String) {
  argv.load().arguments
}

/// Read one line from standard input, returning `""` at end of input.
@external(erlang, "glanty_llm_ffi", "read_line")
@external(javascript, "./ffi.mjs", "read_line")
pub fn read_line() -> String

@external(erlang, "glanty_llm_ffi", "send")
@external(javascript, "./ffi.mjs", "send")
fn send_raw(
  method: String,
  url: String,
  headers: String,
  body: String,
) -> #(Int, String)

/// A model function for `glanty/runtime.run`, talking to an OpenAI compatible
/// endpoint over the synchronous transport.
///
/// This is the whole join between the three layers: build a request, send it,
/// read the answer. Every failure becomes the string the loop reports as a model
/// failure.
pub fn model(endpoint: glanty_llm.Endpoint) -> runtime.Model {
  fn(history, declared) {
    use request <- result.try(
      glanty_llm.request(endpoint, history, declared)
      |> result.map_error(glanty_llm.error_to_string),
    )
    use response <- result.try(send(request))
    glanty_llm.response(response)
    |> result.map_error(glanty_llm.error_to_string)
  }
}

@target(erlang)
/// A model that reports assistant text as it arrives. `first` is true for the
/// first piece of each model invocation; `on_end` gets whether text was shown.
pub fn model_stream(
  endpoint: glanty_llm.Endpoint,
  on_delta: fn(String, Bool) -> Nil,
  on_end: fn(Bool) -> Nil,
) -> runtime.Model {
  fn(history, declared) {
    use request <- result.try(
      glanty_llm.stream_request(endpoint, history, declared)
      |> result.map_error(glanty_llm.error_to_string),
    )
    let #(status, body, state) =
      send_stream_raw(
        request.method,
        request.url,
        glanty_llm.header_lines(request),
        request.body,
        stream.new(),
        fn(state, chunk) {
          let #(next, pieces) = stream.feed(state, chunk)
          deliver(pieces, state.content == "", on_delta)
          next
        },
      )
    let shown = state.content != ""
    let answer = case status {
      0 -> Error(body)
      _ -> finish_body(status, body, state, on_delta)
    }
    on_end(shown || has_content(answer))
    answer
  }
}

@target(erlang)
/// Report each piece; only the first piece of a fresh invocation is `first`.
fn deliver(
  pieces: List(String),
  first: Bool,
  on_delta: fn(String, Bool) -> Nil,
) -> Nil {
  case pieces {
    [] -> Nil
    [piece, ..rest] -> {
      on_delta(piece, first)
      deliver(rest, False, on_delta)
    }
  }
}

@target(erlang)
fn finish_body(
  status: Int,
  body: String,
  state: stream.Stream,
  on_delta: fn(String, Bool) -> Nil,
) -> Result(core.ModelOutput, String) {
  case body {
    "" -> stream.finish(state)
    _ ->
      case glanty_llm.response(glanty_llm.HttpResponse(status, body)) {
        Ok(output) -> {
          case output.content {
            "" -> Nil
            content -> on_delta(content, True)
          }
          Ok(output)
        }
        Error(error) -> Error(glanty_llm.error_to_string(error))
      }
  }
}

@target(erlang)
fn has_content(answer: Result(core.ModelOutput, String)) -> Bool {
  result.unwrap(result.map(answer, fn(output) { output.content != "" }), False)
}

@target(erlang)
@external(erlang, "glanty_llm_ffi", "send_stream")
fn send_stream_raw(
  method: String,
  url: String,
  headers: String,
  body: String,
  state: stream.Stream,
  on_chunk: fn(stream.Stream, String) -> stream.Stream,
) -> #(Int, String, stream.Stream)
