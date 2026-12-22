#!/usr/bin/env bash
# maximize_across_multiple_monitors tests — exact PID window matching, the
# decorated/undecorated branches, and missing-window errors, against stub
# gdbus/wmctrl/xprop/dconf tools.
#
#   bash ~/bin/tests/maximize-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MAXIMIZE="$ROOT/bin/linux/maximize_across_multiple_monitors"
T="$(mktemp -d "${TMPDIR:-/tmp}/maximize-tests.XXXXXX")" || exit 1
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

if ! command -v jq >/dev/null 2>&1; then
	echo "SKIP: jq not on PATH"
	exit 0
fi
JQ_DIR="$(dirname "$(command -v jq)")"

mkdir -p "$T/bin"
cat >"$T/bin/gdbus" <<'SH'
#!/bin/sh
printf 'gdbus:%s\n' "$*" >>"$STUB_LOG"
printf "('[{\"pid\":123,\"focus\":false},{\"pid\":1234,\"focus\":true}]',)\n"
SH
cat >"$T/bin/wmctrl" <<'SH'
#!/bin/sh
printf 'wmctrl:%s\n' "$*" >>"$STUB_LOG"
if [ "${1:-}" = "-lp" ]; then
	if [ "${STUB_WMCTRL_NO_WINDOW:-0}" != 1 ]; then
		# A decoy whose PID merely starts with the focused PID comes first.
		printf '0x01200004  0 12345 host decoy\n'
		printf '0x01200003  0 1234 host focused\n'
	fi
fi
SH
cat >"$T/bin/xprop" <<'SH'
#!/bin/sh
printf 'xprop:%s\n' "$*" >>"$STUB_LOG"
case "$*" in
*-set*) exit 0 ;;
*-root*)
	printf '_NET_WORKAREA(CARDINAL) = 0, 0, 2560, 1440, 0, 0, 2560, 1440\n'
	;;
*_MOTIF_WM_HINTS*)
	if [ "${STUB_DECORATED:-1}" = 1 ]; then
		printf '_MOTIF_WM_HINTS(WINDOW): window menu 0x1, flags 0x2, functions 0x0, decorations 0x1\n'
	else
		printf '_MOTIF_WM_HINTS(WINDOW): window menu 0x0, flags 0x2, functions 0x0, decorations 0x0\n'
	fi
	;;
esac
SH
cat >"$T/bin/dconf" <<'SH'
#!/bin/sh
printf 'dconf:%s\n' "$*" >>"$STUB_LOG"
SH
cat >"$T/bin/sleep" <<'SH'
#!/bin/sh
printf 'sleep:%s\n' "$*" >>"$STUB_LOG"
SH
chmod +x "$T/bin/gdbus" "$T/bin/wmctrl" "$T/bin/xprop" "$T/bin/dconf" "$T/bin/sleep"

run_maximize() { # STUB_* variables come from the caller
	: >"$T/log"
	out=$(env PATH="$T/bin:$JQ_DIR:/usr/bin:/bin:/usr/sbin:/sbin" STUB_LOG="$T/log" \
		STUB_DECORATED="${STUB_DECORATED:-1}" \
		STUB_WMCTRL_NO_WINDOW="${STUB_WMCTRL_NO_WINDOW:-0}" \
		"$MAXIMIZE" 2>&1)
	rc=$?
}

echo "maximize_across_multiple_monitors"

# 1. Decorated window: match PID 1234 exactly (not 12345), undecorate and
#    stretch to the workarea twice, hiding the panel.
run_maximize
expect_rc "decorated window exits 0" 0
expect_log "queries the window list" "gdbus:call --session --dest org.gnome.Shell --object-path /org/gnome/Shell/Extensions/Windows --method org.gnome.Shell.Extensions.Windows.List"
expect_log "uses the exact window id" "wmctrl:-lp"
expect_log "undecorates the exact window" "xprop:-id 0x01200003 -f _MOTIF_WM_HINTS 32c -set _MOTIF_WM_HINTS 2, 0, 0, 0, 0"
expect_log "removes maximized state" "wmctrl:-r :ACTIVE: -b remove,maximized_horz,maximized_vert"
expect_log "enables intellihide" "dconf:write /org/gnome/shell/extensions/dash-to-panel/intellihide true"
stretch_count=$(grep -cxF -- "wmctrl:-r :ACTIVE: -e 0, 0, 0, 2560, 1440, 0, 0, 2560, 1440" "$T/log" || true)
if [ "$stretch_count" -eq 2 ]; then
	ok "stretches to the workarea twice"
else
	bad "expected two workarea stretches, got $stretch_count: $(cat "$T/log")"
fi

# 2. Undecorated window: redecorate, restore maximized state and focus it.
STUB_DECORATED=0 run_maximize
expect_rc "undecorated window exits 0" 0
expect_log "redecorates the exact window" "xprop:-id 0x01200003 -f _MOTIF_WM_HINTS 32c -set _MOTIF_WM_HINTS 0, 0, 1, 0, 0"
expect_log "disables intellihide" "dconf:write /org/gnome/shell/extensions/dash-to-panel/intellihide false"
expect_log "maximizes the window" "wmctrl:-r :ACTIVE: -b add,maximized_horz,maximized_vert"
expect_log "activates the exact window" "wmctrl:-ia 0x01200003"

# 3. No window for the focused PID fails cleanly.
STUB_WMCTRL_NO_WINDOW=1 run_maximize
expect_rc "missing window exits 1" 1
expect_out "missing window is explained" "no window for pid 1234"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
