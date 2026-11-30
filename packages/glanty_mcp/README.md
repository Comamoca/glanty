# glanty_mcp

Model Context Protocol のツールを使うための **sans-IO** クライアント。
MCP サーバのツールは `runtime.Tool` になるので、ループから見ると
組み込みツールと区別がつかない。

## sans-IO とは何をしているか

このパッケージは **1 バイトも送らない**。

```
glanty_mcp.list_tools(id)              -> Call          純粋
          ↓ transport（ここだけが IO、別モジュール）
glanty_mcp.tool_specs(server, frame)   -> [ToolSpec]    純粋
```

`Call` は `#(id, body)` を持つだけで、バイトを運べるものなら何でも実装できる。
おかげでプロトコル層（JSON-RPC のフレーム組み立て、結果の畳み込み、
失敗の分類、ツール名の衝突解決）が**サーバ無しで両ターゲットでテストできる**。

| モジュール | IO | 役割 |
| --- | --- | --- |
| `glanty_mcp` | しない | JSON-RPC 2.0 と MCP メソッドの codec |
| `glanty_mcp/config` | しない | サーバ定義の型と設定 JSON のパース |
| `glanty_mcp/tools` | しない | `ToolSpec` → `runtime.Tool` の変換と命名 |
| `glanty_mcp/wire` | しない | HTTP の組み立て。セッションと SSE からのフレーム取り出し |
| `glanty_mcp/client` | しない¹ | 接続の寿命。initialize / tools/list / tools/call |
| `glanty_mcp/http` | **する** | Streamable HTTP。Erlang は `httpc`、Node は worker 上の `fetch` |
| `glanty_mcp/stdio` | **する** | 子プロセス。Erlang のみ |

¹ `client` 自身は transport を呼ぶだけで、IO は持たない。`Transport` は
`fn(String) -> Result(String, String)` なので、会話全体をプロセスも
ソケットもなしにテストできる。

## transport

| transport | ターゲット | 実装 |
| --- | --- | --- |
| Streamable HTTP | 両方 | `httpc` / worker thread 上の `fetch` + `Atomics.wait` |
| stdio | Erlang のみ | ポートを 1 プロセスが所有し、1 行 1 フレーム |

HTTP が両ターゲットで動くのは `glanty_llm/host` が解いた問題
（Node に同期 HTTP がない）をそのまま使えるから。既存と違うのは
**応答ヘッダも返す**点で、Streamable HTTP はセッション id をヘッダで渡す。

stdio が Erlang 限定なのは、ポートが VM にリンクされていてサーバが
プログラムより長生きできないこと、1 プロセスがパイプを所有できることによる。
Node には両方ない（`spawnSync` は対話できず、長命な子を `Atomics.wait` の
裏に置くと「子プロセスを所有する worker」と kill のプロトコルが必要になる）。
`glanty_otp` が `target = "erlang"` を宣言しているのと同じ判断である。

## 動作確認

テストはサーバなしでプロトコルを覆う。実サーバが答えるかは別なので、
手で走らせる確認を用意してある。

```sh
cd packages/glanty_mcp
gleam run -m glanty_mcp/check -- npx -y @modelcontextprotocol/server-filesystem .
gleam run --target javascript -m glanty_mcp/check_http -- http://127.0.0.1:8731/mcp
```

`check` は stdio と HTTP の両方（Erlang）、`check_http` は HTTP だけを
両ターゲットで試す。接続・`tools/list`・`tools/call` の往復が通れば、
サーバ名とツール名が表示される。

## core にもループにも触らない

MCP のツールは最終的に `core.ToolDefinition` と `core.ToolFailure` に落ちる。
`runtime.Tool` が「宣言 + `fn(String) -> Result(String, ToolFailure)`」でしか
ないおかげで、**`glanty` には型が 1 つも増えない**。

```gleam
tools.all(specs, invoke)  // -> List(runtime.Tool)
```

## 失敗はループを止めない

サーバが落ちていてもエージェントは別の手段を試せる。MCP のあらゆる失敗は
`core.ToolFailure` に畳まれ、失敗した `ToolResultMessage` としてモデルに戻る。
`core.Stop` にコンストラクタは増えない。

| サーバの返し | ツールの結果 |
| --- | --- |
| text パートのみ | `Ok`、改行で連結 |
| text 以外のパート | `[image: image/png]` のような説明に置換 |
| `isError: true` | `ToolFailed`（テキストが理由） |
| JSON-RPC error | `ToolFailed("mcp error -32602: ...")` |
| 引数が JSON オブジェクトでない | `InvalidArguments`、送信せず |

## ツール名

サーバは自由に名前を付けるので、組み込みの `read_file` と衝突する。
必ず前置する。

```
mcp__<server>__<tool>     例: mcp__fs__read_file
```

区切りが `__` なのは、function name が受ける文字集合 `[A-Za-z0-9_-]` に
収まるから（`.` を受け付けないプロバイダがある）。範囲外の文字は `_` になり、
それで衝突したら `_2` を付ける。先着優先で、`runtime.Config` が同名ツールを
解決する規則と同じ。

サーバの順序は**名前順にソートして確定させている**。JSON オブジェクトは
順序を持たず、木のエントリ順は Dict 由来で Erlang と JavaScript で違う。
順序は衝突時にどちらが名前を保つかを決めるので、両ターゲットが同意できる
ものでなければならない。

## 設定

Claude Desktop / Claude Code 互換。既にある設定をそのまま指せる。

```json
{
  "mcpServers": {
    "fs":     { "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "."] },
    "github": { "url": "https://example.com/mcp/", "headers": { "Authorization": "Bearer ..." } }
  }
}
```

設定が無い・サーバが 0 個はエラーではない。それが MCP を切る方法である。

## v1 のスコープ

tools のみ。resources・prompts・sampling・roots は話さない。
sampling はサーバ側からモデルを呼ばれるので、入れるならループの外に
逆向きの口が要る。これは `Want` の話になるので独立した設計判断。

`tools/list_changed` 通知は無視する。一覧は起動時に固定。

## Development

```sh
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```
