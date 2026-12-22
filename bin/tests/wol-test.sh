#!/usr/bin/env bash
# wol tests — the magic packet bytes, broadcast target and missing-MAC usage,
# against a stub socat in a throwaway directory.
#
#   bash ~/bin/tests/wol-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WOL="$ROOT/bin/wol"
T="$(mktemp -d "${TMPDIR:-/tmp}/wol-tests.XXXXXX")" || exit 1
trap 'rm -rf "${T:?}"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
expect_rc() {
	if [ "$rc" -eq "$2" ]; then ok "$1 (exit $2)"; else bad "$1 (exit $rc, want $2): $out"; fi
}
expect_out() {
	if printf '%s' "$out" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — no '$2' in: $out"; fi
}
expect_log() {
	if grep -qxF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
}

mkdir -p "$T/bin"
cat >"$T/bin/socat" <<'SH'
#!/bin/sh
printf 'args:%s\n' "$*" >>"$STUB_LOG"
cat >"$STUB_PAYLOAD"
SH
chmod +x "$T/bin/socat"

run_wol() { # [mac...]
	: >"$T/log"
	: >"$T/payload"
	out=$(env PATH="$T/bin:/usr/bin:/bin" STUB_LOG="$T/log" STUB_PAYLOAD="$T/payload" "$WOL" "$@" 2>&1)
	rc=$?
}

echo "wol"

# 1. The packet is 6 x ff followed by the MAC 16 times, sent to the broadcast target.
run_wol aa:bb:cc:dd:ee:ff
expect_rc "valid MAC exits 0" 0
expect_log "targets UDP broadcast port 4000" "args:- UDP-DATAGRAM:255.255.255.255:4000,broadcast"
bytes=$(wc -c <"$T/payload" | tr -d ' ')
if [ "$bytes" = 102 ]; then
	ok "payload is 102 bytes"
else
	bad "payload is $bytes bytes, want 102"
fi
expected="ffffffffffff"
for _ in {1..16}; do
	expected+="aabbccddeeff"
done
got=$(od -An -tx1 -v "$T/payload" | tr -d ' \n')
if [ "$got" = "$expected" ]; then
	ok "payload is the magic packet for the MAC"
else
	bad "payload mismatch: $got"
fi

# 2. A missing MAC is rejected with usage before socat runs.
run_wol
if [ "$rc" -ne 0 ]; then
	ok "missing MAC exits nonzero"
else
	bad "missing MAC exited 0"
fi
expect_out "missing MAC prints usage" "usage: wol <mac>"
if [ -s "$T/log" ]; then
	bad "socat ran without a MAC: $(cat "$T/log")"
else
	ok "socat is not invoked without a MAC"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
