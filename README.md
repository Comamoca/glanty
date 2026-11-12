# glanty

[Lustre](https://github.com/lustre-labs/lustre) にインスパイアされた AI Agent Framework。
Erlang と JavaScript の両ターゲットで動く。

## パッケージ

```
packages/glanty        ループと公開データ型。依存は gleam_stdlib だけ
packages/glanty_value  JSON 値の木。core が持つ文字列のスキーマを実際のプロトコルへ載せる
packages/glanty_llm    OpenAI 互換 Chat Completions の sans-IO クライアントと transport
packages/glanty_mcp    MCP ツールの sans-IO クライアント。tools のみ
packages/glanty_agent  実際に動くエージェント（glanty_agent.main / gleam run）
packages/glanty_otp    Erlang 向け driver。リクエストごとにプロセスを立てる
```

依存は一方向。

```
glanty_agent ──→ glanty_llm   ──→ glanty
             ├─→ glanty_mcp   ──→ glanty
             ├─→ glanty_value ──→ (gleam_json のみ)
             └─→ glanty_otp   ──→ glanty
```

`glanty` に HTTP も JSON も入らないのはこの向きのおかげで、
`gleam add glanty` が引き込むものは `gleam_stdlib` だけに保たれている。
`glanty_value` も `glanty` を知らない。JSON の木はプロトコルが変われば
もう一度要るので、Chat Completions 側の持ち物にしていない。

`glanty_mcp` が `glanty_llm` の下に来ないのも同じ理由である。MCP は
Chat Completions と上下ではなく並列で、片方だけを使う利用者がいる。

## すぐ動かす

```sh
cd packages/glanty_agent
export OPENAI_API_KEY=...
export OPENAI_API_BASE=https://opencode.ai/zen/go/v1
# .json は Character Card V2 として読まれる（examples/shinozawa-hiro.card.json）
export GLANTY_SYSTEM_PROMPT_FILE=$PWD/../../examples/shinozawa-hiro.card.json
gleam run                                      # 対話エージェント
gleam run -- "1 から 10 まで足して"            # 一度だけ実行

# 同じエージェントを JavaScript ターゲットで。モデル呼び出しは fetch になる
gleam run --target javascript -- "same question"
```

対話履歴は `.glanty/` に保存され、次回起動時に復元される。`/new` で会話を初期化し、
`/exit` で終了する。`list_files`・`read_file`・`write_file`・`run_shell` ツールを備え、
既定モデルは `opencode-go/deepseek-v4.1-flash`。ファイル操作は相対パスで行い、
シェルは起動ユーザーの権限で実行される。

モデルに繋がない実行例（モックモデル、ネットワーク不要）は `packages/glanty` にある。

```sh
cd packages/glanty && gleam run
```

## MCP サーバのツールを使う

`.glanty/mcp.json` を置くと、MCP サーバのツールが組み込みツールと並んで
モデルに渡る。形式は Claude Desktop / Claude Code 互換なので、既にある設定を
そのまま使える。

```json
{
  "mcpServers": {
    "fs":     { "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "."] },
    "github": { "url": "https://example.com/mcp/", "headers": { "Authorization": "Bearer ..." } }
  }
}
```

設定ファイルが無ければ MCP は無効。パスは `GLANTY_MCP_CONFIG` で差し替えられる。

モデルに見えるツール名は `mcp__<server>__<tool>` に前置される。サーバは自由に
名前を付けるので、組み込みの `read_file` と衝突しうるためである。

**サーバが落ちていてもエージェントは起動する。** 到達できなかったサーバは
警告 1 行を出してそのツールだけ外れる。ツール呼び出しの失敗（サーバ断、
タイムアウト、JSON-RPC エラー）はすべてモデルに戻るだけで、ループは止まらない。
`core.Stop` にコンストラクタは増えていない。

stdio サーバは Erlang ターゲットのみ。JavaScript では `url` を使う
（理由は [packages/glanty_mcp](packages/glanty_mcp/README.md) にある）。

## 入出力は型で差し替えられる

エージェントの入出力は `glanty_agent/frontend` の型の裏にある。CLI もその実装の一つで、
Telegram bot は別の実装として同じループを動かす。driver は `glanty_agent/serve` 1 本で、
フロントエンドごとに分岐するのは応答の届け方だけである。

ストリーム出力するかどうかは `Reply` のコンストラクタで分かれる。

| コンストラクタ | 応答の受け取り方 | 処理中の伝え方 |
| --- | --- | --- |
| `Streamed` | `open` / `delta` / `close` で、文字が届くたびに出す | ストリームそれ自体が進捗を表す |
| `Whole` | 完成した 1 通を `send` で受け取る | `status` に `Thinking` / `Working(tool)` / `Settled` が届く |

一般的なメッセージングアプリはストリーム出力ができないため、`Whole` は代わりに `status`
を受け取る。Telegram の実装はこれを `sendChatAction` の「入力中…」に割り当て、モデル
呼び出しとツール実行のたびに送り直す。この表示は数秒で切れるので、1 ターンに 1 回では
足りない。`Whole` は 1 通あたりの文字数上限も `limit` として持ち、driver が長い答えを
その幅に分割する。

型が分かれているので、`Streamed` に答えを二度送ったり、`Whole` に進捗を伝え忘れたりする
コードは書けない。フロントエンドを足すときに実装するのは `receive`・`reply`・`notify` の
3 つで、`receive` は入力の取得ごとに状態（long poll の offset など）を持ち回れる。

## Telegram bot として動かす

```sh
cd packages/glanty_agent
export OPENAI_API_KEY=...
export GLANTY_TELEGRAM_TOKEN=123456:AA...        # BotFather から
export GLANTY_TELEGRAM_ALLOWED_USERS=11111111    # 許可する Telegram user id
gleam run -m glanty_agent/frontend/telegram
```

`GLANTY_TELEGRAM_ALLOWED_USERS` は必須である。このエージェントは起動ユーザーの権限で
`run_shell` を実行でき、bot の username は推測できるので、許可リストなしで公開すると
見つけた相手にシェルを渡すことになる。許可されていない相手の発言には応答せず、読み飛ばす。

入力は webhook ではなく `getUpdates` の long poll で受ける。公開するポートがいらないので、
手元の機械でそのまま動く。会話履歴は chat ごとに `.glanty/` の下へ分かれて保存され、
`/new`・`/help`・`/continue` は CLI と同じに振る舞う。

| 環境変数 | 既定 | 用途 |
| --- | --- | --- |
| `GLANTY_TELEGRAM_TOKEN` | （必須） | BotFather のトークン |
| `GLANTY_TELEGRAM_ALLOWED_USERS` | （必須） | 許可する user id。カンマ区切り |
| `GLANTY_TELEGRAM_POLL_SECONDS` | `25` | `getUpdates` を開いたままにする秒数 |
| `GLANTY_TELEGRAM_API_BASE` | `https://api.telegram.org` | proxy や test 用の差し替え先 |

リクエストの組み立てと応答の読み取りは純粋関数なので、トークンもネットワークもなしに
テストできる。

## driver は差し替えられる

ループは 1 本のまま、実行の仕方だけを選べる。

| driver | ターゲット | モデル呼び出し | 特徴 |
| --- | --- | --- | --- |
| `glanty/runtime.run` | 両方 | 同期（httpc / worker 上の fetch） | 一番小さい。呼び出し側はブロックする |
| `glanty_llm/async.run` | JavaScript | `fetch` | promise で待つ |
| `glanty_otp.start` | Erlang | プロセスごと | deadline、crash 分離、途中で止められる |

Node に同期 HTTP は無いので、同期 driver は worker thread で `fetch` し、
呼び出し側を `Atomics.wait` でブロックして共有メモリ経由で応答を受け取る。
子プロセスを起こさないため、API キーや bot トークンが `ps` に出ない。

## ループの形

ループは**関数値を持たない純粋なステートマシン**で、モデルもツールも自分では呼ばない。
「次に何をしてほしいか」を `Want` として返し、driver がそれを実行して結果を戻す。

```
runtime.begin / model_returned / tool_returned   ← 判断（1 本だけ）
      ↑                              ↓
同期 driver             promise driver          OTP driver
 httpc / worker+fetch      fetch                プロセスごと + deadline
```

停止条件と失敗の切り分けは driver によらない。
JavaScript で `fetch` が使えるのは driver を差し替えているからで、
ループを二重に持っているわけではない。

## ドキュメント

- [docs/agent-loop-v1.org](docs/agent-loop-v1.org) — ループの設計判断の記録
- [docs/tea-core-design.org](docs/tea-core-design.org) — TEA / Effect 版の設計案
- [docs/agent-loop-gaps.org](docs/agent-loop-gaps.org) — ループの不足点の調査記録
- [docs/mcp-client-design.org](docs/mcp-client-design.org) — MCP クライアントの実装方針

## Development

各パッケージで両ターゲットを回す。

```sh
cd packages/<package>
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```

CI は全パッケージ × 2 ターゲットを matrix で回している。

全パッケージの test / lint は `just` でまとめて回せる。

```sh
nix develop -c just test      # 全パッケージ gleam test（Erlang）
nix develop -c just test-js   # 全パッケージ gleam test（JavaScript）
nix develop -c just lint-all  # format --check + glinter
nix develop -c just ci        # test と lint を全部
nix develop -c just one glanty_llm   # 1 パッケージだけ両ターゲット + lint
```
