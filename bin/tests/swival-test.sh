#!/usr/bin/env bash
# swival tests — key injection, existing-key precedence and the missing-binary
# error, against a stub real binary and fixture key file.
#
#   bash ~/bin/tests/swival-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SWIVAL="$ROOT/bin/swival"
T="$(mktemp -d "${TMPDIR:-/tmp}/swival-tests.XXXXXX")" || exit 1
trap 'rm -rf "${T:?}"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
expect_rc() {
	if [ "$rc" -eq "$2" ]; then ok "$1 (exit $2)"; else bad "$1 (exit $rc, want $2): $out"; fi
}
expect_log() {
	if grep -qxF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
}

setup() {
	rm -rf "${T:?}/bin" "${T:?}/home"
	mkdir -p "$T/bin" "$T/home"
	printf 'sk-from-agenix\n' >"$T/key"
	: >"$T/log"
	cat >"$T/bin/swival-real" <<'SH'
#!/bin/sh
printf 'args:%s\n' "$*" >>"$STUB_LOG"
printf 'key:%s\n' "${OPENAI_API_KEY-<unset>}" >>"$STUB_LOG"
exit 0
SH
	chmod +x "$T/bin/swival-real"
}

run_swival() { # [VAR=value...] -- args...
	out=$(env -u OPENAI_API_KEY HOME="$T/home" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
		STUB_LOG="$T/log" SWIVAL_BIN="$T/bin/swival-real" SWIVAL_KEY_FILE="$T/key" \
		"$@" "$SWIVAL" hello "two words" --flag 2>&1)
	rc=$?
}

echo "swival"

# 1. The wrapper injects the agenix key and passes every argument through.
setup
run_swival
expect_rc "wrapper exits with the real binary's status" 0
expect_log "arguments are forwarded" "args:hello two words --flag"
expect_log "key is read from the key file" "key:sk-from-agenix"

# 2. An explicit OPENAI_API_KEY wins over the agenix key.
setup
run_swival OPENAI_API_KEY=sk-existing
expect_rc "existing key passes through" 0
expect_log "existing key is not overwritten" "key:sk-existing"

# 3. A missing key file leaves the environment alone.
setup
run_swival SWIVAL_KEY_FILE="$T/missing-key"
expect_rc "missing key file still runs swival" 0
expect_log "missing key leaves OPENAI_API_KEY unset" "key:<unset>"

# 4. Missing real binary is a clear 127.
setup
run_swival SWIVAL_BIN="$T/bin/missing-swival"
expect_rc "missing real binary exits 127" 127
case "$out" in
*"no swival binary found"*) ok "missing binary is named" ;;
*) bad "no missing-binary message: $out" ;;
esac

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
