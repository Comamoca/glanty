# glanty_agent

実際に LLM を呼んで動くエージェント。ループは [glanty](../glanty/)、
プロトコルと transport は [glanty_llm](../glanty_llm/)、
このパッケージはそれらを 1 つのプログラムに組み立てる。

```sh
export OPENAI_API_KEY=...             # 必須
export OPENAI_API_BASE=https://opencode.ai/zen/go/v1 # default
export OPENAI_MODEL=opencode-go/deepseek-v4.1-flash # default
export GLANTY_AGENT_NAME=my-agent
export GLANTY_SYSTEM_PROMPT_FILE_MY_AGENT=./system_prompt.md

gleam run                                   # 対話を開始
gleam run -- "1 から 10 まで足して"         # 1 回だけ実行
gleam run --target javascript -- "same question"
```

対話では履歴を `.glanty/data/conversations/main.json` に保存し、次回起動時に復元する。
履歴がコンテキストの上限に近づくと、古いターンを要約してからモデルに渡す。
新しいターンはそのまま残し、保存済みの完全な会話は削除しない。要約と残す位置を
同じ JSON に追記する。以前の JSON 配列形式の履歴も読み込める。
要約は通常のモデルをツールなしで呼び出して作成する。要約に失敗した場合は
その質問の実行を止め、履歴を維持する。
LLM の応答本文は到着した分から CLI に表示する。ツール呼び出しの引数は
ストリーム全体を受け取ってから組み立て、従来のループで実行する。
`/new` で会話を初期化し、`/help` でコマンドを表示、`/exit` で終了する。
モデル呼び出し回数の上限に達した場合は、`/continue` で新しい質問を追加せずに
未完了のツールターンから再開できる。
履歴ストアは `HistoryStore` 型で抽象化しており、現在は Storail を使う。
起動時には保存済み会話にも選択したシステムプロンプトを適用する。
`glanty_agent/system_prompt` の `SystemPromptSource` を `run_cli_with` に渡すことで、
文字列・ファイル・環境変数に限らず、任意の関数や外部ストアからプロンプトを取得できる。
標準の環境変数ソースは、エージェントの名前（identity）で分岐する。
identity は次の順に決まる。`GLANTY_AGENT_NAME`（明示）、Telegram bot の username
（起動時に取得、`@` なし）、room のエージェント自身の名前、なし。
Room では各エージェントが自分の名前だけを identity とし、プロセス全体の
`GLANTY_AGENT_NAME` は見ない。`GLANTY_AGENT_<n>_PROMPT_FILE` は従来どおり最優先。

identity があるエージェントは、次の順に探し、最初に見つかったものを使う。

1. `GLANTY_SYSTEM_PROMPT_<NAME>`（`<NAME>` は名前を大文字にし英数字以外を `_` に置換したもの）
2. `GLANTY_SYSTEM_PROMPT_FILE_<NAME>`（UTF-8 ファイル）
3. identity ファイル `<GLANTY_HISTORY_DIR>/agents/<name>/system_prompt.md`

名前はファイルパスの 1 区間として検査し、使える文字は `[A-Za-z0-9_-]` だけ
（パスでは小文字にする）。`/`、`..`、`.` などを含む名前は起動時に拒否する。
`a-b` と `a_b` は文字を保ったまま別のパスになり、同じ鍵にはならない
（環境変数側の `<NAME>` は従来どおり同じになる）。
同じホストの同じ `GLANTY_HISTORY_DIR` を複数のエージェントが共有しても、
各エージェントは自分の名前のディレクトリしか読まない。

ここで選ばれるのはペルソナ（口調と設定）だけで、モデルに渡す system メッセージは
常に `settings.operating_contract`（作業の規則）を先頭に置き、その後ろにペルソナを続けたもの
（`settings.with_contract`）になる。ペルソナ用のファイルや変数を使っても規則は失われない。
ペルソナを何も指定しない場合は `settings.default_persona` が使われる。

identity ファイルは先頭に次のヘッダを置く。

```
---
agent: my-agent
---
ここからシステムプロンプト本文
```

`agent:` は identity と一致しなければならない（大文字小文字は区別しない）。
ヘッダが無い、または名前が違う場合は、両方の名前とパスを示して起動に失敗し、
別のプロンプトには戻らない。ヘッダはモデルに送るプロンプトから取り除く。
ログの sha256 とバイト数は、ヘッダを取り除いた後の本文についての値である。

どれも見つからないとき、名前が `GLANTY_AGENT_NAME` で明示されていれば起動に失敗する
（組み込みプロンプトには戻らない）。名前が自動で決まっただけ（bot の username や
room の名前）なら組み込みプロンプトを使い、
`system prompt: source=builtin (no agent file at <path>) sha256=... N bytes` を出す。
接尾辞なしの `GLANTY_SYSTEM_PROMPT` / `GLANTY_SYSTEM_PROMPT_FILE` は、
プロセス全体で共有され別のエージェントのものかもしれないため、identity がある場合は無視し、
警告を出す。identity が無いときだけ従来どおり、接尾辞なしの 2 変数、組み込みの順に解決する。
起動時に `system prompt: source=file:/path sha256=... N bytes` を 1 行出力する
（`source` は `env:<変数名>`、`file:<パス>`、`builtin` のいずれか）。
履歴にはこの出所を記録しない（`Session` に載せる自然な場所が無いため）。

制限。`run_shell` は現在の作業ディレクトリで動く。`GLANTY_HISTORY_DIR` の既定
`.glanty` は作業ディレクトリの中にあるため、既定のままではモデルが
`agents/` 以下のプロンプトを読み書きできる。同じユーザーのシェルから読めることは
防げず、ここではサンドボックスを作らない。隔離したい場合は
`GLANTY_HISTORY_DIR` を作業ディレクトリの外に置き、systemd 側で分離する。
システムプロンプトやツールの説明には、このファイルのパスを載せない。

モデルの既定値は `opencode-go/deepseek-v4.1-flash`。OpenCode Go API には
`deepseek-v4.1-flash` として送信し、`x-opencode-session` は未指定なら自動で付ける。

会話が一度でも要約されると、そのターンから `search_history` も利用できる。
要約で文脈から外れた古いメッセージ（最新の `first_kept_index` より前）を、
語を AND で指定して大文字小文字を区別せず検索し、新しい順にメッセージ番号付きで返す。
文脈内のメッセージは検索対象外で、まだ要約されていない会話にはこのツールを渡さない。

エージェントは `list_files`、`read_file`、`write_file`、`run_shell` を利用できる。
Erlang 版では `start_background_task`、`get_background_task`、
`cancel_background_task` も利用できる。たとえば
`start_background_task` に
`{"tool":"run_shell","arguments":{"command":"printf hello"}}` を渡すと
`job_id` が返る。その ID を `get_background_task` の `{"job_id":"..."}` に渡すと、
実行中の状態か完了結果が返る。完了結果は一度受け取ると削除される。
対象は通常の6ツールで、バックグラウンドツール自体は起動対象にできない。
BEAM ジョブは `/new` と CLI 終了時に停止し、プロセスを再起動しても復元されない。
停止前に発生したファイル変更や外部コマンドの副作用は取り消されない。
ファイルツールは起動したディレクトリからの相対パスを受け取り、`..` を拒否する。
シェルコマンドはそのディレクトリで実行され、30 秒・64 KiB の上限がある。
コマンドはこのプロセスを起動したユーザーと同じ権限で動く。
`write_file` の本文の引数は `content`。以前の名前 `contents` も受け付ける。

`run_shell` のコマンドには、実行ごとの作業用ディレクトリが環境変数
`GLANTY_SCRATCH` と `TMPDIR` で渡る。場所は作業ディレクトリの
`.glanty/scratch/<ミリ秒時刻>-<乱数>/` で、最初のコマンドが作る。
同じ作業ディレクトリで定期実行と会話が同時に動いても、`/tmp/g.txt` のような
固定パスの一時ファイルを互いに上書きしないためである。単位は次のとおり。

- CLI の 1 回の起動、定期実行（タスク）1 回: プロセスごとに 1 つ
- Telegram bot: ターンごとに 1 つ（`tools.refreshed` が毎ターン `run_shell` を差し替える）
- 上記以外で同じツール集合を使い回す場合（room など）: ツール集合ごとに 1 つ。
  ターンごとに分けたいときは `tools.with_fresh_scratch` を毎ターン呼ぶ

コマンドが終わるとき、作業用ディレクトリが空なら消す（使わなかった実行は何も残さない）。
中身があるものや、コマンドが強制終了されて残ったものは、作られてから 3 日を過ぎたら
次に作業用ディレクトリを決めるときに消す。
パスはコマンド開始時の `$PWD` から組み立てるので、`GLANTY_SHELL_WRAPPER` で
別の場所にマウントされていても、その中の作業ディレクトリを指す。
システムプロンプトの共通部（`settings.operating_contract`）は、一時ファイルを
ここに置くこと、残したいデータは作業用ディレクトリにも共有の一時ディレクトリにも
置かないことをモデルに指示する。

## ターゲットで変わるのは transport だけ

| ターゲット | モデル呼び出し | driver |
| --- | --- | --- |
| Erlang | `httpc`（同期） | `glanty/runtime.run`、バックグラウンドツールあり |
| JavaScript | `fetch`（非同期） | `glanty_llm/async.run` |

ループは同じステートマシンなので、停止条件・失敗の差し戻し・tool call の ID 対応は
どちらでも同じ。JavaScript 側は `main` が先に return し、node は fetch が解決するまで
生きている。

## モジュール

| モジュール | 役割 |
| --- | --- |
| `glanty_agent` | 組み立て、CLI、対話ループ |
| `glanty_agent/history` | `HistoryStore` 抽象型と Storail 実装 |
| `glanty_agent/compaction` | 純粋なトークン数推定、ターン境界の選択、コンテキスト投影 |
| `glanty_agent/system_prompt` | `SystemPromptSource` 抽象型と文字列・ファイル・環境変数実装 |
| `glanty_agent/settings` | 環境変数の読み取り。パースは純粋関数に分けてテストしてある |
| `glanty_agent/task` | 無人実行（`GLANTY_TASK`）。回答だけを stdout、終了コード、Telegram 通知 |
| `glanty_agent/tools` | 計算、ファイル操作、シェル実行ツール |
| `glanty_agent/background` | Erlang 専用バックグラウンドツール |
| `glanty_agent/workspace` | ワークスペース操作とコマンド実行 |
| `glanty_agent/report` | 実行結果の行への整形 |
| `glanty_agent/describe` | `--describe`: バージョン、ツール一覧、任意ツール群が off の理由 |
| `glanty_agent.main` | `gleam run` の入口。transport を選ぶだけ |

ツールはモデルが作った生の JSON 文字列を自分で解釈する（`glanty/core` は JSON を
解釈しない）。引数が悪ければ `invalid arguments: ...` がモデルへ差し戻され、
モデルが直してやり直す。

## 自己診断（`--describe`）

```sh
gleam run -- --describe        # 設定を読むだけ。MCP サーバーには接続しない
gleam run -- --describe --mcp  # MCP サーバーにも接続して、応答するか確かめる
```

バージョン（Erlang では `.app` の vsn と、glanty の全 `.beam` の MD5 から作る
build 識別子）、モデルに見せるツール名、任意のツール群（status snapshot、
nitter、spotify、spotify playback、gws、nature remo、MCP サーバーごと）が
on か off か、off ならその理由（環境変数が未設定、`connectors.json` の項目が
ない、`gws` が PATH にない、MCP サーバーに届かないなど）、読んだ設定ファイル
と環境変数（値は出さない）を表示する。副作用はない。`token_command` は実行
せず、`gws` の確認は `command -v` だけである。Erlang ターゲット専用。

`connectors.json` の誤りは起動時の警告にも出る（`connectors config <path>: ...`）。
ファイルが読み込めない場合、`GLANTY_CONNECTORS_CONFIG` が指すファイルが無い
場合、認証情報の環境変数が未設定で群が切られた場合がこれに当たる。起動は止め
ない。よくある誤り:

- `sources` は省略してよい（`{"gws": true}` だけでも読み込める）。
- `gws` は source ではない。`{"type": "gws"}` ではなく、最上位に `"gws": true`
  を書き、`gws` コマンドを PATH に置く。
- Spotify は `spotify` 節（`client_id_env` などで変数名を指定）と、その変数
  （例: `SPOTIFY_CLIENT_ID` / `SPOTIFY_CLIENT_SECRET` / `SPOTIFY_REFRESH_TOKEN`）
  の両方が要る。再生操作にはさらに `control` が要る。
- Nature Remo のツールは `remo` source に `control` 節があるときだけ出る。

ツールが全部揃うのは Telegram フロントエンドと `glanty_agent.run` で、端末の
対話と `GLANTY_TASK` の実行は組み込みツールだけを使う。

## 環境変数

| 変数 | 既定 | 意味 |
| --- | --- | --- |
| `OPENAI_API_KEY` / `GLANTY_API_KEY` | — | 必須 |
| `OPENAI_API_BASE` / `GLANTY_BASE_URL` | OpenCode Go endpoint | API のルート |
| `OPENAI_MODEL` / `GLANTY_MODEL` | `opencode-go/deepseek-v4.1-flash` | モデル名 |
| `GLANTY_HEADERS` | — | `"name: value; other: value"` 追加ヘッダ |
| `GLANTY_PROVIDERS_CONFIG` | — | プロバイダー一覧の JSON。設定すると上の 3 つ（キー・ルート・ヘッダ）の代わりになる。モデルは先頭のプロバイダーを置き換える。下の「プロバイダーと予備」を参照 |
| `GLANTY_MAX_TURNS` | 64 | 1 回の実行で許すモデル呼び出し回数の上限 |
| `GLANTY_SUB_MAX_TURNS` | 16 | 委譲先エージェント（researcher / scribe）それぞれのモデル呼び出し回数の上限 |
| `GLANTY_MAX_TOKENS` | 8192 | 1 応答の上限。`length` で打ち切られる場合は引き上げる |
| `GLANTY_PROMPT` | — | 対話を使わないときの質問 |
| `GLANTY_TASK` ほか | — | 無人実行。下の「定期実行（タスク）」を参照 |
| `GLANTY_AGENT_NAME` | — | エージェント名。未設定なら bot の username など。identity ファイルは `<GLANTY_HISTORY_DIR>/agents/<name>/system_prompt.md` |
| `GLANTY_SYSTEM_PROMPT_<NAME>` | — | identity のあるエージェントのシステムプロンプト（identity ファイルより優先） |
| `GLANTY_SYSTEM_PROMPT_FILE_<NAME>` | — | 同、UTF-8 ファイル |
| `GLANTY_SYSTEM_PROMPT` | built-in prompt | identity が無いときだけ有効。あれば無視して警告 |
| `GLANTY_SYSTEM_PROMPT_FILE` | — | 同、UTF-8 ファイル（identity が無いときだけ有効） |
| `GLANTY_TRACE` | — | 全呼び出しをトレース（同期 driver のみ） |
| `GLANTY_HISTORY_DIR` | `.glanty` | Storail の保存先 |
| `GLANTY_CONTEXT_WINDOW` | 128000 | 要約判定に使うモデルのコンテキスト長 |
| `GLANTY_COMPACTION_RESERVE_TOKENS` | 16384 | 次の応答用に確保する量 |
| `GLANTY_COMPACTION_KEEP_RECENT_TOKENS` | 20000 | 要約せず残す最近の履歴の目安 |
| `GLANTY_SCRATCH` / `TMPDIR` | — | 読まない。`run_shell` がコマンドに渡す実行ごとの作業用ディレクトリ（上を参照） |
| `GLANTY_WATCH_BRIEF` | — | watch で起きた実行に毎回足す指示のファイル。作業ディレクトリの `.glanty/watch-brief.md` があれば、その後ろに「食い違えばこちらが優先」として足す |

watch の指示は 2 つを合わせる。`GLANTY_WATCH_BRIEF` は運用者の指示で、Nix で
配るとエージェントからは書き換えられない。作業ディレクトリの
`.glanty/watch-brief.md` はエージェントが直せる。後者は前者を置き換えず後ろに足す。
置き換えにすると、作業ディレクトリ側の誤った編集で運用者の禁止事項まで消えるため。
食い違ったときは後者が優先とモデルに伝え、指示を直したければこのファイルを
編集するよう添える。どちらも毎回読み直す。

### メトリクスとイベント（`glanty_agent/telemetry`）

| 変数 | 既定 | 意味 |
| --- | --- | --- |
| `GLANTY_METRICS_ADDR` | — | Telegram フロントエンドが `host:port`（`:port` は全インターフェース）で `/metrics` を開く。Erlang のみ |
| `GLANTY_EVENTS` | 自動 | `1` / `0` でイベントの出力を強制する。未設定なら、stderr が journal のとき（systemd が渡す `JOURNAL_STREAM` が stderr の device:inode と一致するとき）だけ出す |

`/metrics` は Prometheus のテキスト形式で、BEAM の組み込みメトリクス
（`erlang_vm_memory_bytes{kind}`、プロセス数、run queue、GC、メモリの多いプロセス上位 5 件）と
glanty のカウンタを返す。カウンタは `glanty_turns_total{stop,origin}`、
`glanty_model_calls_total{result}`、`glanty_tool_calls_total{tool,result}`、
`glanty_history_reads_total{from=file|cache}` と、所要時間の `*_seconds_sum` / `*_seconds_count`
（`glanty_turn`、`glanty_model_call`、`glanty_tool_call`、`glanty_history_load`）。
カウンタはプロセス内の ETS にあり、再起動で 0 に戻る。

イベントは stderr に 1 行 1 JSON で出る。`glanty_event` が種類、`ts` が壁時計のミリ秒。

| `glanty_event` | 主なフィールド |
| --- | --- |
| `turn_finished` | `conversation` `label` `origin` `stop`（`completed` / `answered_nothing` / `model_failed` / `truncated` / `turn_limit`）`ms` `model_calls` `context_messages` `tool_calls` `tool_failures` `tools` |
| `tool_failed` | `conversation` `label` `tool` `ms` `reason` |
| `model_failed` | `conversation` `label` `ms` `reason` |
| `task_finished` | `task` `outcome`（`answered` / `failed` / `nothing_to_report`）`answer` / `reason` |
| `task_run_stats` | タスクサーバーで動いた1回の実行のコスト。`task` `status` `abandoned`（クライアントが切れて打ち切った）`wall_ms`、実行に属するプロセスの合計メモリのピーク `peak_memory_bytes`、`reductions`、`processes`。プロセスを 100ms ごとに観測した値なので、reductions は下限で、100ms より短い実行は 0 になる。実行が起動したコマンド（別の OS プロセス）は含まない |
| `vm_stats` | `GLANTY_STATS_INTERVAL` 秒（既定 60）ごとの VM の状態。プロセス数、`erlang:memory` の内訳、カーネルから見た `rss_bytes`、run queue、メールボックスの最長、メモリ上位5プロセスの `top_processes`（`process` `memory_bytes` `queue` `reductions`）。keeper は `keeper <会話>`（タスクは `keeper task <名前>`）と表示される |

定期実行は数秒で終わり scrape できないので、その記録は `task_finished` などのイベントで残る。
systemd で動かすなら journal に入るので、fluent-bit などで読んでログ基盤（VictoriaLogs など）に送ればよい。

### 会話の長さについて

現在の最小実装では新しい質問の直前に判定し、ユーザーターンの境界でのみ分割する。
1 ターンだけで上限を超えた場合の分割や、プロバイダーの overflow エラーからの
自動再試行はまだ行わない。トークン数は概算なので、実際のモデルに合わせて
`GLANTY_CONTEXT_WINDOW` を設定すること。

ゲートウェイ固有の注意（OpenCode Go の `x-opencode-session` など）は
[glanty_llm の README](../glanty_llm/README.md) にまとめてある。

## 定期実行（タスク）

無人で走らせるときは `GLANTY_TASK=<名前>` を付けて起動する。タイマーや cron が
起動する前提で、対話の一発実行（`GLANTY_PROMPT` だけ）とは次の点が違う。

- stdout には最終回答だけを出す。`> 質問` の echo も `agent> ` も出さない。
  システムプロンプトの出所の 1 行や警告、失敗の理由は stderr に出る
  （systemd では stdout と stderr のどちらも journald に残る）
- 終了コードで成否が分かる。`0` 成功、`1` 実行の失敗（モデルのエラー、ターン上限、
  出力の打ち切り、回答が空）、`2` 起動できない設定（プロンプトなし、API キーなしなど）
- 会話は `main` に触れない。既定ではタスク名の会話に保存し、`GLANTY_EPHEMERAL=1`
  なら何も読まず何も保存しない
- Telegram に結果や失敗を通知できる（`GLANTY_NOTIFY`）

| 変数 | 既定 | 意味 |
| --- | --- | --- |
| `GLANTY_TASK` | — | タスク名。設定するとタスクモード |
| `GLANTY_EPHEMERAL` | — | `1` で履歴を持たない。それ以外はタスク名の会話に残す |
| `GLANTY_NOTIFY` | `off` | `failure`（失敗だけ）、`result`（成功した回答だけ）、`always`（両方）。未知の値は `off` |
| `GLANTY_NOTIFY_CHAT` | 許可ユーザーの先頭 | 通知先の chat id |

通知は `GLANTY_TELEGRAM_TOKEN` と `GLANTY_TELEGRAM_ALLOWED_USERS` をそのまま使う
（Telegram フロントエンドと同じ設定）。送れなくても stderr に書くだけで、終了コードは
変えない。実装は `glanty_agent/task`。

```sh
GLANTY_TASK=morning GLANTY_EPHEMERAL=1 GLANTY_NOTIFY=always \
  GLANTY_PROMPT="今日の予定を要約して" glanty-agent
echo $?
```

### 常駐プロセスの supervisor ツリー

`glanty-telegram`（`glanty_agent/bot`）は、次の supervisor ツリーを起動する（gleam_otp）。

```
glanty (one_for_one、60 秒に 5 回まで再起動)
 ├─ telemetry       /metrics と vm_stats の定期出力
 ├─ task server     (one_for_all、60 秒に 5 回まで)
 │   ├─ keepers     タスクの会話の keeper。必要になったときに起動し、落ちても再起動しない
 │   └─ listener    ランチャーが実行を渡してくるソケット
 └─ bot             Telegram の serving loop
```

- bot は、落ちたときも、main から戻ったとき（設定の誤り、入力の失敗が続いたとき）も再起動する。
- ターン、ツール、Telegram の会話の keeper は bot にリンクしていて、supervisor の下には置かない。
  ターンは1回限りの仕事で、再起動するとその仕事を二重に行うことになるため。
- タスクサーバーの受付と keeper はまとめて再起動する。keeper を探す表は受付が持っているので、
  受付だけを再起動すると、同じ会話に2つ目の keeper ができてしまうため。
  受付が待ち受けに失敗しても、ツリーは止めない。その場合タスクは従来どおり自分で VM を起動する。
- 上位の supervisor が再起動の上限を超えるとツリーが止まり、VM は終了コード 1 で終わる。
  あとは systemd が再起動する。
- Telegram の受信位置（offset）はメモリにしかない。そのため、あるメッセージで bot が落ちると、
  再起動後に同じメッセージを再び受け取る。これはツリーを入れる前（systemd で再起動していたとき）と同じ。

### 常駐 VM で動かす（タスクサーバー）

`glanty-telegram`（`glanty_agent/bot`）は、Telegram の bot と同じ VM でタスクサーバーも
起動する。nix の `glanty-agent` ランチャーは、`GLANTY_TASK` が立っていて（watch は除く）
引数がなく、サーバーのソケットがあれば、実行をそのサーバーに渡す。渡せなかったとき
（終了コード 75）は、従来どおり自分で VM を起動する。いずれの場合も、stdout、stderr、
終了コード、通知、systemd のタイムアウトの扱いは変わらない。

タスクの会話の keeper は実行をまたいで残るので、2 回目以降は履歴をディスクから読み直さない。
クライアントの接続が切れると、その実行のプロセスと、実行が起動したコマンドが止まる。

| 変数 | 既定 | 意味 |
| --- | --- | --- |
| `GLANTY_TASK_SERVER` | on | `0` でサーバーを起動しない |
| `GLANTY_TASK_SOCKET` | `$XDG_RUNTIME_DIR/glanty-tasks.sock`（なければ `/run/user/<uid>/…`） | ソケットの場所。サーバーとランチャーで同じ値にする |
| `GLANTY_TASK_MAX_PARALLEL` | 4 | 同時に動かすタスクの数。bot の `GLANTY_MAX_PARALLEL` とは別 |

設定、システムプロンプト、タスクの変数、通知は、依頼に載ったクライアントの環境から読む。
VM 自身の環境から直接読む変数（`GLANTY_SHELL_WRAPPER`、`GLANTY_WATCH*`、
`GLANTY_PROVIDERS_CONFIG`、`HOME`、`XDG_CONFIG_HOME`、`XDG_DATA_HOME`）と作業ディレクトリが
クライアントと違えば、サーバーは依頼を断り、ランチャーが自分で実行する。スケジュールを
登録するツールは `GLANTY_AGENT_BIN`、`GLANTY_SCHEDULE_ENV_FILE`、`PATH` を VM から読むので、
サーバーで動いたタスクは bot と同じやり方でスケジュールを登録する。

### NixOS モジュール

flake の `nixosModules.glanty-tasks` が、タスクごとに oneshot の service と timer を作る。

```nix
{
  imports = [ glanty.nixosModules.glanty-tasks ];

  services.glanty = {
    user = "coma";                              # エージェントがシェルを実行するアカウント
    environmentFiles = [ "/run/secrets/glanty-env" ];
    timezone = "Asia/Tokyo";
    notify = "failure";

    tasks.morning-brief = {
      at = "08:00";
      prompt = "今日の予定と締切を確認して短くまとめて";
      notify = "always";
    };
    tasks.weekly-review = {
      at = "Sun 20:00";
      prompt = "今週のタスク消化を振り返って";
      keepHistory = true;
      timeout = "10min";
    };
  };
}
```

タスクは `types.submodule` で型付けしてある（`at`、`prompt`、`timezone`、`keepHistory`、
`notify`、`timeout`、`environment`、`environmentFiles`、`path`、`enable`）。1 タスクから
次が生成される。

- `glanty-task-<name>.service`: `Type=oneshot`、`User=`、`EnvironmentFile=`、
  `StateDirectory=glanty/<name>`、`WorkingDirectory=/var/lib/glanty/<name>`、
  `TimeoutStartSec=`、`OnFailure=`（`notify` が `never` 以外のとき）
- `glanty-task-<name>.timer`: `OnCalendar=`、`Persistent=true`
- `glanty-task-failed@.service`: 失敗の通知。`MONITOR_*` と、その service の
  journal 末尾を Telegram に送る（通知先は `GLANTY_NOTIFY_CHAT` か `GLANTY_TELEGRAM_ALLOWED_USERS` の先頭）

履歴は `/var/lib/glanty/<name>/history` にタスクごとに分かれる。`keepHistory = false`
（既定）なら保存しない。プロンプトは store 内のファイルから読ませるので、引用符や
`%` を含んでもエスケープは要らない。

手で確かめるとき:

```sh
systemctl start glanty-task-morning-brief   # 今すぐ 1 回
journalctl -u glanty-task-morning-brief     # 回答と stderr
systemctl list-timers 'glanty-task-*'
```

### 設計メモ（2026-11-11 の設計案 5 章に対する決定）

- **タイムゾーン。** 既定はホストのタイムゾーンに従う。`services.glanty.timezone`
  またはタスクごとの `timezone` に IANA 名を入れると `OnCalendar=08:00 Asia/Tokyo` の
  ように付ける。JST 固定にはしない（別のホストで使えなくなるため）。
  `systemd-analyze calendar "08:00 Asia/Tokyo"` で確認済み。
- **失敗の通知。** journald が既定で、通知は選んだときだけ。失敗の通知は
  `OnFailure=` のフックで送る。エージェント自身が落ちる場合（OOM、タイムアウト、
  VM の異常終了）はエージェントから通知できないため。そのためエージェント側
  （`GLANTY_NOTIFY`）には成功時の回答だけを送らせ、失敗は二重に送らない。
  systemd の外で使うときは `GLANTY_NOTIFY=failure` でエージェントが失敗を直接送る。
- **多重実行。** 同じタスクは `Type=oneshot` で直列になり、実行中にタイマーが
  来ても二重に起動しない（その回は飛ぶ）。長時間タスクが次回を詰まらせないよう、
  `timeout`（既定 `30min`）で `TimeoutStartSec` を設定し、超えたら kill して失敗にする。
  別のタスク同士は並列に走る。
- **認証。** sops-nix に依存しない。`services.glanty.environmentFiles` に
  `NAME=value` 形式のファイルのパスを文字列で渡す（Nix store に複製されない）。
  置き方（sops-nix、agenix、手で置く）は利用者の選択。失敗通知のフックも同じファイルを読む。
- **登録の操作感。** 宣言的な登録（上の NixOS モジュール）に加えて、エージェント自身が
  実行時に登録できる。スケジューリングは systemd に任せ、エージェントは常駐しない。
  次の節を参照。

### 実行時の登録（`schedule_task`）

モデルに次の 4 つのツールがある（`glanty_agent/schedule`、Erlang のみ）。「毎朝 8 時に〜して」と
頼めば、エージェントが systemd の**ユーザーユニット**を書いて有効にする。

| ツール | 役割 |
| --- | --- |
| `schedule_task` | 登録（同名は置き換え）。`name`、`at`、`prompt`、省略可で `timezone`、`notify`、`precheck` |
| `list_schedules` | 登録済みの calendar、プロンプト、次回の実行 |
| `cancel_schedule` | 取り消し。セッションは残す |
| `search_schedule_history` | 過去の実行を読む（下記） |

- `~/.config/systemd/user/glanty-sched-<name>.timer`: `OnCalendar=`、`Persistent=true`、
  `RandomizedDelaySec=`・`FixedRandomDelay=true`・`AccuracySec=1s`（下記）
- `~/.config/systemd/user/glanty-sched-<name>.service`: `Type=oneshot`、
  `GLANTY_TASK=sched-<name>` 付きで `glanty-agent` を起動、`TimeoutStartSec=30min`
- `~/.local/share/glanty/schedules/<name>/`: プロンプト、事前チェック（`precheck`、指定時のみ）、起動スクリプト

**事前チェック（`precheck`）。** 頻繁に回すが大半は「何も変わっていない」スケジュールのために、
モデルを呼ぶ前に走らせるシェルコマンドを指定できる。終了コードで決まる:

| 終了コード | 意味 |
| --- | --- |
| `0` | やることがある。いつも通りモデルを呼ぶ |
| `1` | やることがない。モデルを呼ばず、通知もせず、成功（exit 0）で終わる |
| それ以外 | チェック自体が壊れた。モデルを呼ばず、その終了コードで失敗にする（systemd に失敗として残る） |

「0 以外は全部スキップ」にしないのは、コマンドの書き間違い（127）などが「黙って一度も走らない
スケジュール」になるのを避けるため。`test`、`[ ]`、`grep -q` は「いいえ」を 1 で返すので、
そのまま書ける（例: `test -n "$(find inbox -newer .seen)"`）。コマンドはプロンプトと同じく
別ファイル（`precheck`）に置き、実行と同じ作業ディレクトリで、`GLANTY_SHELL_WRAPPER` があれば
それを通して（サンドボックスの中で）走る。出力は journal に残る。指定しない
スケジュールは従来どおり毎回モデルを呼ぶ。通知はエージェントが送るので、チェックが壊れた回は
`notify` に関係なく Telegram には届かない（`systemctl --user --failed` と journal で見る）。

**発火時刻の分散。** `OnCalendar=` だけだと、同じ分に当たるスケジュールが同時に起動する。
登録時に `systemd-analyze calendar --iterations=5` の発火時刻の最短間隔（周期）を読み、
周期の 1/5、上限 300 秒を `RandomizedDelaySec=` にする（2 分毎なら 24 秒、10 分毎なら 120 秒、
1 時間以上は 300 秒）。`FixedRandomDelay=true` なので遅れはタイマーごとに固定され、
周期は保ったまま位相だけがずれる。`AccuracySec=1s` は、既定の 1 分の精度で再び同じ瞬間に
まとめられるのを防ぐ。周期が読めないとき（発火が 1 回だけなど）は遅らせない。

**エージェントが再起動しても残る。** transient ユニット（`systemd-run`）ではなくファイルに書き、
タイマーは systemd が持つので、ボットを止めても、ホストを再起動しても動く
（止まっていた間の実行は `Persistent=true` で起動時に 1 回追いつく）。

**スケジュールごとの専用セッション。** 実行は登録したエージェントと同じ履歴ディレクトリの
会話 `sched-<name>` に積まれる（毎回空から始めない）。各実行のプロンプトの先頭に
`[Scheduled run <name> at 2026-11-12 08:00 JST]` が付くので、いつの実行かが履歴に残る。
`search_schedule_history` は `name` のセッションから、`query` の語を全部含むメッセージを
新しい順に返す（`query` なしなら最新から）。定期実行の中からも使えるので、前回との差分を
とらせることもできる。圧縮で要約に置き換わった部分も、ここからは原文で引ける。

**サンドボックスとの関係。** 登録に使う `systemctl` などはホストで直接動かし、
`GLANTY_SHELL_WRAPPER` を経由しない（サンドボックスの中にタイマーを作ってしまわないため）。
一方、登録した実行には `GLANTY_SHELL_WRAPPER` と作業ディレクトリを引き継ぐので、
サンドボックス下のエージェントが登録した実行も、同じサンドボックスで `run_shell` する。
system service のように `XDG_RUNTIME_DIR` がない環境では `/run/user/<uid>` を使う
（`systemctl --user` に必要。ユーザーの manager が動いている、つまり linger が要る）。

`at` は `systemd-analyze calendar` で検証してから書く。名前・`at`・タイムゾーンは
使える文字を絞って検査する（ユニットファイルに入るため）。プロンプトは別ファイルから
読ませるので、引用符や `%` のエスケープは要らない。

| 変数 | 既定 | 意味 |
| --- | --- | --- |
| `GLANTY_AGENT_BIN` | `PATH` 上の `glanty-agent` | 起動する実行ファイル。安定したパス（profile など）を指す |
| `GLANTY_SCHEDULE_ENV_FILE` | — | サービスが読む `NAME=value` のファイル（API キーなど）。未指定なら `systemctl --user` の環境を引き継ぐ |
| `GLANTY_HISTORY_DIR` | `.glanty` | 実行の会話の置き場。登録時に絶対パスにして引き継ぐ |

注意:

- ログアウト中も動かすには `loginctl enable-linger` が要る。登録時に無効なら警告する。
- 定期実行の中では `schedule_task` と `cancel_schedule` を出さない（`GLANTY_TASK` が設定されているとき）。
  実行が自分を増やす再帰を避けるため。`list_schedules` と `search_schedule_history` は使える。
- NixOS モジュールの `OnFailure=` フックは使わない。通知は `notify` に応じて
  エージェント自身（`GLANTY_NOTIFY`）が送るので、OOM やタイムアウトで落ちた回は通知されない。
- 登録は永続で、モデルが書ける。ツールの説明で、登録前にユーザーへ確認するよう指示している。

### 検証

- `gleam test`（`test/task_test.gleam`: 環境変数のパース、成否の判定、通知の条件、メッセージ）
- `nix build .#checks.x86_64-linux.glanty-tasks`: VM を起動し、タイマーの生成、
  journald への回答、タスクごとの履歴ディレクトリ、失敗時に偽 Telegram へ通知が届くことを確認する。
  VM 内のエージェントは代役のスクリプトで、環境変数・作業ディレクトリ・プロンプトの
  受け渡しを検証する
- 実エージェントは偽の OpenAI 互換サーバーに向けて 2 回走らせ、`main.json` が
  変わらないことを確認した（`.claude/skills/verify-glanty-agent`）

## Development

```sh
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```

テストは実 API を叩かない。モデルはスクリプト化したスタブで、ツールとループと整形は
そのまま検証している。

## プロバイダーと予備

`GLANTY_PROVIDERS_CONFIG` に JSON ファイルを指定すると、使うプロバイダーを順に並べられる。先頭のプロバイダーがすべての呼び出しに答える。2 番目以降は予備で、前のプロバイダーが使えないときだけ試す。使えないとみなすのは、接続できない（DNS・TLS・タイムアウト）、429（レート制限や利用上限）、5xx の 3 つ。400 や 401 はリクエスト自体の問題なので、予備には回さない。

```json
{
  "providers": [
    {
      "name": "opencode-go",
      "base_url": "https://opencode.ai/zen/go/v1",
      "model": "deepseek-v4.1-flash",
      "api_key_env": "OPENAI_API_KEY"
    },
    {
      "name": "ollama-cloud",
      "base_url": "http://127.0.0.1:11434/v1",
      "model": "deepseek-v4.1-flash:cloud"
    }
  ]
}
```

| キー | 必須 | 意味 |
| --- | --- | --- |
| `base_url` | 必須 | API のルート（`/v1` まで） |
| `model` | 必須 | モデル名 |
| `name` | — | ログに出す名前。省略すると `base_url` |
| `api_key_env` | — | キーを入れた環境変数の名前。省略するとキー `none` を送る（ローカルの Ollama 用）。名前を書いたのに変数が空なら、起動時にエラーにする |
| `api_key_file` | — | キーを入れたファイルのパス（sops-nix の `/run/secrets/...` など）。前後の空白は落とす。`api_key_env` と同時には書けない |
| `headers` | — | 追加ヘッダのオブジェクト。`opencode.ai` には `x-opencode-session` を自動で付ける |

ファイルにはキーを書かず変数名かファイルのパスだけを書くので、Nix store に置いてよい。予備に切り替えたときは stderr に `model fallback: <元> (<モデル>) <理由> -> <予備> (<モデル>)` を 1 行出す。すべて失敗したら、試した順に理由をつないだエラーになる。`OPENAI_MODEL`（`GLANTY_MODEL`）を設定すると、先頭のプロバイダーのモデルだけを置き換える。1 つのファイルを、モデルだけが違う複数のエージェントで共有するため。`OPENAI_API_KEY` などほかの 3 つは無視する。`GLANTY_MAX_TOKENS` はすべてのプロバイダーに共通で、`GLANTY_TRIAGE_MODEL` も先頭のプロバイダーにだけ効く。予備は同期 driver（Erlang の CLI・タスク・Telegram・watch）で使える。JavaScript の非同期 driver（`run_with_fetch`）はまだ先頭だけを使う。
