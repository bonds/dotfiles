#!/usr/bin/env bash
# create_devbox_app_aliases tests — create/keep/update/remove Finder aliases
# for devbox apps (including app names with spaces), and abort safely when
# devbox cannot provide its profile path.
#
#   bash ~/bin/tests/devbox-aliases-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/bin/darwin/create_devbox_app_aliases"
T="$(mktemp -d "${TMPDIR:-/tmp}/devbox-aliases-tests.XXXXXX")" || exit 1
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
expect_not_out() {
	if printf '%s' "$out" | grep -qF -- "$2"; then bad "$1 — found '$2' in: $out"; else ok "$1"; fi
}
expect_log() {
	if grep -qF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
}

if ! command -v fish >/dev/null 2>&1; then
	echo "SKIP: fish not on PATH"
	exit 0
fi
if ! command -v realpath >/dev/null 2>&1; then
	echo "SKIP: realpath not on PATH"
	exit 0
fi
FISH_BIN="$(command -v fish)"
REALPATH_DIR="$(dirname "$(command -v realpath)")"

mkdir -p "$T/bin"
cat >"$T/bin/devbox" <<'SH'
#!/bin/sh
printf 'devbox:%s\n' "$*" >>"$STUB_LOG"
if [ "${STUB_DEVBOX_FAIL:-0}" = 1 ]; then exit 1; fi
printf '%s\n' "$STUB_DEVBOX_PATH"
SH
cat >"$T/bin/osascript" <<'SH'
#!/usr/bin/env bash
printf 'osascript' >>"$STUB_LOG"
for a in "$@"; do printf ' <%s>' "$a" >>"$STUB_LOG"; done
printf '\n' >>"$STUB_LOG"
flat=$(printf '%s' "$*" | tr '\n' ' ')
case "$flat" in
*"make new alias"*)
	aliasdir=$(printf '%s\n' "$2" | tr '\n' ' ' | sed -n 's/.*at (POSIX file "\([^"]*\)").*/\1/p')
	apppath=$(printf '%s\n' "$2" | tr '\n' ' ' | sed -n 's/.*to (POSIX file "\([^"]*\)").*/\1/p')
	name=$(printf '%s\n' "$4" | tr '\n' ' ' | sed -n 's/.*set name of result to "\([^"]*\)".*/\1/p')
	mkdir -p "$aliasdir"
	printf '%s' "$apppath" >"$aliasdir/$name"
	;;
*"original item"*)
	aliaspath=""
	for a in "$@"; do
		p=$(printf '%s\n' "$a" | sed -n 's/.*POSIX file "\([^"]*\)".*/\1/p')
		if [ -n "$p" ]; then aliaspath=$p; fi
	done
	if [ -f "$aliaspath" ]; then
		cat "$aliaspath"
	else
		exit 1
	fi
	;;
esac
SH
cat >"$T/bin/sleep" <<'SH'
#!/bin/sh
printf 'sleep:%s\n' "$*" >>"$STUB_LOG"
SH
chmod +x "$T/bin/devbox" "$T/bin/osascript" "$T/bin/sleep"

LINKS_DIR="$T/devbox/.devbox/nix/profile/default/Applications"
ALIASES_DIR="$T/home/Applications/installed via DevBox"

setup() {
	rm -rf "${T:?}/home" "${T:?}/devbox" "${T:?}/apps"
	mkdir -p "$T/home" "$LINKS_DIR" "$T/apps/v1/Foo App.app" "$T/apps/v2/Foo App.app" "$T/apps/Other.app"
	ln -s "$T/apps/v1/Foo App.app" "$LINKS_DIR/Foo App.app"
	: >"$T/log"
}

run_aliases() {
	: >"$T/log"
	out=$(env HOME="$T/home" PATH="$T/bin:$REALPATH_DIR:/usr/bin:/bin:/usr/sbin:/sbin" \
		STUB_LOG="$T/log" STUB_DEVBOX_PATH="$T/devbox" \
		STUB_DEVBOX_FAIL="${STUB_DEVBOX_FAIL:-0}" "$FISH_BIN" "$SCRIPT" 2>&1)
	rc=$?
}

echo "create_devbox_app_aliases"

# 1. First run creates an alias in the aliases directory, even with spaces in
#    both the app name and the aliases directory.
setup
run_aliases
expect_rc "first run exits 0" 0
expect_out "reports creating the alias" "creating alias for Foo App.app"
expect_log "makealias receives the aliases directory" "at (POSIX file \"$ALIASES_DIR\")"
expect_log "makealias receives the resolved app path" "to (POSIX file \"$T/apps/v1/Foo App.app\")"
aliasfile="$ALIASES_DIR/Foo App"
if [ -f "$aliasfile" ] && [ "$(cat "$aliasfile")" = "$T/apps/v1/Foo App.app" ]; then
	ok "alias points at the app"
else
	bad "alias file missing or wrong: $(cat "$aliasfile" 2>/dev/null)"
fi

# 2. An up-to-date alias is left alone.
run_aliases
expect_rc "second run exits 0" 0
expect_not_out "does not recreate an up-to-date alias" "creating alias"
if grep -q 'make new alias' "$T/log"; then
	bad "up-to-date alias was remade: $(cat "$T/log")"
else
	ok "up-to-date alias is not remade"
fi

# 3. A changed app target (same app name, new store path) updates the alias
#    after the Finder settle delay.
rm "$LINKS_DIR/Foo App.app"
ln -s "$T/apps/v2/Foo App.app" "$LINKS_DIR/Foo App.app"
run_aliases
expect_rc "update run exits 0" 0
expect_out "reports updating the alias" "updating alias for Foo App.app"
expect_log "waits before recreating the alias" "sleep:1"
if [ "$(cat "$aliasfile")" = "$T/apps/v2/Foo App.app" ]; then
	ok "alias now points at the new app"
else
	bad "alias target was not updated: $(cat "$aliasfile" 2>/dev/null)"
fi

# 4. Aliases for apps that are no longer installed are removed.
printf '%s' "$T/apps/Other.app" >"$ALIASES_DIR/Old App"
run_aliases
expect_rc "stale-alias run exits 0" 0
expect_out "reports removing the stale alias" "removing $ALIASES_DIR/Old App"
if [ ! -e "$ALIASES_DIR/Old App" ] && [ -e "$aliasfile" ]; then
	ok "stale alias is removed and current alias is kept"
else
	bad "stale-alias cleanup was wrong"
fi

# 5. A devbox path failure aborts without deleting existing aliases.
printf '%s' "$T/apps/Other.app" >"$ALIASES_DIR/Keep Me"
STUB_DEVBOX_FAIL=1 run_aliases
expect_rc "devbox failure exits 1" 1
expect_out "devbox failure is explained" "devbox global path failed"
if [ -e "$ALIASES_DIR/Keep Me" ] && [ -e "$aliasfile" ]; then
	ok "devbox failure leaves existing aliases untouched"
else
	bad "devbox failure removed existing aliases"
fi

# 6. A missing Applications directory also aborts without deleting aliases.
rm -rf "$LINKS_DIR"
run_aliases
expect_rc "missing links dir exits 1" 1
expect_out "missing links dir is explained" "not found"
if [ -e "$ALIASES_DIR/Keep Me" ]; then
	ok "missing links dir leaves existing aliases untouched"
else
	bad "missing links dir removed existing aliases"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
