# Tasks for the glanty monorepo. Runs test / lint across every package.
# The Erlang / Node toolchains come from the flake.nix dev shell, so run
# these inside that shell, e.g. `nix develop -c just test`.

# Package directory names. glanty_otp is pinned to target = "erlang", so it is
# left out of the JavaScript-target tests (the `one` recipe does the same).
all_packages := 'glanty glanty_value glanty_mcp glanty_llm glanty_agent glanty_connectors'
js_packages := 'glanty glanty_value glanty_mcp glanty_llm glanty_agent glanty_connectors'
erlang_only_packages := 'glanty_otp'

default:
    @just --list

# gleam test for every package (Erlang target)
[group('test')]
test:
    #!/bin/sh
    set -e
    for pkg in {{ all_packages }} {{ erlang_only_packages }}; do
        echo "==> gleam test (erlang): $pkg"
        (cd packages/$pkg && gleam test --target erlang)
    done

# gleam test for every package (JavaScript target), except Erlang-only packages
[group('test')]
test-js:
    #!/bin/sh
    set -e
    for pkg in {{ js_packages }}; do
        echo "==> gleam test (javascript): $pkg"
        (cd packages/$pkg && gleam test --target javascript)
    done

# Run tests on both targets
[group('test')]
test-all: test test-js

# gleam format --check for every package
[group('lint')]
fmt-check:
    #!/bin/sh
    set -e
    for pkg in {{ all_packages }} {{ erlang_only_packages }}; do
        echo "==> gleam format --check: $pkg"
        (cd packages/$pkg && gleam format --check src test)
    done

# Lint every package with glinter (same as bin/lint)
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

# Run format check, tests and lints, in the same order as CI
[group('ci')]
ci: fmt-check test-all lint

# Run everything for a single package, e.g. just one glanty_llm
[group('dev')]
one pkg:
    #!/bin/sh
    set -e
    cd packages/{{ pkg }}
    echo "==> gleam format --check"
    gleam format --check src test
    echo "==> gleam test (erlang)"
    gleam test --target erlang
    if [ "{{ pkg }}" != "glanty_otp" ]; then
        echo "==> gleam test (javascript)"
        gleam test --target javascript
    fi
    echo "==> glinter"
    (cd ../glanty_agent && gleam run -m glinter -- --project ../{{ pkg }})
