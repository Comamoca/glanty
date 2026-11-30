# glanty_llm

OpenAI 互換 Chat Completions の **sans-IO** クライアントと、その transport。
Erlang / JavaScript の両ターゲットで動く。動くエージェントは
[glanty_agent](../glanty_agent/) にある。

## sans-IO とは何をしているか

このパッケージのクライアント部分は **1 バイトも送らない**。

```
glanty_llm.request(endpoint, history, tools) -> HttpRequest   純粋
          ↓ transport（ここだけが IO）
glanty_llm.response(HttpResponse) -> core.ModelOutput          純粋
```

`HttpRequest` / `HttpResponse` は `#(method, url, headers, body)` と
`#(status, body)` を持つだけのレコードで、バイトを運べるものなら何でも実装できる。
おかげでプロトコル層（エンコード、デコード、`finish_reason` の対応付け、
途中で切れた tool call の検出）が**ネットワーク無しで両ターゲットでテストできる**。

| モジュール | IO | 役割 |
| --- | --- | --- |
| `glanty_llm` | しない | リクエスト組み立てとレスポンス解釈 |
| `glanty_value` | しない | JSON 値の木。ツールの JSON Schema を文字列のまま埋めずに済ませる |
| `glanty_llm/host` | **する** | 同期 transport。Erlang は `httpc`、Node は worker 上の `fetch` |
| `glanty_llm/async` | **する** | 非同期 transport（`fetch`）と promise driver。JavaScript のみ |

## 同期と非同期

`glanty/runtime.run`（同期 driver）はモデル呼び出しが返るまで待つ。Node の
`fetch` は必ず Promise を返し、同期関数の中では待てない。そこで worker thread
で `fetch` し、呼び出し側は `Atomics.wait` でブロックして、応答を
`SharedArrayBuffer` 経由で受け取る（`src/glanty_llm/fetch_worker.mjs`）。

子プロセスを起こさないので、URL もヘッダもコマンドラインに乗らない。API キーや
bot トークンが `ps` から読めないのはこのためである。

Promise をブロックせずに待てる場所では、driver 側を差し替えたほうがよい。
`glanty/runtime` は純粋なステートマシンなので、ループは書き換えずに済む。

```gleam
// JavaScript のみ
async.run_then(
  async.Config(
    model: async.model(endpoint),          // fetch でモデルを呼ぶ
    tools: async.from_sync_each(tools),    // 同期ツールをそのまま使う
    max_turns: 8,
  ),
  history,
  fn(run) { ... },                         // 解決したら呼ばれる
)
```

`async` の型は両ターゲットから見えるが、promise に触る定義は
`@target(javascript)` で囲んであるので Erlang ビルドも通る。

## 失敗の扱い

| 事象 | 返り値 |
| --- | --- |
| ツールの JSON Schema が壊れている | `InvalidToolSchema`（リクエストを組み立てない） |
| プロバイダの `error` オブジェクト | `ProviderError` |
| 2xx 以外で `error` も無い | `HttpStatus` |
| 期待した形でない本文 | `MalformedResponse` |
| DNS / TLS / タイムアウト | transport が `Error`（HTTP 500 は `Ok` として返す） |

`finish_reason` は `length` / `max_tokens` を `core.OutputTruncated` に、
tool call を伴うものを `core.ToolUse` に対応させる。`stop` と tool call が同時に
来るゲートウェイがあるので、**呼び出しの有無を `finish_reason` より優先する**。
tool call の `complete` は引数が JSON としてパースできるかで決まり、
切れていれば runtime が実行を止める。

## ゲートウェイ固有の注意（実測）

`OPENAI_API_BASE=https://opencode.ai/zen/go/v1`（OpenCode Go）で確認した。

- `x-opencode-session` ヘッダが必須。`Endpoint.headers` で渡す
  （`glanty_agent` なら `GLANTY_HEADERS="x-opencode-session: <任意の id>"`）。
  無いと `provider error: Request is missing x-opencode-session ...` が返る。
- モデルによっては chat completions を話さない。`gpt-6-luna` は
  `provider error: Model does not support this protocol.` になる。
  `qwen3.8-flash` / `glm-5.3` / `deepseek-v4-flash` は動作確認済み。

どちらもクライアントの欠陥ではなくゲートウェイの仕様なので、`Endpoint.headers` で
任意ヘッダを送れるようにしてある。

## Development

```sh
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```

テストのうち `host_*` の 3 本だけが IO を行う。宛先は閉じた localhost のポートなので
マシンの外には出ない。
