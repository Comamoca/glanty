# glanty

A minimal AI agent loop that runs on both the Erlang and JavaScript targets.

## 🚀 How to use

```sh
gleam add glanty@1
```

```gleam
import glanty/core
import glanty/runtime

pub fn main() {
  let weather =
    runtime.Tool(
      definition: core.ToolDefinition(
        name: "weather",
        description: "Returns the weather for a city",
        parameters: "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}}}",
      ),
      // The arguments are a raw JSON string. Parsing them is up to the tool.
      run: fn(_arguments) { Ok("sunny") },
    )

  let config =
    runtime.Config(model: my_model, tools: [weather], max_turns: 8)

  let run = runtime.run(config, [core.UserMessage("What's the weather in Tokyo?")])

  case run.stop {
    core.Completed(answer) -> answer
    core.Truncated(_) -> "the output was cut off"
    core.ModelFailed(reason) -> reason
    core.TurnLimit(_) -> "turn limit reached"
  }
}
```

## 🧩 Modules

| Module | Role |
| --- | --- |
| `glanty/core` | Public data types only. No types holding functions, no HTTP, no FFI, no loop |
| `glanty/runtime` | The pure state machine (history updates, failure triage, stop conditions) and a synchronous driver |
| `glanty/runtime/erlang` | Runtime adapter for Erlang (tracing and clock FFI) |
| `glanty/runtime/javascript` | Runtime adapter for JavaScript (same) |
| `glanty` | A runnable example |

`ToolDefinition` (what the model is told) is plain data in `core`. The tool
implementation (`runtime.ToolImpl`) appears only in `runtime`. `runtime.Tool`
ties the two together.

## The loop never calls the model

At the heart of `runtime` is a **pure state machine with no function values**.
It returns what it wants done next as data, and the driver does the calling.

```gleam
pub type Want {
  WantModel(history: List(Message), tools: List(ToolDefinition))
  WantCalls(calls: List(Dispatch))  // a whole turn at once
  Finished(run: Run)
}

pub type Dispatch {
  CallTool(call: ToolCall)
  CallAgent(call: ToolCall, agent: AgentDefinition)
}

pub fn begin(tools: List(ToolDefinition), max_turns: Int, history: List(Message)) -> #(Session, Want)
pub fn model_returned(session: Session, reply: Result(ModelOutput, String)) -> #(Session, Want)
pub fn calls_returned(session: Session, results: List(#(String, Result(String, ToolFailure)))) -> #(Session, Want)
```

The only driver shipped here is the synchronous `runtime.run`. An asynchronous
driver (driven by `fetch`) lives in `glanty_llm/async` in
[glanty_llm](../glanty_llm/). There is still only one loop, so the stop
conditions and failure handling do not depend on the driver.

`WantCalls` contains only calls that are declared and have complete arguments.
The loop itself answers calls to unknown tools and calls whose arguments were
cut off. Drivers make no decisions, so every driver behaves the same.

The calls in `WantCalls` do not depend on each other, so they may run one after
another or all at once. The synchronous driver runs them in order; the promise
driver (`glanty_llm/async`) and the OTP driver (`glanty_otp`) run them
concurrently. Results go back to `calls_returned` paired with their call id, in
any order. History records them in the order the model listed them, so
finishing order does not change the history. A call whose result never comes
back is recorded as a failure, so every call ends up with exactly one result.

## When the loop stops

| Event | Handling |
| --- | --- |
| Unknown tool | Sent back to the model as a failed `ToolResultMessage` (continues) |
| Invalid arguments | Same (continues) |
| Tool failed | Same (continues) |
| Tool call with truncated arguments | Not run; sent back as a failure under the same ID (continues) |
| Truncated response | Stops with `core.Truncated`. Tool calls are not run |
| Model call failed | Stops with `core.ModelFailed` |
| Turn limit reached | Stops with `core.TurnLimit` |

## Talking to a real LLM

This package depends only on `gleam_stdlib` and contains neither HTTP nor JSON.
The sans-IO client for real APIs is [glanty_llm](../glanty_llm/), and a working
agent is [glanty_agent](../glanty_agent/).

```sh
cd ../glanty_agent
export OPENAI_API_KEY=...
gleam run -- "Add the numbers from 1 to 10"
```

## ⛏️ Development

```sh
gleam run --target erlang        # the example
gleam run --target javascript
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```
