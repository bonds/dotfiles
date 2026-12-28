#!/usr/bin/env bash
# dst-launch tests — display-set dispatch between polyptych relay and plain wrapper.
#
#   bash ~/bin/tests/dst-launch-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LAUNCH="$ROOT/.config/nix/modules/home/dst-launch.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/dst-launch-tests.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

mkdir -p "$T/bin"
cat > "$T/bin/wrapper" <<'SH'
#!/bin/sh
printf '%s\n' "$@" > "$WRAPPER_LOG"
exit 42
SH
cat > "$T/bin/open" <<'SH'
#!/bin/sh
printf '%s\n' "$@" > "$OPEN_LOG"
SH
cat > "$T/bin/polyptych" <<'SH'
#!/bin/sh
printf '%s\n' "$@" > "$POLYPTYCH_LOG"
SH
cat > "$T/bin/match" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$T/bin/nomatch" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$T/bin/"*
mkdir -p "$T/fake.app" "$T/emptybin"
printf '#!/bin/sh\n' > "$T/dst"
chmod +x "$T/dst"

# Fake .app target for resolving CFBundleExecutable.
mkdir -p "$T/Game.app/Contents/MacOS"
cat > "$T/Game.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Game</string></dict></plist>
PLIST
printf '#!/bin/sh\n' > "$T/Game.app/Contents/MacOS/Game"
chmod +x "$T/Game.app/Contents/MacOS/Game"

run_launch() {
	local matcher="$1"
	shift
	DST_CONTROLLER_WRAPPER="$T/bin/wrapper" \
		DST_DISPLAY_MATCH="$T/bin/$matcher" \
		DST_OPEN="$T/bin/open" \
		DST_POLYPTYCH_APP="$T/fake.app" \
		DST_LAUNCH_LOG="$T/launch.log" \
		WRAPPER_LOG="$T/wrapper.log" \
		OPEN_LOG="$T/open.log" \
		POLYPTYCH_LOG="$T/polyptych.log" \
		PATH="$T/bin:$PATH" \
		bash "$LAUNCH" "$@"
}

echo "dst-launch"

# 1. Non-matching displays go to the plain wrapper with args intact and status preserved.
rm -f "$T/wrapper.log" "$T/open.log"
run_launch nomatch "$T/dst" -console "two words"
rc=$?
if [ "$rc" -eq 42 ] && [ -f "$T/wrapper.log" ] && [ ! -e "$T/open.log" ] &&
	printf '%s\n' "$(cat "$T/wrapper.log")" | grep -qxF "$T/dst" &&
	printf '%s\n' "$(cat "$T/wrapper.log")" | grep -qxF -- "-console" &&
	printf '%s\n' "$(cat "$T/wrapper.log")" | grep -qxF "two words"; then
	ok "non-matching displays exec dst-controller-wrapper"
else
	bad "plain wrapper dispatch failed (rc=$rc): $(cat "$T/wrapper.log" 2>/dev/null)"
fi

# 2. Matching displays launch the relay via the signed app, forwarding target/args and Steam DYLD env.
rm -f "$T/wrapper.log" "$T/open.log"
DST_CONTROLLER_WRAPPER="$T/bin/wrapper" \
	DST_DISPLAY_MATCH="$T/bin/match" \
	DST_OPEN="$T/bin/open" \
	DST_POLYPTYCH_APP="$T/fake.app" \
	DST_LAUNCH_LOG="$T/launch.log" \
	OPEN_LOG="$T/open.log" \
	DYLD_LIBRARY_PATH="$T" \
	STEAM_DYLD_INSERT_LIBRARIES="steam-saved.dylib" \
	bash "$LAUNCH" "$T/dst" -console "two words"
rc=$?
log="$(cat "$T/open.log" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ ! -e "$T/wrapper.log" ] &&
	printf '%s\n' "$log" | grep -qxF -- "-n" &&
	printf '%s\n' "$log" | grep -qxF -- "-W" &&
	printf '%s\n' "$log" | grep -qxF -- "$T/fake.app" &&
	printf '%s\n' "$log" | grep -qxF -- "--env" &&
	printf '%s\n' "$log" | grep -qxF -- "DYLD_LIBRARY_PATH=$T" &&
	printf '%s\n' "$log" | grep -qxF -- "STEAM_DYLD_INSERT_LIBRARIES=steam-saved.dylib" &&
	printf '%s\n' "$log" | grep -qxF -- "game" &&
	printf '%s\n' "$log" | grep -qxF -- "--dst-path" &&
	printf '%s\n' "$log" | grep -qxF -- "$T/dst" &&
	printf '%s\n' "$log" | grep -qxF -- "-console" &&
	printf '%s\n' "$log" | grep -qxF -- "two words"; then
	ok "matching displays launch polyptych relay with forwarded target and args"
else
	bad "relay dispatch failed (rc=$rc): $log"
fi

# 3. A .app target is resolved to its bundle executable for --dst-path.
rm -f "$T/open.log"
run_launch match "$T/Game.app"
rc=$?
log="$(cat "$T/open.log" 2>/dev/null)"
if [ "$rc" -eq 0 ] && printf '%s\n' "$log" | grep -qxF -- "$T/Game.app/Contents/MacOS/Game"; then
	ok "resolves .app targets to Contents/MacOS/<executable>"
else
	bad ".app target resolution failed (rc=$rc): $log"
fi

# 4. No target is an error and does not launch anything.
rm -f "$T/wrapper.log" "$T/open.log"
out=$(run_launch match 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$T/wrapper.log" ] && [ ! -e "$T/open.log" ] &&
	printf '%s' "$out" | grep -q 'no command to run'; then
	ok "missing target exits with a usage error"
else
	bad "missing target handling failed (rc=$rc): $out"
fi

# 5. Without the local signed app, fall back to polyptych on PATH.
rm -f "$T/polyptych.log" "$T/open.log"
out=$(
	DST_CONTROLLER_WRAPPER="$T/bin/wrapper" \
		DST_DISPLAY_MATCH="$T/bin/match" \
		DST_OPEN="$T/bin/open" \
		DST_POLYPTYCH_APP="$T/missing.app" \
		DST_LAUNCH_LOG="$T/launch.log" \
		POLYPTYCH_LOG="$T/polyptych.log" \
		PATH="$T/bin:$PATH" \
		bash "$LAUNCH" "$T/dst" 2>&1
)
rc=$?
log="$(cat "$T/polyptych.log" 2>/dev/null)"
if [ "$rc" -eq 0 ] && printf '%s\n' "$log" | grep -qxF -- "game" &&
	printf '%s\n' "$log" | grep -qxF -- "$T/dst"; then
	ok "falls back to polyptych on PATH when the signed app is missing"
else
	bad "polyptych PATH fallback failed (rc=$rc): $out $log"
fi

# 6. Matching displays with neither app nor polyptych is an error.
out=$(
	DST_CONTROLLER_WRAPPER="$T/bin/wrapper" \
		DST_DISPLAY_MATCH="$T/bin/match" \
		DST_OPEN="$T/bin/open" \
		DST_POLYPTYCH_APP="$T/missing.app" \
		DST_LAUNCH_LOG="$T/launch.log" \
		PATH="$T/emptybin" \
		/bin/bash "$LAUNCH" "$T/dst" 2>&1
)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'no polyptych app'; then
	ok "errors when no polyptych launcher is available"
else
	bad "missing polyptych handling failed (rc=$rc): $out"
fi

printf 'summarized: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
