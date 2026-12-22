#!/usr/bin/env bash
# run-timeout-test.sh — bin/tests/run kills a hung suite and reports a timeout.
#
# Copies bin/tests/run into a throwaway tree and runs only a fixture mem-test.sh,
# so no real suite is invoked.
#
#   bash ~/bin/tests/run-timeout-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
RUN_SRC="$ROOT/bin/tests/run"
T="$(mktemp -d "${TMPDIR:-/tmp}/run-timeout-tests.XXXXXX")" || exit 1
trap 'rm -rf "${T:?}"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

setup() {
	rm -rf "${T:?}/tree"
	mkdir -p "$T/tree/bin/tests"
	cp "$RUN_SRC" "$T/tree/bin/tests/run"
	chmod +x "$T/tree/bin/tests/run"
}

echo "run-timeout"

# 1. A passing suite still passes under the timeout wrapper.
setup
cat >"$T/tree/bin/tests/mem-test.sh" <<'SH'
#!/usr/bin/env bash
echo "fixture suite passed"
exit 0
SH
chmod +x "$T/tree/bin/tests/mem-test.sh"
out=$(TESTS_TIMEOUT=5 "$T/tree/bin/tests/run" mem-test.sh 2>&1)
rc=$?
[ "$rc" -eq 0 ] && ok "passing suite exits 0" || bad "passing suite failed (exit $rc): $out"
case "$out" in
*"fixture suite passed"*"mem-test.sh: PASS"*) ok "passing suite output is reported" ;;
*) bad "unexpected passing output: $out" ;;
esac

# 2. A hung suite is killed after the limit and reported as a timeout.
setup
cat >"$T/tree/bin/tests/mem-test.sh" <<'SH'
#!/usr/bin/env bash
echo "fixture suite starting"
sleep 30
SH
chmod +x "$T/tree/bin/tests/mem-test.sh"
start=$SECONDS
out=$(TESTS_TIMEOUT=1 "$T/tree/bin/tests/run" mem-test.sh 2>&1)
rc=$?
elapsed=$((SECONDS - start))
[ "$rc" -eq 1 ] && ok "hung suite fails the run (exit 1)" || bad "hung suite exited $rc: $out"
case "$out" in
*"mem-test.sh: FAIL (timeout after 1s)"*) ok "timeout is named and timed" ;;
*) bad "no timeout summary: $out" ;;
esac
case "$out" in
*"failed: mem-test.sh"*) ok "timed-out suite is in the failed list" ;;
*) bad "no failed list: $out" ;;
esac
if [ "$elapsed" -le 5 ]; then
	ok "hung suite was killed promptly (${elapsed}s)"
else
	bad "hung suite took ${elapsed}s to kill"
fi

# 3. An invalid TESTS_TIMEOUT is rejected before running anything.
setup
out=$(TESTS_TIMEOUT=0 "$T/tree/bin/tests/run" mem-test.sh 2>&1)
rc=$?
[ "$rc" -eq 2 ] && ok "zero TESTS_TIMEOUT exits 2" || bad "zero timeout exited $rc: $out"
case "$out" in
*"TESTS_TIMEOUT must be a positive integer"*) ok "invalid timeout is named" ;;
*) bad "no invalid timeout message: $out" ;;
esac

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
