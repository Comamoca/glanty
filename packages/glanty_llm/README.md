# glanty_llm

A **sans-IO** client for OpenAI-compatible Chat Completions, plus its
transports. Runs on both the Erlang and JavaScript targets. A working agent is
[glanty_agent](../glanty_agent/).

## What sans-IO means here

The client part of this package **sends not a single byte**.

```
glanty_llm.request(endpoint, history, tools) -> HttpRequest   pure
          ↓ transport (the only IO)
glanty_llm.response(HttpResponse) -> core.ModelOutput          pure
```

`HttpRequest` and `HttpResponse` are plain records holding
`#(method, url, headers, body)` and `#(status, body)`, so anything that can move
bytes can implement a transport. As a result, the protocol layer (encoding,
decoding, mapping `finish_reason`, detecting truncated tool calls) is **tested
on both targets without a network**.

| Module | IO | Role |
| --- | --- | --- |
| `glanty_llm` | no | Builds requests and reads responses |
| `glanty_value` | no | JSON value tree, so tool schemas are not embedded as strings |
| `glanty_llm/host` | **yes** | Synchronous transport. `httpc` on Erlang, `fetch` in a worker on Node |
| `glanty_llm/async` | **yes** | Asynchronous transport (`fetch`) and a promise driver. JavaScript only |

## Synchronous and asynchronous

`glanty/runtime.run` (the synchronous driver) waits until the model call
returns. Node's `fetch` always returns a Promise, which cannot be awaited inside
a synchronous function. So `fetch` runs in a worker thread, the caller blocks
on `Atomics.wait`, and the response comes back through a `SharedArrayBuffer`
(`src/glanty_llm/fetch_worker.mjs`).

No child process is started, so neither the URL nor the headers end up on a
command line. That is why API keys and bot tokens cannot be read from `ps`.

Where a Promise can be awaited without blocking, swap the driver instead.
`glanty/runtime` is a pure state machine, so the loop does not need rewriting.

```gleam
// JavaScript only
async.run_then(
  async.Config(
    model: async.model(endpoint),          // calls the model with fetch
    tools: async.from_sync_each(tools),    // reuses synchronous tools as is
    max_turns: 8,
  ),
  history,
  fn(run) { ... },                         // called once it resolves
)
```

The types in `async` are visible from both targets, but every definition that
touches promises is wrapped in `@target(javascript)`, so the Erlang build still
compiles.

## Failures

| Event | Result |
| --- | --- |
| A tool's JSON Schema is broken | `InvalidToolSchema` (no request is built) |
| The provider returns an `error` object | `ProviderError` |
| Non-2xx without an `error` object | `HttpStatus` |
| Body not in the expected shape | `MalformedResponse` |
| DNS / TLS / timeout | The transport returns `Error` (HTTP 500 is returned as `Ok`) |

`finish_reason` maps `length` / `max_tokens` to `core.OutputTruncated`, and
anything carrying tool calls to `core.ToolUse`. Some gateways send `stop`
together with tool calls, so **the presence of calls wins over
`finish_reason`**. A tool call's `complete` flag is whether its arguments parse
as JSON; if they were cut off, the runtime does not run it.

## Gateway quirks (observed)

Checked against `OPENAI_API_BASE=https://opencode.ai/zen/go/v1` (OpenCode Go).

- The `x-opencode-session` header is required. Pass it with `Endpoint.headers`
  (in `glanty_agent`, `GLANTY_HEADERS="x-opencode-session: <any id>"`).
  Without it you get `provider error: Request is missing x-opencode-session ...`.
- Some models do not speak chat completions. `gpt-6-luna` returns
  `provider error: Model does not support this protocol.`
  `qwen3.8-flash`, `glm-5.3` and `deepseek-v4-flash` are known to work.

Neither is a client bug; both are how the gateway behaves. That is why
`Endpoint.headers` can send arbitrary headers.

## ⛏️ Development

```sh
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```

Only the three `host_*` tests do IO. They target a closed localhost port, so
nothing leaves the machine.
