#!/usr/bin/env bash
# photo-export-grant-check tests — requirement extraction, TCC row matching and
# the "never block a build" early exits, against a throwaway HOME and stubbed
# codesign/csreq/sqlite3/xxd.
#
#   bash ~/bin/tests/photo-export-grant-check-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
GRANT="$ROOT/bin/photo-export-grant-check"
T="$(mktemp -d "${TMPDIR:-/tmp}/photo-export-grant-tests.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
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

setup() {
	rm -rf "${T:?}/home" "${T:?}/bin" "${T:?}/log"
	mkdir -p "$T/home/Applications/Home Manager Apps/photo-export.app" \
		"$T/home/Library/Application Support/com.apple.TCC" "$T/bin" "$T/log"
	: >"$T/home/Library/Application Support/com.apple.TCC/TCC.db"
	cat >"$T/bin/codesign" <<'SH'
#!/bin/sh
printf 'codesign %s\n' "$*" >>"$TOOL_LOG"
printf '%s\n' "${STUB_REQ:-# designated => identifier \"com.ggr.photo-export\"}"
exit "${STUB_CODESIGN_RC:-0}"
SH
	cat >"$T/bin/csreq" <<'SH'
#!/bin/sh
printf 'csreq %s\n' "$*" >>"$TOOL_LOG"
if [ "${STUB_CSREQ_RC:-0}" -ne 0 ]; then exit "$STUB_CSREQ_RC"; fi
# The real csreq writes a binary blob; xxd is stubbed, so any bytes will do.
printf 'REQ' >"$4"
exit 0
SH
	cat >"$T/bin/sqlite3" <<'SH'
#!/bin/sh
printf 'sqlite3 %s\n' "$*" >>"$TOOL_LOG"
if [ "${STUB_SQL_FAIL:-0}" = 1 ]; then exit 1; fi
if [ "${STUB_NO_ROW:-0}" = 1 ]; then exit 0; fi
printf '%s %s\n' "${STUB_AUTH:-2}" "${STUB_HAVE-aabbccdd}"
exit 0
SH
	cat >"$T/bin/xxd" <<'SH'
#!/bin/sh
if [ "${STUB_XXD_FAIL:-0}" = 1 ]; then exit 1; fi
printf '%s\n' "${STUB_WANT_HEX:-AABBCCDD}"
exit 0
SH
	chmod +x "$T/bin/codesign" "$T/bin/csreq" "$T/bin/sqlite3" "$T/bin/xxd"
	: >"$T/log/tools"
}

run_check() { # [VAR=value...]
	out=$(env HOME="$T/home" PATH="$T/bin:$PATH" TOOL_LOG="$T/log/tools" \
		PHOTO_EXPORT_CSREQ="$T/bin/csreq" "$@" "$GRANT" 2>&1)
	rc=$?
}

echo "photo-export-grant-check"

# 1. Matching grant (codesign reports a derived requirement with "# " prefix).
setup
run_check
expect_rc "matching grant passes" 0
if [ -z "$out" ]; then ok "matching grant is quiet" ; else bad "unexpected output: $out"; fi
if grep -qF "service='kTCCServicePhotos' and client='com.ggr.photo-export'" "$T/log/tools"; then
	ok "queries the Photos service for the bundle id"
else
	bad "unexpected sqlite3 call: $(cat "$T/log/tools")"
fi
if grep -q '^csreq -r ' "$T/log/tools"; then
	ok "compiles the designated requirement"
else
	bad "csreq not called: $(cat "$T/log/tools")"
fi

# 2. App not installed is not an error and does not query TCC.
setup
rm -rf "$T/home/Applications/Home Manager Apps/photo-export.app"
run_check
expect_rc "missing app is skipped" 0
if [ -s "$T/log/tools" ]; then
	bad "tools ran without an app: $(cat "$T/log/tools")"
else
	ok "no tools run without an app"
fi

# 3. Missing TCC database is not checkable here.
setup
rm "$T/home/Library/Application Support/com.apple.TCC/TCC.db"
run_check
expect_rc "missing TCC db is skipped" 0
if [ -s "$T/log/tools" ]; then
	bad "tools ran without a TCC db: $(cat "$T/log/tools")"
else
	ok "no tools run without a TCC db"
fi

# 4. No designated requirement in the signature is not checkable.
setup
run_check STUB_REQ='cdhash H"deadbeef"'
expect_rc "missing designated requirement is skipped" 0
if grep -q '^csreq ' "$T/log/tools"; then
	bad "csreq ran without a designated requirement"
else
	ok "csreq skipped without a designated requirement"
fi

# 5. csreq failure is not checkable.
setup
run_check STUB_CSREQ_RC=1
expect_rc "csreq failure is skipped" 0

# 6. Empty compiled requirement is skipped.
setup
run_check STUB_XXD_FAIL=1
expect_rc "unreadable compiled requirement is skipped" 0

# 7. No TCC row for the bundle.
setup
run_check STUB_NO_ROW=1
expect_rc "missing grant row fails" 1
expect_out "missing row is reported" "no Photos grant recorded for com.ggr.photo-export"
expect_out "missing row suggests a fix" "click Allow"

# 8. An unreadable TCC query is not checkable here.
setup
run_check STUB_SQL_FAIL=1
expect_rc "sqlite3 failure is skipped" 0

# 9. Grant present but not allowed.
setup
run_check STUB_AUTH=0
expect_rc "denied grant fails" 1
expect_out "auth value is reported" "not allowed (auth_value=0)"

# 10. Recorded requirement is for a different build.
setup
run_check STUB_HAVE=deadbeef
expect_rc "mismatched requirement fails" 1
expect_out "mismatch is reported" "pinned to a different build"

# 11. Empty recorded csreq cannot be judged; stay quiet.
setup
run_check STUB_HAVE=
expect_rc "empty recorded requirement is skipped" 0
if [ -z "$out" ]; then ok "empty recorded requirement is quiet"; else bad "unexpected output: $out"; fi

# 12. Explicit (bare, no "# ") designated requirement still matches.
setup
run_check STUB_REQ='designated => identifier "com.ggr.photo-export"'
expect_rc "bare designated requirement passes" 0

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
