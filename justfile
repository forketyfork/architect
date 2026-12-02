default:
    @just --list

# Prefetch the eager build dependencies; lazy ones are fetched on first build.
# `zig fetch` is not used: Zig 0.17 caches a tarball it cannot read back
# (https://codeberg.org/ziglang/zig/issues/37053).
setup:
    zig build --fetch

build:
    zig build

test:
    zig build test
    python3 -m unittest discover -s scripts -p 'test_*.py'

run *args:
    zig build run -- {{args}}

run-release *args:
    zig build run -Doptimize=ReleaseFast -- {{args}}

lint:
    #!/usr/bin/env bash
    set -euo pipefail

    sh_files=()
    while IFS= read -r -d '' file; do
        sh_files+=("$file")
    done < <(find scripts -type f -name '*.sh' -print0)
    while IFS= read -r -d '' file; do
        sh_files+=("$file")
    done < <(find .air/cloud -type f -name '*.sh' -print0)
    if [ -f scripts/verify-setup.sh ]; then
        sh_files+=("scripts/verify-setup.sh")
    fi
    if [ ${#sh_files[@]} -ne 0 ]; then
        shellcheck "${sh_files[@]}"
    fi

    py_files=()
    while IFS= read -r -d '' file; do
        py_files+=("$file")
    done < <(find scripts -type f -name '*.py' -print0)
    if [ ${#py_files[@]} -ne 0 ]; then
        ruff check "${py_files[@]}"
    fi

    ./scripts/check-test-registry.sh
    ./scripts/check-unchecked-utf8.sh

    zig fmt --check src/

    zig build lint

ci: build test lint
