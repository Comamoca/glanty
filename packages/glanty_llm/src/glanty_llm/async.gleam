//// The asynchronous half: a `Promise` driver for glanty's loop, and a `fetch`
//// transport to go with it.
////
//// `glanty/runtime` is a pure state machine, so the loop does not have to be
//// rewritten to become asynchronous: only the driver changes. The one here
//// awaits each model call, and the tool calls of a turn all at once.
//// `glanty_llm/host` reaches the
//// same `fetch` from a synchronous caller, but it has to block a thread to do
//// it; this driver does not, so it is the better choice wherever the caller can
//// be asynchronous.
////
//// The types are visible on both targets and everything that touches a promise
//// is annotated `@target(javascript)`, so this module still compiles on Erlang,
//// where it is of no use.

import glanty/core
import glanty/runtime
import glanty_llm
@target(javascript)
import glanty_llm/stream
import gleam/javascript/promise.{type Promise}
import gleam/list
@target(javascript)
import gleam/result

/// A model invocation that answers later.
pub type Model =
  fn(List(core.Message), List(core.ToolDefinition)) ->
    Promise(Result(core.ModelOutput, String))

/// A tool implementation that answers later.
pub type ToolImpl =
  fn(String) -> Promise(Result(String, core.ToolFailure))

/// Declaration and asynchronous implementation, as `runtime.Tool` is for the
/// synchronous driver.
pub type Tool {
  Tool(definition: core.ToolDefinition, run: ToolImpl)
}

/// Declaration and the configuration a delegated run is performed with, as
/// `runtime.Agent` is for the synchronous driver.
pub type Agent {
  Agent(definition: core.AgentDefinition, config: Config)
}

/// Settings for one asynchronous run.
pub type Config {
  Config(model: Model, tools: List(Tool), agents: List(Agent), max_turns: Int)
}

/// A `Config` with no agents.
pub fn solo(
  model model: Model,
  tools tools: List(Tool),
  max_turns max_turns: Int,
) -> Config {
  Config(model: model, tools: tools, agents: [], max_turns: max_turns)
}

/// The agents as declared to the model.
pub fn agent_definitions(agents: List(Agent)) -> List(core.AgentDefinition) {
  list.map(agents, fn(agent) { agent.definition })
}

/// Re-exported so that writing another driver against the state machine only
/// takes an import of this module.
pub type Session =
  runtime.Session

pub type Want =
  runtime.Want

pub type Request =
  glanty_llm.HttpRequest

pub type Response =
  glanty_llm.HttpResponse

/// The tools as declared to the model.
pub fn definitions(tools: List(Tool)) -> List(core.ToolDefinition) {
  list.map(tools, fn(tool) { tool.definition })
}

@target(javascript)
/// Run the loop to the end, awaiting every model call and every tool call.
///
/// The stop conditions and the failure taxonomy are the ones in
/// `glanty/runtime`: this function only performs what the state machine asks
/// for, in the order it asks.
pub fn run(config: Config, history: List(core.Message)) -> Promise(core.Run) {
  let #(session, want) =
    runtime.begin_with_agents(
      definitions(config.tools),
      agent_definitions(config.agents),
      config.max_turns,
      history,
    )
  drive(config, session, want)
}

@target(javascript)
/// Wrap a synchronous tool for use with this driver.
pub fn from_sync(tool: runtime.Tool) -> Tool {
  Tool(definition: tool.definition, run: fn(arguments) {
    promise.resolve(tool.run(arguments))
  })
}

@target(javascript)
/// Send a request with `fetch`, awaiting the response.
///
/// Same contract as `host.send`: a transport level failure is `Error`, while any
/// status the server actually sent is `Ok`. A rejected promise is folded into
/// the failure case by the FFI, so nothing is thrown at Gleam.
pub fn send(request: Request) -> Promise(Result(Response, String)) {
  use answer <- promise.await(send_fetch(
    request.method,
    request.url,
    glanty_llm.header_lines(request),
    request.body,
  ))
  promise.resolve(case answer {
    // Status 0 is the agreed marker for "no HTTP response happened at all".
    #(0, reason) -> Error(reason)
    #(status, body) -> Ok(glanty_llm.HttpResponse(status: status, body: body))
  })
}

@target(javascript)
fn drive(config: Config, session: Session, want: Want) -> Promise(core.Run) {
  case want {
    runtime.Finished(run) -> promise.resolve(run)
    runtime.WantModel(history:, tools:) -> {
      use reply <- promise.await(config.model(history, tools))
      let #(session, want) = runtime.model_returned(session, reply)
      drive(config, session, want)
    }
    // Every call of the turn is started before any is awaited, so they are in
    // flight together. A delegated child's run is one more promise among them,
    // and its outcome is recorded like a tool's.
    runtime.WantCalls(calls) -> {
      use results <- promise.await(
        promise.await_list(list.map(calls, perform(config, _))),
      )
      let #(session, want) = runtime.calls_returned(session, results)
      drive(config, session, want)
    }
  }
}

@target(javascript)
fn perform(
  config: Config,
  dispatch: runtime.Dispatch,
) -> Promise(#(String, Result(String, core.ToolFailure))) {
  let call = runtime.dispatched(dispatch)
  let result = case dispatch {
    runtime.CallTool(call) -> invoke(config.tools, call)
    runtime.CallAgent(call, definition) ->
      delegated(config.agents, call, definition)
  }
  promise.map(result, fn(result) { #(call.id, result) })
}

@target(javascript)
fn delegated(
  agents: List(Agent),
  call: core.ToolCall,
  definition: core.AgentDefinition,
) -> Promise(Result(String, core.ToolFailure)) {
  case
    list.find(agents, fn(agent) { agent.definition.name == definition.name })
  {
    Ok(agent) -> {
      use child <- promise.await(
        run(agent.config, [
          core.UserMessage(call.arguments),
        ]),
      )
      promise.resolve(runtime.collapse(child))
    }
    // The machine only routes to declared agents, so this means the driver was
    // handed a declaration without a configuration.
    Error(Nil) ->
      promise.resolve(
        Error(core.ToolFailed("no configuration for agent " <> definition.name)),
      )
  }
}

@target(javascript)
fn invoke(
  tools: List(Tool),
  call: core.ToolCall,
) -> Promise(Result(String, core.ToolFailure)) {
  case list.find(tools, fn(tool) { tool.definition.name == call.name }) {
    Ok(tool) -> tool.run(call.arguments)
    // The machine only asks for declared tools, so this means the driver was
    // handed a declaration without an implementation.
    Error(Nil) ->
      promise.resolve(
        Error(core.ToolFailed("no implementation for tool " <> call.name)),
      )
  }
}

@target(javascript)
@external(javascript, "./ffi.mjs", "sendAsync")
fn send_fetch(
  method: String,
  url: String,
  headers: String,
  body: String,
) -> Promise(#(Int, String))

@target(javascript)
/// A model function for `run`, talking to an OpenAI compatible endpoint with
/// `fetch`.
///
/// The synchronous counterpart is `host.model`; the only difference is that the
/// answer arrives later.
pub fn model(endpoint: glanty_llm.Endpoint) -> Model {
  fn(history, declared) {
    case glanty_llm.request(endpoint, history, declared) {
      Error(error) -> promise.resolve(Error(glanty_llm.error_to_string(error)))
      Ok(request) -> {
        use answer <- promise.await(send(request))
        promise.resolve(decode_answer(answer))
      }
    }
  }
}

@target(javascript)
fn decode_answer(
  answer: Result(glanty_llm.HttpResponse, String),
) -> Result(core.ModelOutput, String) {
  use response <- result.try(answer)
  glanty_llm.response(response)
  |> result.map_error(glanty_llm.error_to_string)
}

@target(javascript)
/// A streaming model for the promise driver.
pub fn model_stream(
  endpoint: glanty_llm.Endpoint,
  on_delta: fn(String, Bool) -> Nil,
  on_end: fn(Bool) -> Nil,
) -> Model {
  fn(history, declared) {
    case glanty_llm.stream_request(endpoint, history, declared) {
      Error(error) -> promise.resolve(Error(glanty_llm.error_to_string(error)))
      Ok(request) -> {
        use answer <- promise.await(
          send_fetch_stream(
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
          ),
        )
        let #(status, body, state) = answer
        let shown = state.content != ""
        let result = case status {
          0 -> Error(body)
          _ -> finish_body(status, body, state, on_delta)
        }
        on_end(shown || has_content(result))
        promise.resolve(result)
      }
    }
  }
}

@target(javascript)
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

@target(javascript)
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

@target(javascript)
fn has_content(answer: Result(core.ModelOutput, String)) -> Bool {
  result.unwrap(result.map(answer, fn(output) { output.content != "" }), False)
}

@target(javascript)
@external(javascript, "./ffi.mjs", "sendAsyncStream")
fn send_fetch_stream(
  method: String,
  url: String,
  headers: String,
  body: String,
  state: stream.Stream,
  on_chunk: fn(stream.Stream, String) -> stream.Stream,
) -> Promise(#(Int, String, stream.Stream))

@target(javascript)
/// Run the loop and hand the outcome to `next` when it is done.
///
/// For callers that would rather not import `gleam/javascript/promise`, such as
/// a CLI: `main` returns before the work finishes, and Node stays alive while
/// the request is in flight.
pub fn run_then(
  config: Config,
  history: List(core.Message),
  next: fn(core.Run) -> Nil,
) -> Nil {
  let _pending = promise.map(run(config, history), next)
  Nil
}

@target(javascript)
/// Wrap a whole set of synchronous tools for use with this driver.
pub fn from_sync_each(tools: List(runtime.Tool)) -> List(Tool) {
  list.map(tools, from_sync)
}
