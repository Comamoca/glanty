# glanty

[![Package Version](https://img.shields.io/hexpm/v/glanty)](https://hex.pm/packages/glanty)
[![Hex Docs](https://img.shields.io/badge/hex-docs-ffaff3)](https://glanty.hexdocs.pm/)

Erlang と JavaScript の両ターゲットで動く、最小の AI エージェントループ。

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
        description: "都市の天気を返す",
        parameters: "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}}}",
      ),
      // 引数は生の JSON 文字列。解釈はツール実装の責務。
      run: fn(_arguments) { Ok("sunny") },
    )

  let config =
    runtime.Config(model: my_model, tools: [weather], max_turns: 8)

  let run = runtime.run(config, [core.UserMessage("東京の天気は？")])

  case run.stop {
    core.Completed(answer) -> answer
    core.Truncated(_) -> "出力が途中で切れた"
    core.ModelFailed(reason) -> reason
    core.TurnLimit(_) -> "ターン上限"
  }
}
```

## モジュール

| モジュール | 役割 |
| --- | --- |
| `glanty/core` | 公開データ型だけ。関数を field に持つ型・HTTP・FFI・ループは置かない |
| `glanty/runtime` | 純粋なステートマシン（履歴更新・失敗の切り分け・終了判定）と同期 driver |
| `glanty/runtime/erlang` | Erlang 向け実行アダプタ（トレースと時計の FFI） |
| `glanty/runtime/javascript` | JavaScript 向け実行アダプタ（同上） |
| `glanty` | 動く実行例 |

`ToolDefinition`（モデルへの宣言）は `core` の純粋なデータで、ツールの実装
（`runtime.ToolImpl`）は `runtime` にしか現れない。両者を束ねるのが
`runtime.Tool`。

## ループはモデルを呼ばない

`runtime` の中心は**関数値を持たない純粋なステートマシン**で、「次に何をしてほしいか」
をデータで返す。実際に呼ぶのは driver の仕事。

```gleam
pub type Want {
  WantModel(history: List(Message), tools: List(ToolDefinition))
  WantCalls(calls: List(Dispatch))  // 1 ターン分をまとめて渡す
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

同梱の driver は同期版の `runtime.run` だけ。非同期 driver（`fetch` で回すもの）は
[glanty_llm](../glanty_llm/) の `glanty_llm/async` にある。ループは 1 本のままで、
停止条件も失敗の扱いも driver によらない。

`WantCalls` には「宣言済みかつ引数が完全」な呼び出しだけが入り、未登録ツールや
途中で切れた引数はループ自身が答える。driver が判断を持たないので、どの driver でも
挙動が揃う。

`WantCalls` の呼び出しは互いに依存しないので、順に実行しても同時に実行してもよい。
同期 driver は順に、promise driver（`glanty_llm/async`）と OTP driver（`glanty_otp`）は
同時に実行する。結果は call id と組にして `calls_returned` に返す。返す順は問わない。
履歴にはモデルが並べた順で記録されるので、終わった順に返しても履歴の順は変わらない。
結果が返ってこなかった呼び出しは失敗として記録されるので、どの call にも結果が
1 つずつ付く。

## ループの停止条件

| 事象 | 扱い |
| --- | --- |
| 未登録のツール | 失敗した `ToolResultMessage` としてモデルへ差し戻す（継続） |
| 不正な引数 | 同上（継続） |
| ツールの実行失敗 | 同上（継続） |
| 引数が途中で切れた tool call | 実行せず、失敗として同じ ID で差し戻す（継続） |
| 出力が途中で切れた応答 | `core.Truncated` で停止。tool call は実行しない |
| モデル呼び出しの失敗 | `core.ModelFailed` で停止 |
| 最大ターン数 | `core.TurnLimit` で停止 |

## 実際に LLM へ繋ぐ

このパッケージは `gleam_stdlib` にしか依存せず、HTTP も JSON も持たない。
実 API に繋ぐ sans-IO クライアントは [glanty_llm](../glanty_llm/)、
動くエージェントは [glanty_agent](../glanty_agent/) にある。

```sh
cd ../glanty_agent
export OPENAI_API_KEY=...
gleam run -m agent -- "1から10まで足して"
```

## Development

```sh
gleam run --target erlang        # 実行例
gleam run --target javascript
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```
