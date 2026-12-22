#!/usr/bin/env bash
# macos-defaults tests — the preference writes and app restarts run under fish
# without touching the real system, using stub osascript/sudo/defaults/killall.
#
#   bash ~/bin/tests/macos-defaults-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MACOS_DEFAULTS="$ROOT/bin/darwin/macos-defaults"
T="$(mktemp -d "${TMPDIR:-/tmp}/macos-defaults-tests.XXXXXX")" || exit 1
trap 'rm -rf "${T:?}"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
expect_rc() {
	if [ "$rc" -eq "$2" ]; then ok "$1 (exit $2)"; else bad "$1 (exit $rc, want $2): $out"; fi
}
expect_log() {
	if grep -qxF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
}

if ! command -v fish >/dev/null 2>&1; then
	echo "SKIP: fish not on PATH"
	exit 0
fi
FISH_BIN="$(command -v fish)"

mkdir -p "$T/bin"
cat >"$T/bin/osascript" <<'SH'
#!/bin/sh
printf 'osascript:%s\n' "$*" >>"$STUB_LOG"
SH
cat >"$T/bin/sudo" <<'SH'
#!/bin/sh
printf 'sudo:%s\n' "$*" >>"$STUB_LOG"
SH
cat >"$T/bin/defaults" <<'SH'
#!/bin/sh
printf 'defaults:%s\n' "$*" >>"$STUB_LOG"
SH
cat >"$T/bin/killall" <<'SH'
#!/bin/sh
printf 'killall:%s\n' "$*" >>"$STUB_LOG"
SH
cat >"$T/bin/sleep" <<'SH'
#!/bin/sh
printf 'sleep:%s\n' "$*" >>"$STUB_LOG"
# Keep the sudo keepalive loop from spinning while the script runs.
if [ "${1:-}" = 60 ]; then exec /bin/sleep 0.02; fi
SH
chmod +x "$T/bin/osascript" "$T/bin/sudo" "$T/bin/defaults" "$T/bin/killall" "$T/bin/sleep"

: >"$T/log"
out=$(env HOME="$T/home" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" STUB_LOG="$T/log" \
	"$FISH_BIN" "$MACOS_DEFAULTS" 2>&1)
rc=$?

echo "macos-defaults"

expect_rc "script exits 0" 0
expect_log "quits System Preferences" 'osascript:-e tell application "System Preferences" to quit'
expect_log "refreshes sudo credentials" "sudo:-v"
expect_log "sets Dock autohide" "defaults:write com.apple.dock autohide -bool true"
expect_log "sets Finder path bar" "defaults:write com.apple.finder ShowPathbar -bool true"
expect_log "sets screenshot type" "defaults:write com.apple.screencapture type -string png"
expect_log "disables press-and-hold" "defaults:write NSGlobalDomain ApplePressAndHoldEnabled -bool false"
expect_log "restarts Dock" "killall:Dock"
expect_log "restarts Finder" "killall:Finder"
expect_log "restarts SystemUIServer" "killall:SystemUIServer"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
