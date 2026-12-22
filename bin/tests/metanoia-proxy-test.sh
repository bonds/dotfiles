#!/usr/bin/env bash
# metanoia-proxy tests — local vs away probing, the wake path and the final
# nc/ssh connection, against stub network tools in a throwaway HOME.
#
#   bash ~/bin/tests/metanoia-proxy-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROXY="$ROOT/bin/metanoia-proxy"
T="$(mktemp -d "${TMPDIR:-/tmp}/metanoia-proxy-tests.XXXXXX")" || exit 1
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

mkdir -p "$T/bin" "$T/home/bin"
cat >"$T/bin/timeout" <<'SH'
#!/bin/sh
printf 'timeout:%s\n' "$*" >>"$STUB_LOG"
exit "${STUB_AT_HOME:-0}"
SH
cat >"$T/bin/nc" <<'SH'
#!/bin/sh
printf 'nc:%s\n' "$*" >>"$STUB_LOG"
case " $* " in
*" -z "*)
	count=$(cat "$STUB_STATE" 2>/dev/null || echo 0)
	if [ "$count" -lt "${STUB_FAIL_COUNT:-0}" ]; then
		echo $((count + 1)) >"$STUB_STATE"
		exit 1
	fi
	exit 0
	;;
esac
exit 0
SH
cat >"$T/bin/ssh" <<'SH'
#!/bin/sh
printf 'ssh:%s\n' "$*" >>"$STUB_LOG"
case " $* " in
*" nc -z "*)
	count=$(cat "$STUB_STATE" 2>/dev/null || echo 0)
	if [ "$count" -lt "${STUB_FAIL_COUNT:-0}" ]; then
		echo $((count + 1)) >"$STUB_STATE"
		exit 1
	fi
	exit 0
	;;
esac
exit 0
SH
cat >"$T/bin/sleep" <<'SH'
#!/bin/sh
printf 'sleep:%s\n' "$*" >>"$STUB_LOG"
SH
cat >"$T/home/bin/athome" <<'SH'
#!/bin/sh
exit "${STUB_AT_HOME:-0}"
SH
cat >"$T/home/bin/wol" <<'SH'
#!/bin/sh
printf 'wol:%s\n' "$*" >>"$STUB_LOG"
SH
chmod +x "$T/bin/timeout" "$T/bin/nc" "$T/bin/ssh" "$T/bin/sleep" \
	"$T/home/bin/athome" "$T/home/bin/wol"

run_proxy() { # [VAR=value...] -- ip port
	: >"$T/log"
	rm -f "$T/state"
	out=$(env HOME="$T/home" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
		STUB_LOG="$T/log" STUB_STATE="$T/state" "$@" 2>&1)
	rc=$?
}

echo "metanoia-proxy"

# 1. At home and reachable: probe locally, then exec nc with no wake.
run_proxy STUB_AT_HOME=0 "$FISH_BIN" "$PROXY" 10.0.0.5 22
expect_rc "at home reachable exits 0" 0
expect_log "at home checks with timeout" "timeout:1 $T/home/bin/athome"
expect_log "local probe uses nc -z" "nc:-z -w 1 -G 1 10.0.0.5 22"
expect_log "local connection is exec'd" "nc:10.0.0.5 22"
if [ -z "$out" ]; then
	ok "reachable host prints nothing"
else
	bad "unexpected output: $out"
fi

# 2. At home and unreachable: wakes via local wol, sleeping between probes.
run_proxy STUB_AT_HOME=0 STUB_FAIL_COUNT=2 "$FISH_BIN" "$PROXY" 10.0.0.5 22
expect_rc "at home wake succeeds" 0
expect_out "wake prints progress" "waking metanoia.."
expect_log "wakes via local wol" "wol:a8:a1:59:36:7d:d4"
sleeps=$(grep -c '^sleep:1$' "$T/log")
if [ "$sleeps" = 2 ]; then
	ok "sleeps once per failed probe"
else
	bad "slept $sleeps times, want 2: $(cat "$T/log")"
fi
expect_log "connects after waking" "nc:10.0.0.5 22"

# 3. Away and reachable: probes through ssh and tunnels with ssh -W.
run_proxy STUB_AT_HOME=1 "$FISH_BIN" "$PROXY" 10.0.0.5 22
expect_rc "away reachable exits 0" 0
expect_log "remote probe uses ssh" "ssh:-o RemoteCommand=none home.ggr.com nc -z -w 1 10.0.0.5 22"
expect_log "remote connection tunnels via ssh -W" "ssh:-W 10.0.0.5:22 home.ggr.com"
local_nc=$(grep -c '^nc:' "$T/log")
if [ "$local_nc" = 0 ]; then
	ok "away path never uses local nc"
else
	bad "away path used local nc $local_nc times: $(cat "$T/log")"
fi

# 4. Away and unreachable: wakes through ssh, then tunnels with ssh -W.
run_proxy STUB_AT_HOME=1 STUB_FAIL_COUNT=1 "$FISH_BIN" "$PROXY" 10.0.0.5 22
expect_rc "away wake succeeds" 0
expect_out "away wake prints progress" "waking metanoia."
expect_log "wakes via remote wol" "ssh:home.ggr.com -o RemoteCommand=none $T/home/bin/wol a8:a1:59:36:7d:d4"
expect_log "sleeps between remote probes" "sleep:1"
expect_log "tunnels after remote wake" "ssh:-W 10.0.0.5:22 home.ggr.com"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
