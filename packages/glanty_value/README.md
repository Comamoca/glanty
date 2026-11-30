# glanty_value

JSON の値の木。どのプロトコル adapter でも要る共有部品。

## なぜ分かれているか

`glanty/core` は JSON を知らず、ツールの JSON Schema は**文字列**で運ぶ。
それを実際のプロトコル（Chat Completions のリクエストボディ、MCP の
`inputSchema`）に載せるには、一度パースして木にし、木から戻す必要がある。
文字列をそのまま埋めるとリテラルとしてエスケープされてしまう。

この変換は Chat Completions 固有ではないので、ここに隔離している。
依存は `gleam_stdlib` と `gleam_json` だけ。`glanty` にも
`glanty_llm` にも依存しない。

```
parse(string)  -> Result(Value, string)   JSON 文字列を木へ
to_json(Value) -> json.Json               木を JSON へ（エスケープしない）
to_string(Value) -> string                木を JSON 文字列へ
is_json(string) -> bool                   有無。途中で切れた tool call の判定に
describe(DecodeError) -> string           失敗を 1 行に
```

## 値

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

`Object` のキー順は保たれない（内部が Dict なので）。JSON のオブジェクトは
順序を持たないので害はないが、テストでは値の比較かキー検索で読むこと。

## Development

```sh
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```
