#!/usr/bin/env bash
# Build the Goose manual-test UI through the tune package, after packing the
# songs it lists (tools/pack-songs.mjs, which skips what is up to date). Run
# from anywhere; it changes to the project root itself. Override GOOSE to use
# another compiler.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GOOSE_BIN="${GOOSE:-}"
if [[ -z "$GOOSE_BIN" ]]; then
    if command -v goose >/dev/null 2>&1; then
        GOOSE_BIN="$(command -v goose)"
    elif [[ -x "/Users/mikedesaro/goose/build/goose" ]]; then
        GOOSE_BIN="/Users/mikedesaro/goose/build/goose"
    else
        echo "cannot find the goose compiler; set GOOSE=/path/to/goose" >&2
        exit 1
    fi
fi
if [[ ! -x "$GOOSE_BIN" ]]; then
    echo "goose is not executable: $GOOSE_BIN" >&2
    exit 1
fi

node tools/pack-songs.mjs
"$GOOSE_BIN" build examples/tune_ui/tune_ui.goose
echo "built zig-out/bin/tune-ui"
