#!/bin/sh
# Frozen acceptance suite for the chrome-devtools recording guard
# (bin/ae-browser-rec-guard.mjs). Author rguard-rev; oracle and case list in
# tests/browser-rec-guard/README.md. Offline: a fake npx runs a scripted
# chrome-devtools-mcp peer, no browser starts and nothing contacts :9222.
# REC_GUARD_ROOT overrides the repository root under test.
set -eu

HERE=$(CDPATH='' cd -- "$(dirname "$0")" && pwd -P)
ROOT=${REC_GUARD_ROOT:-$(CDPATH='' cd -- "$HERE/.." && pwd -P)}

if ! command -v node >/dev/null 2>&1; then
    # A required gate sets REC_GUARD_REQUIRE_NODE=1 so a missing Node fails.
    if [ "${REC_GUARD_REQUIRE_NODE:-0}" = 1 ]; then
        printf '%s\n' 'FAIL: node is not on PATH and REC_GUARD_REQUIRE_NODE=1' >&2
        exit 1
    fi
    printf '%s\n' 'SKIP: node is not on PATH; the recording guard needs Node (0 cases ran)'
    exit 0
fi

exec node "$HERE/browser-rec-guard/acceptance.mjs" "$ROOT"
