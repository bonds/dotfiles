#!/usr/bin/env bash
# capture test suite — the failure-signature pickers behind the shared inbox.
#
# Runs cases against pi's learnings-capture and corrections-capture extensions,
# the opencode memory-capture plugin, and the hermes post_tool_call hook. Every
# case uses a throwaway MEMORY_DIR (or a recorder script) under the system temp
# dir, so the real inbox is never touched.
#
#   bash ~/bin/tests/capture-test.sh
#
# The pi/opencode cases are in capture-test.mjs; bun runs the TS extensions and
# the opencode plugin as they are, with a fake harness around each one. The
# hermes hook is python, so its cases live in hermes-hook-test.py.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

if command -v python3 > /dev/null 2>&1; then
    python3 "$HERE/hermes-hook-test.py" || exit 1
    python3 "$HERE/hermes-brief-hook-test.py" || exit 1
else
    printf 'SKIP  hermes-hook-test: python3 is not on PATH\n'
fi

if ! command -v bun > /dev/null 2>&1; then
    printf 'SKIP  capture-test: bun is not on PATH\n'
    exit 0
fi

exec bun "$HERE/capture-test.mjs"
