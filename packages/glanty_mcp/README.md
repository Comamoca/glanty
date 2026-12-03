# glanty_mcp

A **sans-IO** client for using Model Context Protocol tools. An MCP server's
tools become `runtime.Tool`s, so the loop cannot tell them apart from built-in
tools.

## What sans-IO means here

This package **sends not a single byte**.

```
glanty_mcp.list_tools(id)              -> Call          pure
          ↓ transport (the only IO, in a separate module)
glanty_mcp.tool_specs(server, frame)   -> [ToolSpec]    pure
```

A `Call` holds only `#(id, body)`, so anything that can move bytes can
implement a transport. As a result, the protocol layer (building JSON-RPC
frames, folding results, classifying failures, resolving tool name clashes) is
**tested on both targets without a server**.

| Module | IO | Role |
| --- | --- | --- |
| `glanty_mcp` | no | Codec for JSON-RPC 2.0 and the MCP methods |
| `glanty_mcp/config` | no | Server definition types and config JSON parsing |
| `glanty_mcp/tools` | no | `ToolSpec` → `runtime.Tool` conversion and naming |
| `glanty_mcp/wire` | no | Building HTTP requests; sessions and pulling frames out of SSE |
| `glanty_mcp/client` | no¹ | Connection lifetime: initialize / tools/list / tools/call |
| `glanty_mcp/http` | **yes** | Streamable HTTP. `httpc` on Erlang, `fetch` in a worker on Node |
| `glanty_mcp/stdio` | **yes** | Child process. Erlang only |

¹ `client` only calls a transport and does no IO itself. `Transport` is
`fn(String) -> Result(String, String)`, so a whole conversation can be tested
with no process and no socket.

## Transports

| Transport | Targets | Implementation |
| --- | --- | --- |
| Streamable HTTP | both | `httpc` / `fetch` on a worker thread + `Atomics.wait` |
| stdio | Erlang only | One process owns the port; one frame per line |

HTTP works on both targets because it reuses the problem `glanty_llm/host`
already solved (Node has no synchronous HTTP). The difference is that it **also
returns response headers**, since Streamable HTTP passes the session id in a
header.

stdio is Erlang-only because a port is linked to the VM, so the server cannot
outlive the program, and a single process can own the pipe. Node has neither
(`spawnSync` cannot hold a conversation, and keeping a long-lived child behind
`Atomics.wait` would need a worker that owns the child plus a kill protocol).
This is the same call as `glanty_otp` declaring `target = "erlang"`.

## 🚀 How to use

The tests cover the protocol without a server. Whether a real server answers is
a separate question, so there are manual checks.

```sh
cd packages/glanty_mcp
gleam run -m glanty_mcp/check -- npx -y @modelcontextprotocol/server-filesystem .
gleam run --target javascript -m glanty_mcp/check_http -- http://127.0.0.1:8731/mcp
```

`check` tries both stdio and HTTP (Erlang); `check_http` tries HTTP only, on
either target. If connecting, `tools/list` and a `tools/call` round trip all
succeed, it prints the server and tool names.

## No changes to the core or the loop

MCP tools end up as `core.ToolDefinition` and `core.ToolFailure`. Because
`runtime.Tool` is nothing more than "a declaration plus
`fn(String) -> Result(String, ToolFailure)`", **`glanty` gains not a single
type**.

```gleam
tools.all(specs, invoke)  // -> List(runtime.Tool)
```

## Failures never stop the loop

If a server is down, the agent can still try something else. Every MCP failure
is folded into `core.ToolFailure` and goes back to the model as a failed
`ToolResultMessage`. `core.Stop` gains no constructors.

| Server returns | Tool result |
| --- | --- |
| Text parts only | `Ok`, joined with newlines |
| Non-text parts | Replaced with a description such as `[image: image/png]` |
| `isError: true` | `ToolFailed` (the text is the reason) |
| JSON-RPC error | `ToolFailed("mcp error -32602: ...")` |
| Arguments are not a JSON object | `InvalidArguments`, not sent |

## Tool names

Servers name tools freely, so they clash with built-ins such as `read_file`.
Names are always prefixed.

```
mcp__<server>__<tool>     e.g. mcp__fs__read_file
```

The separator is `__` because it stays within the character set function names
accept, `[A-Za-z0-9_-]` (some providers reject `.`). Characters outside it
become `_`, and if that causes a clash, `_2` is appended. First come, first
served, the same rule `runtime.Config` uses for duplicate tool names.

Servers are **sorted by name** to fix their order. JSON objects are unordered,
and the tree's entry order comes from a Dict, which differs between Erlang and
JavaScript. Order decides who keeps the name on a clash, so both targets must
agree on it.

## Configuration

Compatible with Claude Desktop / Claude Code, so you can point at an existing
config as is.

```json
{
  "mcpServers": {
    "fs":     { "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "."] },
    "github": { "url": "https://example.com/mcp/", "headers": { "Authorization": "Bearer ..." } }
  }
}
```

A missing config or zero servers is not an error. That is how you turn MCP off.

## Scope of v1

Tools only. Resources, prompts, sampling and roots are not spoken. With
sampling the server calls the model, so supporting it would need a reverse
channel outside the loop. That is a question about `Want`, and a separate
design decision.

`tools/list_changed` notifications are ignored. The tool list is fixed at
startup.

## ⛏️ Development

```sh
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```
