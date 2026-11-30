# glanty_otp

`glanty` のループを、**リクエストごとにプロセスを立てて**回す Erlang 向け driver。

任意の Gleam 関数をバックグラウンドで動かすには `glanty_otp/task` を使う。

```gleam
import glanty_otp/task

let work = task.spawn(fn() { 40 + 2 })
// この間に別の処理を進められる
let result = task.await(work, timeout: 30_000)
```

`spawn` はすぐに `Task(a)` を返し、`await` は `Result(a, TaskError)` を返す。
`poll` は待たずに完了を確認でき、`cancel` は実行中の BEAM プロセスを停止する。
結果は `spawn` を呼んだプロセスだけが、一度だけ受け取れる。
`await` がタイムアウトした場合もタスクは停止する。ファイル書き込みや外部コマンドなど、
すでに発生した副作用は取り消されない。VM が終了するとタスクも終了する。

以下は agent 全体をプロセスで動かす既存の driver の例。

```gleam
let config = glanty_otp.from_sync(sync_config, deadline: 60_000)

// 起動して待つ
let assert Ok(run) = glanty_otp.run(config, history, timeout: 120_000)

// あるいは走らせたまま他のことをする
let handle = glanty_otp.start(config, history)
// ... 途中で止めることもできる
glanty_otp.cancel(handle)
let outcome = glanty_otp.await(handle, timeout: 120_000)
```

`glanty/runtime` は純粋なステートマシンなので、これは 2 本目のループではなく
**2 通り目の実行方法**。停止条件も失敗の切り分けも同期 driver と同じものを使う。

## 同期 driver との違い

| | `glanty/runtime.run` | `glanty_otp` |
| --- | --- | --- |
| モデル/ツールが固まったら | 一緒に固まる | deadline で打ち切り、失敗として扱う |
| ツールが panic したら | 実行全体が落ちる | 失敗した tool result としてモデルへ差し戻す |
| 外から止められるか | いいえ | `cancel`（ループが自分のプロセスを持つ） |
| 呼び出し側 | ブロックする | `start` は即座に返る |

失敗の行き先は、ループの表と揃えてある。

- ツールの crash / deadline → `core.ToolFailed` としてモデルへ差し戻す（実行は続く）
- モデルの crash / deadline → `core.ModelFailed` で停止（ループでは直せない）

## 設計上の注意

- **`spawn_unlinked` + monitor** を使う。`process.spawn` はリンクするので、worker の
  crash が driver を殺してしまう。monitor の `Down` を受けて `Error` に変換している。
- **deadline はプロセス側の打ち切りであって、通信の取り消しではない。** worker を
  kill しても httpc が投げた HTTP リクエストは止まらない（socket は httpc 自身の
  timeout まで残る）。だから transport 側の `timeout` / `connect_timeout` と
  この deadline は両方設定する。完全な取り消しが必要なら非同期 httpc
  （`{sync, false}` + `httpc:cancel_request/1`）に切り替えることになるが、
  それでも「返信が来ないこと」は保証されない。
- worker には毎回新しい `Subject` を渡しているので、打ち切った後に届いた返信が
  次のリクエストに混ざることはない。宛先のないメッセージは実行用プロセスの
  mailbox に残るが、そのプロセスは 1 回の実行で終わるので一緒に消える。
- **1 ターン分のツール呼び出しは同時に走る。** ステートマシンが `WantCalls` で
  1 ターン分をまとめて渡すので、driver は全部を起動してから待つ。委譲先の子
  エージェントも同じ。deadline はターン内の全呼び出しで共有し、起動した時点から
  数える。ターンにかかる時間は呼び出しの合計ではなく一番遅いものになる。結果は
  call id と組にして返し、履歴にはモデルが並べた順で記録される。
- 同時に走るので、同じファイルに書くツールを 1 ターンで複数呼ばれると競合しうる。
  順序が要るツールを守る仕組みは driver には無い。
- supervisor は使っていない。1 回で終わるエージェントに再起動戦略は要らない。

## 依存

`glanty` だけ。LLM も HTTP も知らないので、モデル関数は呼び出し側が渡す
（`glanty_llm/host.model` など）。

`target = "erlang"` を宣言しているので、`@target` 注釈は 1 つも要らない。
このパッケージを両ターゲット向けのパッケージから依存すると JS ビルドでも
コンパイルされてしまうので、エージェント側からは依存させていない。

## Development

```sh
gleam test
gleam format --check src test
```

テストはネットワークを使わない。クラッシュ系のテストでは Erlang ランタイムが
crash report を stderr に出すが、テストは成功している。
