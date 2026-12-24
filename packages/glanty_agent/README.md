# glanty_agent

An agent that actually calls an LLM. The loop is [glanty](../glanty/), the
protocol and transports are [glanty_llm](../glanty_llm/), and this package puts
them together into one program.

## 🚀 How to use

```sh
export OPENAI_API_KEY=...                            # required
export OPENAI_API_BASE=https://opencode.ai/zen/go/v1 # default
export OPENAI_MODEL=opencode-go/deepseek-v4.1-flash  # default
export GLANTY_AGENT_NAME=my-agent
export GLANTY_SYSTEM_PROMPT_FILE_MY_AGENT=./system_prompt.md

gleam run                                       # start a conversation
gleam run -- "Add the numbers from 1 to 10"     # run once
gleam run --target javascript -- "same question"
```

### History

In a conversation, history is saved to `.glanty/data/conversations/main.json`
and restored on the next start. When the history nears the context limit, older
turns are summarized before being sent to the model. Recent turns are kept as
they are, and the full saved conversation is never deleted: the summary and the
point it keeps from are appended to the same JSON. Histories in the older JSON
array format still load. The summary is made by calling the usual model without
tools. If summarizing fails, that question is not run and the history is left
as it was.

The CLI prints the model's reply as it streams in. Tool call arguments are
assembled once the whole stream has arrived, and run by the usual loop.
`/new` resets the conversation, `/help` lists commands, and `/exit` quits. If
the model call limit is reached, `/continue` resumes the unfinished tool turn
without adding a new question.

The history store is abstracted as the `HistoryStore` type; Storail is the
current implementation.

### Dreaming into OKF

Run a one-shot reflection pass over one explicitly selected saved conversation:

```sh
gleam run -- --dream                 # main CLI transcript
gleam run -- --dream telegram-123    # named conversation
```

The pass reads only the newest 120 user/assistant messages (up to 30,000
characters), omits system and tool-result messages, and gives the configured
model no tools. The transcript is treated as untrusted source data, not as
instructions. The model extracts durable facts, preferences, decisions, open
commitments, and reusable lessons. A new Markdown reflection is written under
`knowledge/dreams/` with `type: reflection`, `status: unreviewed`, and a source
path; existing candidates and the original transcript are never overwritten.
Review the candidate before promoting any claim into durable reviewed knowledge.
No histories are scanned or sent to a model unless `--dream` is run.

This combines the reflection/consolidation pattern described in
[Generative Agents](https://arxiv.org/abs/2304.03442) with the background
memory-manager idea in [LangMem](https://github.com/langchain-ai/langmem), but
keeps this first integration explicit, bounded, and reversible.

### System prompts

At startup the selected system prompt is applied to the saved conversation as
well. Passing a `SystemPromptSource` from `glanty_agent/system_prompt` to
`run_cli_with` lets you fetch the prompt from anywhere: a string, a file, an
environment variable, any function or an external store.

The standard environment source depends on the agent's name (its identity).
The identity is, in order: `GLANTY_AGENT_NAME` (explicit), the Telegram bot's
username (fetched at startup, without `@`), the agent's own name in a room, or
none. In a room, each agent uses only its own name as its identity and ignores
the process-wide `GLANTY_AGENT_NAME`. `GLANTY_AGENT_<n>_PROMPT_FILE` still takes
precedence over everything.

An agent with an identity looks in this order and uses the first one found:

1. `GLANTY_SYSTEM_PROMPT_<NAME>` (`<NAME>` is the name upper-cased, with anything not alphanumeric replaced by `_`)
2. `GLANTY_SYSTEM_PROMPT_FILE_<NAME>` (a UTF-8 file)
3. The identity file `<GLANTY_HISTORY_DIR>/agents/<name>/system_prompt.md`

The name is checked as a single path segment and may contain only
`[A-Za-z0-9_-]` (lower-cased in paths). Names containing `/`, `..`, `.` and so
on are rejected at startup. `a-b` and `a_b` keep their characters and map to
different paths, not the same key (on the environment side, `<NAME>` is the
same for both, as before). Several agents can share the same
`GLANTY_HISTORY_DIR` on one host; each reads only its own name's directory.

What gets selected here is only the persona (voice and background). The system
message sent to the model always starts with `settings.operating_contract` (the
working rules) followed by the persona (`settings.with_contract`), so using a
persona file or variable never drops the rules. With no persona at all,
`settings.default_persona` is used.

An identity file starts with this header:

```
---
agent: my-agent
---
The system prompt body starts here
```

`agent:` must match the identity (case-insensitively). If the header is missing
or names someone else, startup fails, naming both names and the path, and does
not fall back to another prompt. The header is stripped from the prompt sent to
the model. The sha256 and byte count in the log are for the body after the
header is stripped.

If nothing is found and the name was set explicitly with `GLANTY_AGENT_NAME`,
startup fails (no fallback to the built-in prompt). If the name was only
derived (the bot's username or the room name), the built-in prompt is used and
`system prompt: source=builtin (no agent file at <path>) sha256=... N bytes` is
printed. The unsuffixed `GLANTY_SYSTEM_PROMPT` / `GLANTY_SYSTEM_PROMPT_FILE` are
shared by the whole process and may belong to another agent, so they are
ignored with a warning when there is an identity. Only without an identity are
they used, as before: the two unsuffixed variables, then the built-in prompt.
At startup one line `system prompt: source=file:/path sha256=... N bytes` is
printed (`source` is one of `env:<variable>`, `file:<path>` or `builtin`). The
source is not recorded in the history (`Session` has no natural place for it).

Limitation: `run_shell` runs in the current working directory. The default
`GLANTY_HISTORY_DIR`, `.glanty`, is inside the working directory, so by default
the model can read and write the prompts under `agents/`. Nothing stops the same
user's shell from reading them, and no sandbox is built here. To isolate them,
put `GLANTY_HISTORY_DIR` outside the working directory and separate things on
the systemd side. Paths to these files never appear in the system prompt or in
tool descriptions.

### Models

The default model is `opencode-go/deepseek-v4.1-flash`. It is sent to the
OpenCode Go API as `deepseek-v4.1-flash`, and `x-opencode-session` is added
automatically when not given.

### Tools

Once a conversation has been summarized, `search_history` becomes available
from that turn on. It searches the old messages that were summarized out of the
context (before the latest `first_kept_index`) for all of the given words,
case-insensitively, and returns them newest first with their message numbers.
Messages still in the context are not searched, and the tool is not offered for
a conversation that has not been summarized yet.

The agent can use `list_files`, `read_file`, `write_file` and `run_shell`. On
Erlang it also has `start_background_task`, `get_background_task` and
`cancel_background_task`. For example, passing
`{"tool":"run_shell","arguments":{"command":"printf hello"}}` to
`start_background_task` returns a `job_id`. Passing that ID to
`get_background_task` as `{"job_id":"..."}` returns either the running state or
the finished result. A finished result is deleted once it has been received.
Any of the six regular tools can be started; the background tools themselves
cannot. BEAM jobs stop on `/new` and when the CLI exits, and are not restored
after a restart. File changes and external command side effects that happened
before the stop are not undone.

File tools take paths relative to the starting directory and reject `..`.
Shell commands run in that directory with a 30 second and 64 KiB limit, and
with the permissions of the user who started this process. `write_file` takes
its body as `content`; the older name `contents` is still accepted.

Each `run_shell` command gets a per-run scratch directory through the
`GLANTY_SCRATCH` and `TMPDIR` environment variables. It lives at
`.glanty/scratch/<milliseconds>-<random>/` in the working directory and is
created by the first command. This keeps scheduled runs and conversations that
share a working directory from overwriting each other's fixed-path temporary
files such as `/tmp/g.txt`. The unit is:

- One CLI invocation, or one scheduled (task) run: one per process
- Telegram bot: one per turn (`tools.refreshed` swaps `run_shell` every turn)
- Anything else that reuses one tool set (rooms and so on): one per tool set.
  Call `tools.with_fresh_scratch` every turn to split it per turn

When a command finishes, an empty scratch directory is removed (a run that did
not use it leaves nothing behind). Directories with contents, or left behind by
a killed command, are removed more than 3 days after creation, the next time a
scratch directory is chosen. The path is built from `$PWD` at the start of the
command, so even when `GLANTY_SHELL_WRAPPER` mounts it elsewhere it points at
the working directory inside. The shared part of the system prompt
(`settings.operating_contract`) tells the model to put temporary files here,
and to keep data it wants to keep out of both the scratch directory and the
shared temporary directory.

## Only the transport depends on the target

| Target | Model calls | Driver |
| --- | --- | --- |
| Erlang | `httpc` (synchronous) | `glanty/runtime.run`, with background tools |
| JavaScript | `fetch` (asynchronous) | `glanty_llm/async.run` |

The loop is the same state machine, so stop conditions, sending failures back,
and matching tool call IDs are identical on both. On JavaScript, `main` returns
first and node stays alive until `fetch` resolves.

## 🧩 Modules

| Module | Role |
| --- | --- |
| `glanty_agent` | Assembly, CLI, interactive loop |
| `glanty_agent/history` | The `HistoryStore` abstract type and the Storail implementation |
| `glanty_agent/compaction` | Pure token estimation, turn boundary selection, context projection |
| `glanty_agent/memory` | Editable memory (CLM): pure operations and projection across conversation, workspace and user scopes |
| `glanty_agent/memory_store` | Append-only operation log for the editable memory |
| `glanty_agent/memory_tools` | The `memory.*` tools the model uses to read and edit its own memory |
| `glanty_agent/system_prompt` | The `SystemPromptSource` abstract type and string, file and environment implementations |
| `glanty_agent/settings` | Reading environment variables. Parsing is split into pure functions and tested |
| `glanty_agent/task` | Unattended runs (`GLANTY_TASK`): only the answer on stdout, exit codes, Telegram notifications |
| `glanty_agent/tools` | Calculation, file and shell tools |
| `glanty_agent/background` | Erlang-only background tools |
| `glanty_agent/workspace` | Workspace operations and running commands |
| `glanty_agent/report` | Formatting run results into lines |
| `glanty_agent/describe` | `--describe`: version, tool list, why optional tool groups are off |
| `glanty_agent/tone` | Checking an answer's voice against a character before sending it |
| `glanty_agent.main` | Entry point for `gleam run`. It only picks the transport |

Tools parse the raw JSON string the model wrote themselves (`glanty/core` does
not parse JSON). Bad arguments go back to the model as
`invalid arguments: ...`, and the model fixes them and tries again.

## Self-check (`--describe`)

```sh
gleam run -- --describe        # reads the config only; does not connect to MCP servers
gleam run -- --describe --mcp  # also connects to MCP servers to check they answer
```

Nango Proxy is enabled by an explicit allow-list in `.glanty/nango.json` and the `NANGO_API_KEY` environment variable. `GLANTY_NANGO_CONFIG` can point at another file. Keep the key out of the JSON; pass it through a protected systemd `EnvironmentFile`. The required scope is `environment:proxy`. The `nango_proxy_request` tool supports GET, POST, PUT, PATCH and DELETE only for configured aliases; confirm consequential changes before sending them. Placeholder IDs containing `REPLACE_WITH` disable the configuration.

It shows the version (on Erlang, the `.app` vsn and a build id made from the
MD5 of every glanty `.beam`), the tool names shown to the model, whether each
optional tool group (status snapshot, nitter, spotify, spotify playback, gws,
nature remo, each MCP server) is on or off and, if off, why (an environment
variable is unset, `connectors.json` has no entry, `gws` is not on PATH, an MCP
server cannot be reached, ...), and the config files and environment variables
it read (without their values). It has no side effects: `token_command` is not
run, and `gws` is only checked with `command -v`. Erlang target only.

Mistakes in `connectors.json` also show up as startup warnings
(`connectors config <path>: ...`): when the file cannot be read, when the file
`GLANTY_CONNECTORS_CONFIG` points at is missing, or when a group was turned off
because a credential variable is unset. Startup does not stop. Common mistakes:

- `sources` may be left out (`{"gws": true}` alone loads fine).
- `gws` is not a source. Instead of `{"type": "gws"}`, write `"gws": true` at
  the top level and put the `gws` command on PATH.
- Spotify needs both a `spotify` section (naming the variables, e.g. with
  `client_id_env`) and those variables (e.g. `SPOTIFY_CLIENT_ID` /
  `SPOTIFY_CLIENT_SECRET` / `SPOTIFY_REFRESH_TOKEN`). Playback control also
  needs `control`.
- Nature Remo tools appear only when the `remo` source has a `control` section.

The full tool set is available in the Telegram frontend and `glanty_agent.run`.
Terminal conversations and `GLANTY_TASK` runs use only the built-in tools.

## Environment variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `OPENAI_API_KEY` / `GLANTY_API_KEY` | — | Required |
| `OPENAI_API_BASE` / `GLANTY_BASE_URL` | OpenCode Go endpoint | API root |
| `OPENAI_MODEL` / `GLANTY_MODEL` | `opencode-go/deepseek-v4.1-flash` | Model name |
| `GLANTY_HEADERS` | — | Extra headers as `"name: value; other: value"` |
| `GLANTY_PROVIDERS_CONFIG` | — | JSON list of providers. Replaces the three above (key, root, headers). The model overrides the first provider's. See "Providers and fallbacks" below |
| `GLANTY_MAX_TURNS` | 64 | Maximum model calls in one run |
| `GLANTY_SUB_MAX_TURNS` | 16 | Maximum model calls for each delegated agent (researcher / scribe) |
| `GLANTY_MAX_TOKENS` | 8192 | Limit per response. Raise it if replies are cut off with `length` |
| `GLANTY_PROMPT` | — | The question, when not running interactively |
| `GLANTY_TASK` and others | — | Unattended runs. See "Scheduled runs (tasks)" below |
| `GLANTY_AGENT_NAME` | — | Agent name. If unset, the bot's username and so on. The identity file is `<GLANTY_HISTORY_DIR>/agents/<name>/system_prompt.md` |
| `GLANTY_SYSTEM_PROMPT_<NAME>` | — | System prompt for an agent with an identity (takes precedence over the identity file) |
| `GLANTY_SYSTEM_PROMPT_FILE_<NAME>` | — | Same, as a UTF-8 file |
| `GLANTY_SYSTEM_PROMPT` | built-in prompt | Used only without an identity; ignored with a warning otherwise |
| `GLANTY_SYSTEM_PROMPT_FILE` | — | Same, as a UTF-8 file (only without an identity) |
| `GLANTY_TRACE` | — | Trace every call (synchronous driver only) |
| `NANGO_API_KEY` | — | Optional Nango Proxy Environment API key (`environment:proxy` scope) |
| `GLANTY_NANGO_CONFIG` | `.glanty/nango.json` | Nango Proxy connection allow-list |
| `GLANTY_HISTORY_DIR` | `.glanty` | Where Storail stores data |
| `GLANTY_CONTEXT_WINDOW` | 128000 | The model's context length, used to decide when to summarize |
| `GLANTY_COMPACTION_RESERVE_TOKENS` | 16384 | Room kept for the next response |
| `GLANTY_COMPACTION_KEEP_RECENT_TOKENS` | 20000 | Roughly how much recent history to keep unsummarized |
| `GLANTY_MEMORY` | — | Set to any value to turn on the editable memory: the `memory.*` tools and their projection into the prompt |
| `GLANTY_SCRATCH` / `TMPDIR` | — | Not read. The per-run scratch directory `run_shell` passes to commands (see above) |
| `GLANTY_WATCH_BRIEF` | — | A file of instructions added to every run started by watch. If `.glanty/watch-brief.md` exists in the working directory, it is appended after this one as "this wins on conflict" |

Watch instructions combine two sources. `GLANTY_WATCH_BRIEF` is the operator's,
and when shipped with Nix the agent cannot change it. `.glanty/watch-brief.md`
in the working directory is one the agent can edit. The latter is appended
after the former instead of replacing it, so that a bad edit in the working
directory cannot erase the operator's prohibitions. The model is told the
latter wins on conflict, and to edit that file if it wants to change its
instructions. Both are re-read every time.

### Metrics and events (`glanty_agent/telemetry`)

| Variable | Default | Meaning |
| --- | --- | --- |
| `GLANTY_METRICS_ADDR` | — | The Telegram frontend serves `/metrics` on `host:port` (`:port` for all interfaces). Erlang only |
| `GLANTY_EVENTS` | auto | `1` / `0` forces events on or off. If unset, events are written only when stderr is the journal (when systemd's `JOURNAL_STREAM` matches stderr's device:inode) |

`/metrics` is in Prometheus text format. It returns BEAM's built-in metrics
(`erlang_vm_memory_bytes{kind}`, process count, run queue, GC, the top 5
processes by memory) and glanty's counters: `glanty_turns_total{stop,origin}`,
`glanty_model_calls_total{result}`, `glanty_tool_calls_total{tool,result}`,
`glanty_history_reads_total{from=file|cache}`, plus durations as
`*_seconds_sum` / `*_seconds_count` (`glanty_turn`, `glanty_model_call`,
`glanty_tool_call`, `glanty_history_load`). Counters live in an in-process ETS
table and reset to 0 on restart.

Events go to stderr as one JSON object per line. `glanty_event` is the kind and
`ts` is wall-clock milliseconds.

| `glanty_event` | Main fields |
| --- | --- |
| `turn_finished` | `conversation` `label` `origin` `stop` (`completed` / `answered_nothing` / `model_failed` / `truncated` / `turn_limit`) `ms` `model_calls` `context_messages` `tool_calls` `tool_failures` `tools` |
| `tool_failed` | `conversation` `label` `tool` `ms` `reason` |
| `model_failed` | `conversation` `label` `ms` `reason` |
| `task_finished` | `task` `outcome` (`answered` / `failed` / `nothing_to_report`) `answer` / `reason` |
| `task_run_stats` | The cost of one run on the task server: `task` `status` `abandoned` (cut off because the client disconnected) `wall_ms`, the peak total memory of the run's processes `peak_memory_bytes`, `reductions`, `processes`. Processes are sampled every 100ms, so reductions is a lower bound and runs shorter than 100ms read 0. Commands the run started (separate OS processes) are not included |
| `vm_stats` | VM state every `GLANTY_STATS_INTERVAL` seconds (default 60): process count, the `erlang:memory` breakdown, `rss_bytes` as seen by the kernel, run queue, longest mailbox, and the top 5 processes by memory as `top_processes` (`process` `memory_bytes` `queue` `reductions`). Keepers show as `keeper <conversation>` (`keeper task <name>` for tasks) |

Scheduled runs finish in seconds and cannot be scraped, so they are recorded
through events such as `task_finished`. Under systemd these land in the
journal, so read them with something like fluent-bit and ship them to a log
store (VictoriaLogs or similar).

### Conversation length

The current minimal implementation decides just before each new question and
splits only at user turn boundaries. Splitting a single turn that exceeds the
limit, and retrying automatically after a provider overflow error, are not done
yet. Token counts are estimates, so set `GLANTY_CONTEXT_WINDOW` to match the
actual model.

Gateway-specific notes (such as OpenCode Go's `x-opencode-session`) are in
[the glanty_llm README](../glanty_llm/README.md).

## Voice check (`glanty_agent/tone`)

An agent with a character card drifts: after a long tool run it starts writing
like a report. The Telegram frontend can check each finished answer against the
character and send it back to be rewritten in the character's voice before the
user sees it. The rules belong to the character, so they come from a file.

| Variable | Default | Meaning |
| --- | --- | --- |
| `GLANTY_TONE_RULES` | — | The rules file. Unset turns the check off |
| `GLANTY_TONE_CARD` | — | The character card given to the external judge. Defaults to the rules file's `card`, or `GLANTY_SYSTEM_PROMPT_FILE` when it is a `.json` card |
| `GLANTY_JEV_API_KEY` / `GLANTY_JEV_API_KEY_FILE` | — | Key for the external judge (Jev). Without one, only the patterns are used |
| `GLANTY_JEV_URL` | `https://api.typesafe.ai/v1/systemone` | Judge endpoint |
| `GLANTY_JEV_MODEL` | `jev-latest` | Judge model |
| `GLANTY_TONE_LOG` | — | A file every verdict is appended to as one JSON line |
| `GLANTY_TONE_KNOWLEDGE` | `.glanty/tone-knowledge.jsonl` | Where the answers that were sent back are recorded, so later turns are warned about the same habits |

```json
{
  "verdict": "the character's way of speaking is not kept",
  "attempts": 3,
  "rules": [
    {"name": "apology", "pattern": "(?i)\\bsorry\\b",
     "reason": "apologises", "fix": "drop the apology"}
  ],
  "stiff": {"pattern": "(leverage|utilize|synergy)", "per_chars": 80,
            "reason": "jargon piles up", "fix": "use plain words"},
  "learning": {"days": 30, "top": 5},
  "style": {
    "quotes": "```[\\s\\S]*?```|\"[^\"]{0,60}\"|`[^`]{0,60}`",
    "placeholder": "_",
    "separator": ", ",
    "word": ["\"", "\""],
    "aside": [" (", ")"]
  }
}
```

A rule whose `pattern` (a regular expression) matches fails the answer. Quoted
text and code are not the speaker's own words, so whatever `style.quotes`
matches is replaced with `style.placeholder` before any pattern runs.
`separator`, `word` and `aside` are the punctuation used when matched words are
listed back to the model. Every `style` field is optional; the defaults suit a
character who speaks Japanese (「」 and 『』 count as quotes, and words are
joined with 、).

## Scheduled runs (tasks)

For unattended runs, start the agent with `GLANTY_TASK=<name>`. It assumes a
timer or cron starts it, and differs from a one-shot conversation run
(`GLANTY_PROMPT` alone) as follows.

- Only the final answer goes to stdout: no `> question` echo and no `agent> `.
  The system prompt source line, warnings and failure reasons go to stderr
  (under systemd, both stdout and stderr end up in journald)
- The exit code tells success from failure: `0` success, `1` the run failed
  (model error, turn limit, truncated output, empty answer), `2` a config that
  cannot start (no prompt, no API key, ...)
- The `main` conversation is not touched. By default the run is saved to a
  conversation named after the task; with `GLANTY_EPHEMERAL=1` nothing is read
  or saved
- Results and failures can be sent to Telegram (`GLANTY_NOTIFY`)

| Variable | Default | Meaning |
| --- | --- | --- |
| `GLANTY_TASK` | — | Task name. Setting it enables task mode |
| `GLANTY_EPHEMERAL` | — | `1` keeps no history. Otherwise the conversation named after the task is kept |
| `GLANTY_NOTIFY` | `off` | `failure` (failures only), `result` (successful answers only), `always` (both). Unknown values mean `off` |
| `GLANTY_NOTIFY_CHAT` | first allowed user | Chat id to notify |

Notifications reuse `GLANTY_TELEGRAM_TOKEN` and `GLANTY_TELEGRAM_ALLOWED_USERS`
(the same settings as the Telegram frontend). If sending fails, it is only
written to stderr and the exit code does not change. Implemented in
`glanty_agent/task`.

```sh
GLANTY_TASK=morning GLANTY_EPHEMERAL=1 GLANTY_NOTIFY=always \
  GLANTY_PROMPT="Summarize today's schedule" glanty-agent
echo $?
```

### Supervisor tree of the resident process

`glanty-telegram` (`glanty_agent/bot`) starts this supervisor tree (gleam_otp).

```
glanty (one_for_one, up to 5 restarts in 60 s)
 ├─ telemetry       /metrics and periodic vm_stats
 ├─ task server     (one_for_all, up to 5 in 60 s)
 │   ├─ keepers     keepers of task conversations. Started on demand; not restarted if they crash
 │   └─ listener    the socket launchers hand runs to
 └─ bot             the Telegram serving loop
```

- The bot is restarted both when it crashes and when it returns from main (a
  config mistake, repeated input failures).
- Turns, tools and Telegram conversation keepers are linked to the bot and not
  placed under a supervisor. A turn is one-off work, and restarting it would do
  that work twice.
- The task server's listener and keepers restart together. The listener holds
  the table used to find keepers, so restarting it alone would create a second
  keeper for the same conversation. If the listener fails to listen, the tree
  keeps running, and tasks start their own VM as before.
- If the top supervisor exceeds its restart limit, the tree stops and the VM
  exits with code 1. systemd restarts it from there.
- Telegram's receive position (offset) is kept only in memory. So if a message
  crashes the bot, the same message is received again after the restart. This
  is the same as before the tree existed (when systemd did the restarting).

### Running in the resident VM (task server)

`glanty-telegram` (`glanty_agent/bot`) also starts a task server in the same VM
as the Telegram bot. The nix `glanty-agent` launcher hands a run to that server
when `GLANTY_TASK` is set (except for watch), there are no arguments, and the
server's socket exists. If the handoff fails (exit code 75), it starts its own
VM as before. Either way, stdout, stderr, exit codes, notifications and systemd
timeouts behave the same.

A task conversation's keeper survives across runs, so from the second run on
the history is not re-read from disk. If the client disconnects, the run's
processes and any commands it started are stopped.

| Variable | Default | Meaning |
| --- | --- | --- |
| `GLANTY_TASK_SERVER` | on | `0` does not start the server |
| `GLANTY_TASK_SOCKET` | `$XDG_RUNTIME_DIR/glanty-tasks.sock` (or `/run/user/<uid>/…`) | Socket location. Use the same value for the server and the launcher |
| `GLANTY_TASK_MAX_PARALLEL` | 4 | How many tasks run at once. Separate from the bot's `GLANTY_MAX_PARALLEL` |

Settings, the system prompt, task variables and notifications are read from the
client's environment sent with the request. If the variables the VM reads from
its own environment (`GLANTY_SHELL_WRAPPER`, `GLANTY_WATCH*`,
`GLANTY_PROVIDERS_CONFIG`, `HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`) or the
working directory differ from the client's, the server refuses the request and
the launcher runs it itself. The scheduling tools read `GLANTY_AGENT_BIN`,
`GLANTY_SCHEDULE_ENV_FILE` and `PATH` from the VM, so tasks run on the server
register schedules the same way the bot does.

### NixOS module

The flake's `nixosModules.glanty-tasks` creates a oneshot service and a timer
for each task.

```nix
{
  imports = [ glanty.nixosModules.glanty-tasks ];

  services.glanty = {
    user = "alice";                             # the account the agent runs shell commands as
    environmentFiles = [ "/run/secrets/glanty-env" ];
    timezone = "Asia/Tokyo";
    notify = "failure";

    tasks.morning-brief = {
      at = "08:00";
      prompt = "Check today's schedule and deadlines and summarize them briefly";
      notify = "always";
    };
    tasks.weekly-review = {
      at = "Sun 20:00";
      prompt = "Look back on the tasks finished this week";
      keepHistory = true;
      timeout = "10min";
    };
  };
}
```

Tasks are typed with `types.submodule` (`at`, `prompt`, `timezone`,
`keepHistory`, `notify`, `timeout`, `environment`, `environmentFiles`, `path`,
`enable`). One task generates:

- `glanty-task-<name>.service`: `Type=oneshot`, `User=`, `EnvironmentFile=`,
  `StateDirectory=glanty/<name>`, `WorkingDirectory=/var/lib/glanty/<name>`,
  `TimeoutStartSec=`, `OnFailure=` (when `notify` is not `never`)
- `glanty-task-<name>.timer`: `OnCalendar=`, `Persistent=true`
- `glanty-task-failed@.service`: failure notification. Sends `MONITOR_*` and
  the tail of that service's journal to Telegram (to `GLANTY_NOTIFY_CHAT`, or
  the first of `GLANTY_TELEGRAM_ALLOWED_USERS`)

History is kept per task under `/var/lib/glanty/<name>/history`. With
`keepHistory = false` (the default) nothing is saved. The prompt is read from a
file in the store, so quotes and `%` need no escaping.

To check by hand:

```sh
systemctl start glanty-task-morning-brief   # run once now
journalctl -u glanty-task-morning-brief     # the answer and stderr
systemctl list-timers 'glanty-task-*'
```

### Design notes

- **Time zones.** By default the host's time zone applies. Setting an IANA name
  in `services.glanty.timezone` or a task's `timezone` produces
  `OnCalendar=08:00 Asia/Tokyo` and the like. It is not pinned to JST (that
  would break on other hosts). Checked with
  `systemd-analyze calendar "08:00 Asia/Tokyo"`.
- **Failure notifications.** journald is the default; notifications are opt-in.
  Failures are notified from an `OnFailure=` hook, because when the agent itself
  dies (OOM, timeout, VM crash) it cannot notify anyone. So the agent
  (`GLANTY_NOTIFY`) only sends successful answers, and failures are not sent
  twice. Outside systemd, `GLANTY_NOTIFY=failure` makes the agent send failures
  directly.
- **Overlapping runs.** The same task is serialized by `Type=oneshot`; a timer
  firing during a run does not start a second one (that run is skipped). So a
  long task does not block the next one forever, `timeout` (default `30min`)
  sets `TimeoutStartSec`, and a run that exceeds it is killed and marked
  failed. Different tasks run in parallel.
- **Credentials.** No dependency on sops-nix. Pass paths to `NAME=value` files
  as strings in `services.glanty.environmentFiles` (they are not copied into
  the Nix store). How to put them there (sops-nix, agenix, by hand) is up to
  you. The failure hook reads the same files.
- **Registering at runtime.** Besides declarative registration (the NixOS
  module above), the agent can register schedules itself at runtime.
  Scheduling is left to systemd and the agent does not stay resident. See the
  next section.

### Registering at runtime (`schedule_task`)

The model has four tools (`glanty_agent/schedule`, Erlang only). Ask it "do X
every morning at 8" and the agent writes and enables a systemd **user unit**.

| Tool | Role |
| --- | --- |
| `schedule_task` | Register (replaces one with the same name). `name`, `at`, `prompt`, and optionally `timezone`, `notify`, `precheck` |
| `list_schedules` | Registered calendars, prompts and next runs |
| `cancel_schedule` | Cancel. The session is kept |
| `search_schedule_history` | Read past runs (see below) |

- `~/.config/systemd/user/glanty-sched-<name>.timer`: `OnCalendar=`,
  `Persistent=true`, `RandomizedDelaySec=` / `FixedRandomDelay=true` /
  `AccuracySec=1s` (see below)
- `~/.config/systemd/user/glanty-sched-<name>.service`: `Type=oneshot`, starts
  `glanty-agent` with `GLANTY_TASK=sched-<name>`, `TimeoutStartSec=30min`
- `~/.local/share/glanty/schedules/<name>/`: the prompt, the precheck
  (`precheck`, only when given) and the launch script

**Precheck (`precheck`).** For schedules that run often but usually find
nothing changed, you can give a shell command that runs before the model is
called. Its exit code decides:

| Exit code | Meaning |
| --- | --- |
| `0` | There is work. Call the model as usual |
| `1` | Nothing to do. Don't call the model, don't notify, finish successfully (exit 0) |
| anything else | The check itself broke. Don't call the model; fail with that exit code (recorded as a failure in systemd) |

Not "skip on anything non-zero", so that a typo in the command (127) does not
become a schedule that silently never runs. `test`, `[ ]` and `grep -q` return
1 for "no", so they can be used as is (e.g.
`test -n "$(find inbox -newer .seen)"`). Like the prompt, the command is kept in
its own file (`precheck`) and runs in the same working directory as the run,
through `GLANTY_SHELL_WRAPPER` if set (inside the sandbox). Its output stays in
the journal. Schedules without a precheck call the model every time, as before.
Notifications are sent by the agent, so a run whose check broke never reaches
Telegram regardless of `notify` (look at `systemctl --user --failed` and the
journal).

**Spreading firing times.** With `OnCalendar=` alone, schedules that land on
the same minute all start together. At registration, the shortest interval
(period) between the firing times from
`systemd-analyze calendar --iterations=5` is read, and a fifth of the period,
capped at 300 seconds, becomes `RandomizedDelaySec=` (24 seconds for every 2
minutes, 120 seconds for every 10 minutes, 300 seconds for hourly and longer).
With `FixedRandomDelay=true` the delay is fixed per timer, so the period is kept
and only the phase shifts. `AccuracySec=1s` keeps the default one-minute
accuracy from bunching them back onto the same instant. When the period cannot
be read (e.g. it fires only once), there is no delay.

**Survives agent restarts.** Units are written to files rather than created as
transient units (`systemd-run`), and systemd owns the timers, so they keep
working when the bot stops or the host reboots (runs missed while down catch
up once at startup thanks to `Persistent=true`).

**A dedicated session per schedule.** Runs accumulate in the conversation
`sched-<name>` in the same history directory as the agent that registered them
(they do not start from scratch each time). Each run's prompt starts with
`[Scheduled run <name> at 2026-11-12 08:00 JST]`, so the history shows when
each run happened. `search_schedule_history` returns the messages in the
`name` session that contain every word in `query`, newest first (newest
overall without `query`). It can be used from within scheduled runs too, so a
run can compare itself with the previous one. Parts replaced by a summary
during compaction can still be read here in their original form.

**Sandboxing.** The `systemctl` calls used for registration run directly on the
host, not through `GLANTY_SHELL_WRAPPER` (so timers are not created inside the
sandbox). Registered runs, however, inherit `GLANTY_SHELL_WRAPPER` and the
working directory, so runs registered by a sandboxed agent run `run_shell` in
the same sandbox. In environments without `XDG_RUNTIME_DIR`, such as a system
service, `/run/user/<uid>` is used (needed by `systemctl --user`; the user's
manager must be running, i.e. linger is required).

`at` is validated with `systemd-analyze calendar` before being written. The
name, `at` and the time zone are checked against a narrow character set (they
go into unit files). The prompt is read from a separate file, so quotes and `%`
need no escaping.

| Variable | Default | Meaning |
| --- | --- | --- |
| `GLANTY_AGENT_BIN` | `glanty-agent` on `PATH` | The executable to start. Point it at a stable path (a profile, for example) |
| `GLANTY_SCHEDULE_ENV_FILE` | — | A `NAME=value` file the service reads (API keys and so on). If unset, the `systemctl --user` environment is inherited |
| `GLANTY_HISTORY_DIR` | `.glanty` | Where run conversations go. Made absolute and passed on at registration |

Notes:

- Running while logged out needs `loginctl enable-linger`. A warning is shown
  at registration if it is off.
- Inside scheduled runs (when `GLANTY_TASK` is set), `schedule_task` and
  `cancel_schedule` are not offered, to avoid runs multiplying themselves.
  `list_schedules` and `search_schedule_history` are available.
- The NixOS module's `OnFailure=` hook is not used. Notifications are sent by
  the agent itself (`GLANTY_NOTIFY`) according to `notify`, so runs that die
  from OOM or a timeout are not notified.
- Registrations are persistent and the model can write them. The tool
  descriptions tell it to confirm with the user before registering.

### Verification

- `gleam test` (`test/task_test.gleam`: environment parsing, success/failure
  decisions, notification conditions, messages)
- `nix build .#checks.x86_64-linux.glanty-tasks`: boots a VM and checks that
  timers are generated, answers reach journald, each task gets its own history
  directory, and failures reach a fake Telegram. The agent inside the VM is a
  stand-in script that checks how environment variables, the working directory
  and the prompt are passed
- The real agent was run twice against a fake OpenAI-compatible server to check
  that `main.json` does not change (`.claude/skills/verify-glanty-agent`)

## Providers and fallbacks

Point `GLANTY_PROVIDERS_CONFIG` at a JSON file to list the providers to use, in
order. The first provider answers every call. The rest are fallbacks, tried
only when the one before is unavailable. Unavailable means one of three things:
it cannot be reached (DNS, TLS, timeout), 429 (rate limit or usage cap), or
5xx. 400 and 401 are problems with the request itself, so they are not passed
on to a fallback.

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

| Key | Required | Meaning |
| --- | --- | --- |
| `base_url` | yes | API root (up to `/v1`) |
| `model` | yes | Model name |
| `name` | — | Name shown in logs. Defaults to `base_url` |
| `api_key_env` | — | Name of the environment variable holding the key. If left out, the key `none` is sent (for local Ollama). If named but empty, startup fails |
| `api_key_file` | — | Path to a file holding the key (such as sops-nix's `/run/secrets/...`). Surrounding whitespace is trimmed. Cannot be combined with `api_key_env` |
| `headers` | — | An object of extra headers. `x-opencode-session` is added automatically for `opencode.ai` |

The file holds only variable names and file paths, never keys, so it is safe to
keep in the Nix store. On switching to a fallback, one line
`model fallback: <from> (<model>) <reason> -> <fallback> (<model>)` goes to
stderr. If every provider fails, the error joins the reasons in the order they
were tried. Setting `OPENAI_MODEL` (`GLANTY_MODEL`) overrides only the first
provider's model, so one file can be shared by several agents that differ only
in model. The other three, such as `OPENAI_API_KEY`, are ignored.
`GLANTY_MAX_TOKENS` applies to every provider, and `GLANTY_TRIAGE_MODEL` also
affects only the first provider. Fallbacks work with the synchronous driver
(the Erlang CLI, tasks, Telegram and watch). The JavaScript asynchronous driver
(`run_with_fetch`) still uses only the first provider.

## ⛏️ Development

```sh
gleam test --target erlang
gleam test --target javascript
gleam format --check src test
```

The tests never call a real API. The model is a scripted stub, and the tools,
the loop and the formatting are tested as they are.
