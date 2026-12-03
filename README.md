<div align="center">

![Last commit](https://img.shields.io/github/last-commit/Comamoca/glanty?style=flat-square)
![Repository Stars](https://img.shields.io/github/stars/Comamoca/glanty?style=flat-square)
![Issues](https://img.shields.io/github/issues/Comamoca/glanty?style=flat-square)
![Open Issues](https://img.shields.io/github/issues-raw/Comamoca/glanty?style=flat-square)
![Bug Issues](https://img.shields.io/github/issues/Comamoca/glanty/bug?style=flat-square)

<img src="https://emoji2svg.comamoca.dev/api/🦊" alt="eyecatch" height="100">

# glanty

AI Agent framework build on Gleam

</div>

## 🚀 How to use

```sh
cd packages/glanty_agent
export OPENAI_API_KEY=...
export OPENAI_API_BASE=https://opencode.ai/zen/go/v1   # default
gleam run                                      # interactive agent
gleam run -- "Add the numbers from 1 to 10"    # run once
gleam run --target javascript -- "same question"
```

- Conversation history is saved under `.glanty/` and restored on the next start. `/new` resets it, `/help` lists commands, `/exit` quits
- Built-in tools are `list_files`, `read_file`, `write_file` and `run_shell`. Shell commands run with the permissions of the user who started the agent
- The default model is `opencode-go/deepseek-v4.1-flash`. `GLANTY_PROVIDERS_CONFIG` lets you list fallback providers
- Put a `.glanty/mcp.json` (same format as Claude Desktop / Claude Code) in place and the MCP servers' tools are added as `mcp__<server>__<tool>`
- To run as a Telegram bot, set `GLANTY_TELEGRAM_TOKEN` and `GLANTY_TELEGRAM_ALLOWED_USERS` (required) and run `gleam run -m glanty_agent/frontend/telegram`
- With `GLANTY_TASK=<name>` the agent runs unattended in task mode and reports success through its exit code. Results can be sent to Telegram

An example that needs no model (a mock model, no network) lives in `packages/glanty`.

```sh
cd packages/glanty && gleam run
```

See [packages/glanty_agent/README.md](packages/glanty_agent/README.md) for the full list of environment variables and features.

## ⬇️  Install

No binaries are distributed. Build from source.

With Nix, build from the flake. This installs `glanty-agent` (the CLI) and `glanty-telegram` (the Telegram bot together with the scheduled-task server).

```sh
nix build github:Comamoca/glanty
./result/bin/glanty-agent
```

On NixOS, `nixosModules.glanty-tasks` declares scheduled tasks as a service and a timer each.

```nix
{
  imports = [ glanty.nixosModules.glanty-tasks ];
  services.glanty.tasks.morning-brief = {
    at = "08:00";
    prompt = "Check today's schedule and deadlines and summarize them briefly";
  };
}
```

Without Nix, install Gleam, Erlang/OTP and Node.js, then run `gleam run` in `packages/glanty_agent`.

## ⛏️   Development

```sh
# The flake's dev shell provides the Erlang / Node / Gleam toolchain
nix develop            # entered automatically via .envrc if you use direnv

nix develop -c just test      # gleam test for every package (Erlang)
nix develop -c just test-js   # gleam test for every package (JavaScript)
nix develop -c just lint-all  # format --check + glinter
nix develop -c just ci        # all tests and lints
nix develop -c just one glanty_llm   # one package, both targets + lint
```
## 📝 Todo

- [ ] Support fallback providers in the JavaScript async driver (`run_with_fetch`)
- [ ] Support MCP resources, prompts and sampling (only tools for now)

## 📜 License

[MIT](LICENSE)

### 🧩 Modules

| Package | Description |
| --- | --- |
| [glanty](packages/glanty) | The loop and public data types. Depends only on `gleam_stdlib` |
| [glanty_value](packages/glanty_value) | A JSON value tree that carries the core's string schemas onto real protocols |
| [glanty_llm](packages/glanty_llm) | A sans-IO OpenAI-compatible Chat Completions client and its transports |
| [glanty_mcp](packages/glanty_mcp) | A sans-IO MCP client. Tools only |
| [glanty_connectors](packages/glanty_connectors) | Sans-IO connectors for GitHub, Google Calendar / Tasks, Spotify and more |
| [glanty_otp](packages/glanty_otp) | An Erlang driver that runs each request in its own process |
| [glanty_agent](packages/glanty_agent) | A ready-to-run agent: CLI, REPL, Telegram bot and scheduled tasks |

Dependencies point one way.

```
glanty_agent ──→ glanty_llm        ──→ glanty, glanty_value
             ├─→ glanty_mcp        ──→ glanty, glanty_value
             ├─→ glanty_connectors ──→ glanty_llm
             ├─→ glanty_value      ──→ (gleam_json only)
             └─→ glanty_otp        ──→ glanty
```

The loop (`glanty`) is a pure state machine with no function values, and it never calls the model or tools itself.
It returns what it wants done next as a `Want`, and a driver (the synchronous `glanty/runtime`,
JavaScript promises, or OTP processes) carries it out and feeds the result back.
That is why `glanty` contains neither HTTP nor JSON, and `gleam add glanty` pulls in nothing but `gleam_stdlib`.

## 👏 Affected projects

- [Lustre](https://github.com/lustre-labs/lustre) — the model for pushing side effects out as Effects
- [The Elm Architecture](https://guide.elm-lang.org/architecture/)

## 💕 Special Thanks

- [Gleam](https://gleam.run/) and Erlang/OTP
- [gleam_json](https://github.com/gleam-lang/json), [gleam_otp](https://github.com/gleam-lang/otp), [gleam_erlang](https://github.com/gleam-lang/erlang), [gleam_javascript](https://github.com/gleam-lang/javascript), [gleam_crypto](https://github.com/gleam-lang/crypto)
- [storail](https://github.com/lpil/storail), [simplifile](https://github.com/bcpeinhardt/simplifile), [filepath](https://github.com/lpil/filepath), [envoy](https://github.com/lpil/envoy), [argv](https://github.com/lpil/argv)
- [gleeunit](https://github.com/lpil/gleeunit), [glinter](https://hex.pm/packages/glinter)
- [gleam2nix](https://git.isincredibly.gay/srxl/gleam2nix), [deploy-rs](https://github.com/serokell/deploy-rs)
