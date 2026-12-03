# glanty_value

A JSON value tree: the shared piece every protocol adapter needs.

## Why it is a separate package

`glanty/core` knows nothing about JSON and carries a tool's JSON Schema as a
**string**. To put that schema into a real protocol (a Chat Completions request
body, an MCP `inputSchema`) it has to be parsed into a tree and written back
out. Embedding the string as is would escape it as a string literal.

That conversion is not specific to Chat Completions, so it lives here on its
own. It depends only on `gleam_stdlib` and `gleam_json`, and on neither
`glanty` nor `glanty_llm`.

## 🚀 How to use

```
parse(string)  -> Result(Value, string)   JSON string to a tree
to_json(Value) -> json.Json               tree to JSON (no escaping)
to_string(Value) -> string                tree to a JSON string
is_json(string) -> bool                   whether it parses; used to spot truncated tool calls
describe(DecodeError) -> string           a failure on one line
```

## Values

```gleam
pub type Value {
  Text(String)
  Integer(Int)
  Number(Float)
  Boolean(Bool)
  Null
  Array(List(Value))
  Object(List(#(String, Value)))
}
```

`Object` does not preserve key order (it is a Dict internally). JSON objects
are unordered, so this is harmless, but tests should compare values or look up
keys rather than rely on order.

## ⛏️ Development

```sh
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```
