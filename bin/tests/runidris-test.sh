#!/usr/bin/env bash
# runidris tests — usage/missing-file checks, source caching, shebang removal,
# compile failures and missing output, against stub uname/shasum/idris2.
#
#   bash ~/bin/tests/runidris-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
RUNIDRIS="$ROOT/bin/runidris"
T="$(mktemp -d "${TMPDIR:-/tmp}/runidris-tests.XXXXXX")" || exit 1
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
	if grep -qF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
}
expect_no_log() {
	if grep -qF -- "$2" "$T/log"; then bad "$1 — found '$2' in: $(cat "$T/log")"; else ok "$1"; fi
}

mkdir -p "$T/bin"
cat >"$T/bin/uname" <<'SH'
#!/bin/sh
printf 'Darwin\n'
SH
cat >"$T/bin/shasum" <<'SH'
#!/bin/sh
sum=$(cksum "$1" | awk '{print $1}')
printf '%s  %s\n' "$sum" "$1"
SH
cat >"$T/bin/idris2" <<'SH'
#!/bin/sh
printf 'idris2' >>"$STUB_LOG"
for a in "$@"; do printf ' <%s>' "$a" >>"$STUB_LOG"; done
printf '\n' >>"$STUB_LOG"
printf 'source-start\n' >>"$STUB_LOG"
cat "$1" >>"$STUB_LOG"
printf '\nsource-end\n' >>"$STUB_LOG"
outdir=
out=
while [ $# -gt 0 ]; do
	case "$1" in
	--output-dir)
		outdir=$2
		shift 2
		;;
	--output)
		out=$2
		shift 2
		;;
	*) shift ;;
	esac
done
if [ "${STUB_IDRIS_RC:-0}" -eq 0 ] && [ "${STUB_IDRIS_NO_OUTPUT:-0}" != 1 ]; then
	cat >"$outdir/$out" <<'EXE'
#!/bin/sh
printf 'ran-args:'
for a in "$@"; do printf ' <%s>' "$a"; done
printf '\n'
EXE
	chmod +x "$outdir/$out"
fi
exit "${STUB_IDRIS_RC:-0}"
SH
chmod +x "$T/bin/uname" "$T/bin/shasum" "$T/bin/idris2"

# The temp directory has a space in its name so quoting mistakes surface.
TEMP_DIR="$T/temp space"
PROG="$T/my prog.idr"
cat >"$PROG" <<'IDR'
#!/usr/bin/env runidris
module Main
-- keep this runidris mention
main : IO ()
main = putStrLn "hi"
IDR

run_runidris() { # args...; STUB_* variables come from the caller
	: >"$T/log"
	out=$(env TEMP="$TEMP_DIR" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
		STUB_LOG="$T/log" \
		STUB_IDRIS_RC="${STUB_IDRIS_RC:-0}" \
		STUB_IDRIS_NO_OUTPUT="${STUB_IDRIS_NO_OUTPUT:-0}" \
		"$RUNIDRIS" "$@" 2>&1)
	rc=$?
}

echo "runidris"

# 1. No arguments and missing files fail with useful messages.
run_runidris
expect_rc "no arguments exits 2" 2
expect_out "no arguments prints usage" "usage: runidris <file> [args...]"
run_runidris "$T/no-such-file.idr"
expect_rc "missing source exits 1" 1
expect_out "missing source is named" "not found"

# 2. First run compiles, strips only the shebang, and forwards args.
run_runidris "$PROG" alpha "two words"
expect_rc "first run exits 0" 0
expect_out "compiled program receives the shifted args" "ran-args: <alpha> <two words>"
expect_log "compiles with the contrib package" "<--package> <contrib>"
expect_log "uses the quoted temp directory" "$TEMP_DIR/runidris/runidris-"
expect_no_log "the shebang line is removed" '#!/usr/bin/env runidris'
expect_log "later lines mentioning runidris are kept" "-- keep this runidris mention"

# 3. Second run reuses the cached executable instead of compiling again.
: >"$T/log"
out=$(env TEMP="$TEMP_DIR" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
	STUB_LOG="$T/log" "$RUNIDRIS" "$PROG" beta 2>&1)
rc=$?
expect_rc "cached run exits 0" 0
expect_out "cached program receives its args" "ran-args: <beta>"
if grep -q '^idris2' "$T/log"; then
	bad "second run recompiled: $(cat "$T/log")"
else
	ok "second run uses the cached executable"
fi

# 4. A failed compile propagates idris2's status.
rm -rf "$TEMP_DIR"
STUB_IDRIS_RC=7 run_runidris "$PROG"
expect_rc "failed compile exits with idris2's status" 7

# 5. A successful compile that produces no executable is an error, not success.
rm -rf "$TEMP_DIR"
STUB_IDRIS_NO_OUTPUT=1 run_runidris "$PROG"
expect_rc "missing compiled output exits 1" 1
expect_out "missing compiled output is explained" "compilation did not produce"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
