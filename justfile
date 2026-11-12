# glanty モノレポのタスク集。各パッケージの test / lint をまとめて回す。
# Erlang / Node のツールチェインは flake.nix の dev shell で供給されるので
# `nix develop -c just test` のように shell の中で実行すること。

# package ディレクトリ名のリスト。glanty_otp だけが target = "erlang" 固定なので
# JS ターゲットの matrix からは外す（CI の test-erlang-only と同じ割り振り）。
all_packages := 'glanty glanty_value glanty_mcp glanty_llm glanty_agent glanty_connectors'
js_packages := 'glanty glanty_value glanty_mcp glanty_llm glanty_agent glanty_connectors'
erlang_only_packages := 'glanty_otp'

default:
    @just --list

# 全パッケージの gleam test（Erlang ターゲット）
[group('test')]
test:
    #!/bin/sh
    set -e
    for pkg in {{ all_packages }} {{ erlang_only_packages }}; do
        echo "==> gleam test (erlang): $pkg"
        (cd packages/$pkg && gleam test --target erlang)
    done

# 全パッケージの gleam test（JavaScript ターゲット）。erlang 専用パッケージを除く
[group('test')]
test-js:
    #!/bin/sh
    set -e
    for pkg in {{ js_packages }}; do
        echo "==> gleam test (javascript): $pkg"
        (cd packages/$pkg && gleam test --target javascript)
    done

# 両ターゲットの test をまとめて実行
[group('test')]
test-all: test test-js

# 全パッケージの gleam format --check
[group('lint')]
fmt-check:
    #!/bin/sh
    set -e
    for pkg in {{ all_packages }} {{ erlang_only_packages }}; do
        echo "==> gleam format --check: $pkg"
        (cd packages/$pkg && gleam format --check src test)
    done

# glinter で全パッケージを lint（bin/lint と同じ内容）
[group('lint')]
lint:
    #!/bin/sh
    set -e
    root=$(pwd)
    cd packages/glanty_agent
    for pkg in {{ all_packages }} {{ erlang_only_packages }}; do
        echo "==> glinter: $pkg"
        gleam run -m glinter -- --project "$root/packages/$pkg" "$@"
    done

# format --check + glinter
[group('lint')]
lint-all: fmt-check lint

# test と lint を全部回す。CI と同じ内容
[group('ci')]
ci: test-all lint-all

# 1 パッケージだけ回す。例: just one glanty_llm
[group('dev')]
one pkg:
    #!/bin/sh
    set -e
    cd packages/{{ pkg }}
    echo "==> gleam test (erlang)"
    gleam test --target erlang
    if [ "{{ pkg }}" != "glanty_otp" ]; then
        echo "==> gleam test (javascript)"
        gleam test --target javascript
    fi
    echo "==> gleam format --check"
    gleam format --check src test
    echo "==> glinter"
    (cd ../glanty_agent && gleam run -m glinter -- --project ../{{ pkg }})
