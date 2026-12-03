# glanty_otp

An Erlang driver that runs the `glanty` loop **with a process per request**.

## 🚀 How to use

To run any Gleam function in the background, use `glanty_otp/task`.

```gleam
import glanty_otp/task

let work = task.spawn(fn() { 40 + 2 })
// do other work meanwhile
let result = task.await(work, timeout: 30_000)
```

`spawn` returns a `Task(a)` right away, and `await` returns
`Result(a, TaskError)`. `poll` checks for completion without waiting, and
`cancel` stops the running BEAM process. Only the process that called `spawn`
can receive the result, and only once. If `await` times out, the task is
stopped too. Side effects that already happened, such as file writes or
external commands, are not undone. Tasks end when the VM exits.

The driver that runs a whole agent in processes looks like this.

```gleam
let config = glanty_otp.from_sync(sync_config, deadline: 60_000)

// start and wait
let assert Ok(run) = glanty_otp.run(config, history, timeout: 120_000)

// or keep it running while doing something else
let handle = glanty_otp.start(config, history)
// ... and stop it midway if needed
glanty_otp.cancel(handle)
let outcome = glanty_otp.await(handle, timeout: 120_000)
```

`glanty/runtime` is a pure state machine, so this is not a second loop but **a
second way of running the same one**. Stop conditions and failure triage are
shared with the synchronous driver.

## How it differs from the synchronous driver

| | `glanty/runtime.run` | `glanty_otp` |
| --- | --- | --- |
| Model/tool hangs | Hangs with it | Cut off at the deadline and treated as a failure |
| Tool panics | The whole run crashes | Sent back to the model as a failed tool result |
| Can it be stopped from outside | No | `cancel` (the loop owns its own process) |
| Caller | Blocks | `start` returns immediately |

Failures go where the loop's table says.

- Tool crash / deadline → sent back to the model as `core.ToolFailed` (the run continues)
- Model crash / deadline → stops with `core.ModelFailed` (the loop cannot fix it)

## Design notes

- **`spawn_unlinked` + monitor.** `process.spawn` links, so a worker crash
  would kill the driver. The monitor's `Down` message is turned into an `Error`.
- **The deadline stops the process, not the request.** Killing a worker does
  not stop an HTTP request httpc already sent (the socket lives until httpc's
  own timeout). So set both the transport's `timeout` / `connect_timeout` and
  this deadline. Full cancellation would mean switching to asynchronous httpc
  (`{sync, false}` + `httpc:cancel_request/1`), and even then a reply arriving
  is not ruled out.
- Each worker gets a fresh `Subject`, so a reply that arrives after a cutoff
  never mixes into the next request. Undelivered messages stay in the run
  process's mailbox, but that process ends with the run and takes them along.
- **A turn's tool calls run concurrently.** The state machine hands over a
  whole turn in `WantCalls`, so the driver starts them all before waiting.
  Delegated child agents work the same way. The deadline is shared by every
  call in the turn and counts from when they start, so a turn takes as long as
  its slowest call, not the sum. Results go back paired with call ids and are
  recorded in the order the model listed them.
- Because calls run concurrently, several calls writing the same file in one
  turn can race. The driver has nothing to protect tools that need ordering.
- No supervisor. An agent that runs once does not need a restart strategy.

## Dependencies

Only `glanty`. It knows neither LLMs nor HTTP, so the caller passes the model
function (e.g. `glanty_llm/host.model`).

The package declares `target = "erlang"`, so it needs no `@target`
annotations. A package that targets both would compile this one for its
JavaScript build too, so the agent does not depend on it.

## ⛏️ Development

```sh
gleam test
gleam format --check src test
```

The tests use no network. The crash tests make the Erlang runtime print crash
reports to stderr, but the tests pass.
