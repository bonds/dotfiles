#!/usr/bin/env bash
# wifi_qrcode tests — prompts and the exact WiFi QR payload handed to qrencode,
# against a stub qrencode in a throwaway directory.
#
#   bash ~/bin/tests/wifi-qrcode-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WIFI="$ROOT/bin/wifi_qrcode"
T="$(mktemp -d "${TMPDIR:-/tmp}/wifi-qrcode-tests.XXXXXX")" || exit 1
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
cat >"$T/bin/qrencode" <<'SH'
#!/bin/sh
for a in "$@"; do
	printf 'arg:%s\n' "$a" >>"$STUB_LOG"
done
SH
chmod +x "$T/bin/qrencode"

run_wifi() { # <ssid> <password>
	: >"$T/log"
	out=$(printf '%s\n%s\n' "$1" "$2" | env PATH="$T/bin:/usr/bin:/bin" STUB_LOG="$T/log" "$WIFI" 2>&1)
	rc=$?
}

echo "wifi_qrcode"

# 1. It asks for both fields and passes the standard WPA QR payload.
run_wifi MyNet secretpass
expect_rc "happy path exits 0" 0
expect_out "asks for the SSID" "What is the SSID?"
expect_out "asks for the password" "What is the password?"
expect_log "passes the type flag" "arg:-t"
expect_log "passes utf8 output" "arg:utf8"
expect_log "passes the WPA payload" "arg:WIFI:T:WPA;S:MyNet;P:secretpass;"

# 2. Spaces and punctuation survive as a single argument.
run_wifi "Home Net" "p@ss word"
expect_rc "spaced credentials exit 0" 0
expect_log "spaced payload stays one argument" "arg:WIFI:T:WPA;S:Home Net;P:p@ss word;"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
