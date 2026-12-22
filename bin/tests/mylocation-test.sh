#!/usr/bin/env bash
# mylocation tests — ipinfo success, ip-api fallback, and total failure,
# against stub curl and jq binaries in a throwaway directory.
#
#   bash ~/bin/tests/mylocation-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MYLOCATION="$ROOT/bin/mylocation"
T="$(mktemp -d "${TMPDIR:-/tmp}/mylocation-tests.XXXXXX")" || exit 1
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
expect_no_log() {
	if grep -qF -- "$2" "$T/log"; then bad "$1 — found '$2' in: $(cat "$T/log")"; else ok "$1"; fi
}

mkdir -p "$T/bin"
cat >"$T/bin/curl" <<'SH'
#!/bin/sh
printf 'curl:%s\n' "$*" >>"$STUB_LOG"
case "$*" in
*ipinfo.io*)
	if [ "${STUB_IPINFO:-1}" = 1 ]; then
		printf '{"ip":"203.0.113.9","city":"Testville"}\n'
		exit 0
	fi
	exit 22
	;;
*ip-api.com*)
	if [ "${STUB_IPAPI:-1}" = 1 ]; then
		printf '{"query":"203.0.113.9","city":"Testville"}\n'
		exit 0
	fi
	exit 22
	;;
esac
exit 1
SH
cat >"$T/bin/jq" <<'SH'
#!/bin/sh
printf 'jq:%s\n' "$*" >>"$STUB_LOG"
cat
SH
chmod +x "$T/bin/curl" "$T/bin/jq"

run_mylocation() { # [VAR=value...]
	: >"$T/log"
	out=$(env PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" STUB_LOG="$T/log" "$@" "$MYLOCATION" 2>&1)
	rc=$?
}

echo "mylocation"

# 1. ipinfo.io answers: the JSON goes through jq and ip-api is never called.
run_mylocation
expect_rc "ipinfo success exits 0" 0
expect_out "ipinfo JSON is printed" '"ip":"203.0.113.9"'
expect_log "ipinfo is queried with a timeout" "curl:-sf --max-time 5 https://ipinfo.io"
expect_log "jq formats the ipinfo response" "jq:"
expect_no_log "ip-api is not queried" "ip-api.com"

# 2. ipinfo fails, so the ip-api fallback runs with its projection filter.
run_mylocation STUB_IPINFO=0
expect_rc "ip-api fallback exits 0" 0
expect_log "ipinfo is tried first" "curl:-sf --max-time 5 https://ipinfo.io"
expect_log "ip-api fallback is queried" "curl:-sf --max-time 5 http://ip-api.com/json"
expect_out "fallback JSON is printed" '"query":"203.0.113.9"'
if grep -qF 'jq:{ip: .query' "$T/log"; then
	ok "fallback uses the ip-api projection"
else
	bad "fallback projection missing: $(cat "$T/log")"
fi

# 3. Both endpoints fail: exit 1 and no output.
run_mylocation STUB_IPINFO=0 STUB_IPAPI=0
expect_rc "both endpoints failing exits 1" 1
if [ -z "$out" ]; then
	ok "failure prints nothing"
else
	bad "unexpected output: $out"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
