#!/usr/bin/env bash
# openbsd/packages tests — cache creation/retry, multi-term filtering, quoted
# terms with spaces, and no shell eval of package-search arguments.
#
# The script is copied with its absolute OpenBSD paths redirected to fixture
# stubs; everything else runs as-is under fish.
#
#   bash ~/bin/tests/openbsd-packages-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PACKAGES_SRC="$ROOT/bin/openbsd/packages"
T="$(mktemp -d "${TMPDIR:-/tmp}/openbsd-packages-tests.XXXXXX")" || exit 1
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
expect_out_plain() {
	local plain
	plain=$(printf '%s' "$out" | sed $'s/\x1b\\[[0-9;]*m//g')
	if printf '%s' "$plain" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — no '$2' in: $plain"; fi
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
if ! command -v rg >/dev/null 2>&1; then
	echo "SKIP: rg not on PATH"
	exit 0
fi
FISH_BIN="$(command -v fish)"
RG_DIR="$(dirname "$(command -v rg)")"

mkdir -p "$T/bin"
cat >"$T/bin/sqlite3" <<'SH'
#!/bin/sh
printf 'sqlite3:%s\n' "$1" >>"$STUB_LOG"
printf '%s\n' "$*" >>"$STUB_LOG"
if [ "${STUB_SQLITE_RC:-0}" -ne 0 ]; then exit "$STUB_SQLITE_RC"; fi
printf 'pkg-one: foo bar tool\npkg-two: baz helper\npkg-three: alpha beta\n'
SH
chmod +x "$T/bin/sqlite3"
touch "$T/sqlports"

sed "s|/usr/local/bin/sqlite3|$T/bin/sqlite3|g; s|/usr/local/share/sqlports|$T/sqlports|g" \
	"$PACKAGES_SRC" >"$T/packages"

setup_home() {
	rm -rf "${T:?}/home"
	mkdir -p "$T/home"
}

run_packages() { # args...
	: >"$T/log"
	out=$(env HOME="$T/home" PATH="$T/bin:$RG_DIR:/usr/bin:/bin:/usr/sbin:/sbin" \
		STUB_LOG="$T/log" STUB_SQLITE_RC="${STUB_SQLITE_RC:-0}" \
		"$FISH_BIN" "$T/packages" "$@" 2>&1)
	rc=$?
}

echo "openbsd/packages"

# 1. A missing cache is built, creating ~/.cache if needed.
setup_home
run_packages
expect_rc "first run builds the cache" 0
expect_out "prints the cached package list" "pkg-one: foo bar tool"
expect_log "queries the sqlports database" "sqlite3:$T/sqlports"
expect_log "runs the expected query" "SELECT DISTINCT pkgname"
if [ -s "$T/home/.cache/packages" ]; then
	ok "writes the cache under ~/.cache"
else
	bad "cache file was not written"
fi

# 2. A failed sqlite3 run does not leave an empty cache that poisons later runs.
setup_home
STUB_SQLITE_RC=1 run_packages
expect_rc "failed cache build exits 1" 1
expect_out "failed cache build is explained" "could not build the package cache"
if [ -e "$T/home/.cache/packages" ]; then
	bad "failed cache build left a cache file behind"
else
	ok "failed cache build leaves no cache file"
fi
run_packages
expect_rc "retry after a failed build exits 0" 0
expect_out "retry rebuilds and lists packages" "pkg-one: foo bar tool"

# 3. Multiple terms are ANDed, and a quoted term with a space stays one term.
setup_home
mkdir -p "$T/home/.cache"
cat >"$T/home/.cache/packages" <<'EOF'
pkg-one: foo bar tool
pkg-two: baz helper
pkg-three: alpha beta
pkg-four: foo baz
EOF
run_packages foo bar
expect_rc "multi-term filter exits 0" 0
expect_out_plain "matches a line containing both terms" "pkg-one: foo bar tool"
expect_not_out "excludes a line matching only one term" "pkg-four: foo baz"
run_packages "foo bar"
expect_rc "quoted term with space exits 0" 0
expect_out_plain "matches the quoted phrase" "pkg-one: foo bar tool"
expect_not_out "does not split the quoted phrase" "pkg-four: foo baz"

# 4. Shell metacharacters are passed to rg literally, not evaluated.
setup_home
mkdir -p "$T/home/.cache"
term="x; : > $T/pwned"
printf 'pkg-safe: %s\n' "$term" >"$T/home/.cache/packages"
run_packages "$term"
expect_rc "metacharacter term exits 0" 0
expect_out_plain "metacharacter term matches literally" "pkg-safe: $term"
if [ -e "$T/pwned" ]; then
	bad "package search evaluated shell metacharacters"
else
	ok "package search does not evaluate shell metacharacters"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
