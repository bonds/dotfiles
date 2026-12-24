#!/usr/bin/env bash
# bench tests — missing-tool exits, the hyperfine command line, the export
# filename, and the nproc/sysctl core-count fallback, against stub binaries.
#
#   bash ~/bin/tests/bench-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BENCH="$ROOT/bin/bench"
T="$(mktemp -d "${TMPDIR:-/tmp}/bench-tests.XXXXXX")" || exit 1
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
expect_log() {
	if grep -qxF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
}

if ! command -v fish >/dev/null 2>&1; then
	echo "SKIP: fish not on PATH"
	exit 0
fi
FISH_BIN="$(command -v fish)"

make_stubs() { # [nproc] [sysctl]
	rm -rf "${T:?}/bin" "${T:?}/home"
	mkdir -p "$T/bin" "$T/home"
	cat >"$T/bin/hyperfine" <<'SH'
#!/bin/sh
for a in "$@"; do
	printf 'arg:%s\n' "$a" >>"$STUB_LOG"
done
SH
	cat >"$T/bin/sysbench" <<'SH'
#!/bin/sh
exit 0
SH
	cat >"$T/bin/date" <<'SH'
#!/bin/sh
printf '202612221234\n'
SH
	cat >"$T/bin/hostname" <<'SH'
#!/bin/sh
printf 'testbox.local\n'
SH
	cat >"$T/bin/nice" <<'SH'
#!/bin/sh
exec "$@"
SH
	chmod +x "$T/bin/hyperfine" "$T/bin/sysbench" "$T/bin/date" "$T/bin/hostname" "$T/bin/nice"
	if [ "${1:-}" = nproc ]; then
		cat >"$T/bin/nproc" <<'SH'
#!/bin/sh
printf '8\n'
SH
		chmod +x "$T/bin/nproc"
	fi
	if [ "${2:-}" = sysctl ]; then
		cat >"$T/bin/sysctl" <<'SH'
#!/bin/sh
printf 'sysctl:%s\n' "$*" >>"$STUB_LOG"
printf '6\n'
SH
		chmod +x "$T/bin/sysctl"
	fi
}

run_bench() { # <path-prefix>
	: >"$T/log"
	out=$(env HOME="$T/home" PATH="$1" STUB_LOG="$T/log" "$FISH_BIN" --no-config "$BENCH" 2>&1)
	rc=$?
}

echo "bench"

# 1. Missing hyperfine exits 1 and names the missing tool.
make_stubs
rm "$T/bin/hyperfine"
run_bench "$T/bin"
expect_rc "missing hyperfine exits 1" 1
expect_out "missing hyperfine is named" "hyperfine is required but it is not installed"

# 2. Missing sysbench exits 2 and names the missing tool.
make_stubs
rm "$T/bin/sysbench"
run_bench "$T/bin"
expect_rc "missing sysbench exits 2" 2
expect_out "missing sysbench is named" "sysbench is required but it is not installed"

# 3. With both tools and nproc, hyperfine gets the two sysbench runs and an
#    export path built from date and hostname.
make_stubs nproc
run_bench "$T/bin"
expect_rc "bench with nproc exits 0" 0
expect_log "passes the warmup count" "arg:--warmup"
expect_log "passes the warmup value" "arg:1"
expect_log "passes the export flag" "arg:--export-json"
expect_log "builds the dated host export path" "arg:$T/home/202612221234-testbox.txt"
expect_log "runs the cpu test" "arg:sysbench --test=cpu    --num-threads=8 --max-requests=100000000 run"
expect_log "runs the memory test" "arg:sysbench --test=memory --num-threads=8 --max-requests=100000000 run"

# 4. Without nproc, sysctl supplies the core count.
make_stubs none sysctl
run_bench "$T/bin"
expect_rc "bench with sysctl fallback exits 0" 0
expect_log "queries sysctl for hw.ncpu" "sysctl:-n hw.ncpu"
expect_log "uses the sysctl core count" "arg:sysbench --test=memory --num-threads=6 --max-requests=100000000 run"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
