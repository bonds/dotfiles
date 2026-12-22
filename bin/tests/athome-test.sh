#!/usr/bin/env bash
# athome tests — default-gateway MAC matching, including an arp line whose
# dotted address only matches the gateway IP if it is treated as a regex.
#
#   bash ~/bin/tests/athome-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
ATHOME="$ROOT/bin/athome"
T="$(mktemp -d "${TMPDIR:-/tmp}/athome-tests.XXXXXX")" || exit 1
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

mkdir -p "$T/bin"
cat >"$T/bin/route" <<'SH'
#!/bin/sh
case "${STUB_ROUTE:-home}" in
home)
	printf '   route to: default\n'
	printf 'destination: default\n'
	printf '       mask: default\n'
	printf '    gateway: 192.168.1.1\n'
	;;
empty) ;;
esac
SH
cat >"$T/bin/arp" <<'SH'
#!/bin/sh
case "${STUB_ARP:-home}" in
home)
	# The first line has the same shape as the gateway line but a different
	# address; an unescaped dotted IP regex would match it first.
	printf '? (192x168x1x1) at aa:aa:aa:aa:aa:aa on en0 ifscope [ethernet]\n'
	printf '? (192.168.1.1) at 6c:ae:f6:30:43:12 on en0 ifscope [ethernet]\n'
	;;
away)
	printf '? (192.168.1.1) at 11:22:33:44:55:66 on en0 ifscope [ethernet]\n'
	;;
esac
SH
chmod +x "$T/bin/route" "$T/bin/arp"

run_athome() { # [VAR=value...]
	out=$(env PATH="$T/bin:/usr/bin:/bin" "$@" "$ATHOME" 2>&1)
	rc=$?
}

echo "athome"

# 1. The gateway's MAC matches the home router.
run_athome STUB_ROUTE=home STUB_ARP=home
expect_rc "home gateway exits 0" 0
expect_out "home gateway says at home" "you are at home"

# 2. A different gateway MAC is reported as away.
run_athome STUB_ROUTE=home STUB_ARP=away
expect_rc "away gateway exits 1" 1
expect_out "away gateway says not at home" "you are NOT at home"

# 3. No default gateway: still fails cleanly as not at home.
run_athome STUB_ROUTE=empty STUB_ARP=home
expect_rc "missing gateway exits 1" 1
expect_out "missing gateway says not at home" "you are NOT at home"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
