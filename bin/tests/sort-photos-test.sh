#!/usr/bin/env bash
# sort-photos tests — dry-run, date parsing/moves, bad metadata and bad args,
# against fixture media tools in a throwaway directory.
#
#   bash ~/bin/tests/sort-photos-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SORT="$ROOT/bin/sort_photos"
T="$(mktemp -d "${TMPDIR:-/tmp}/sort-photos-tests.XXXXXX")" || exit 1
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

setup() {
	rm -rf "${T:?}/work" "${T:?}/bin"
	mkdir -p "$T/work" "$T/bin"
	cat >"$T/bin/mediainfo" <<'SH'
#!/bin/sh
if [ "${STUB_BAD:-0}" = 1 ]; then
	printf '{"media":{"track":[{"@type":"General","Encoded_Date":""}]}}\n'
else
	printf '{"media":{"track":[{"@type":"General","Encoded_Date":"UTC 2024-05-06 07:08:09"}]}}\n'
fi
SH
	cat >"$T/bin/exiftran" <<'SH'
#!/bin/sh
echo "Date: 2024:06:07 08:09:10 (Original) 2024:06:07 08:09:10"
SH
	chmod +x "$T/bin/mediainfo" "$T/bin/exiftran"
	if ! command -v jq >/dev/null 2>&1; then
		cat >"$T/bin/jq" <<'SH'
#!/bin/sh
# Minimal stand-in for the one jq expression sort_photos uses.
sed -n 's/.*"Encoded_Date":"\([^"]*\)".*/\1/p'
SH
		chmod +x "$T/bin/jq"
	fi
	printf 'mp4\n' >"$T/work/clip.mp4"
	printf 'mp4\n' >"$T/work/my clip.mp4"
	printf 'jpg\n' >"$T/work/photo.jpg"
}

run_sort() { # run with no arguments
	out=$(cd "$T/work" && PATH="$T/bin:$PATH" "$SORT" 2>&1)
	rc=$?
}
run_sort_arg() { # run with one argument
	out=$(cd "$T/work" && PATH="$T/bin:$PATH" "$SORT" "$1" 2>&1)
	rc=$?
}
run_sort_env() { # run with env assignments and no arguments
	out=$(cd "$T/work" && env PATH="$T/bin:$PATH" "$@" "$SORT" 2>&1)
	rc=$?
}

echo "sort-photos"

# 1. Dry-run prints the moves and touches nothing.
setup
run_sort_arg --dry-run
expect_rc "dry-run exits 0" 0
expect_out "dry-run names the mp4 destination" "move $T/work/clip.mp4 to $T/work/2024/05/06/clip.mp4"
expect_out "dry-run handles a spaced filename" "move $T/work/my clip.mp4 to $T/work/2024/05/06/my clip.mp4"
expect_out "dry-run names the jpg destination" "move $T/work/photo.jpg to $T/work/2024/06/07/photo.jpg"
if [ -f "$T/work/clip.mp4" ] && [ -f "$T/work/photo.jpg" ] && [ ! -d "$T/work/2024" ]; then
	ok "dry-run leaves files and directories untouched"
else
	bad "dry-run changed the tree"
fi

# 2. Real run moves both media types into their date directories.
setup
run_sort
expect_rc "sort exits 0" 0
if [ -f "$T/work/2024/05/06/clip.mp4" ] && [ -f "$T/work/2024/05/06/my clip.mp4" ] &&
	[ -f "$T/work/2024/06/07/photo.jpg" ]; then
	ok "files land in YYYY/MM/DD directories"
else
	bad "files not moved correctly: $(find "$T/work" -type f | sort)"
fi
if [ ! -e "$T/work/clip.mp4" ] && [ ! -e "$T/work/photo.jpg" ]; then
	ok "originals are moved away"
else
	bad "originals still in the root"
fi

# 3. Unparseable metadata is reported and fails the run, leaving the file alone.
setup
rm "$T/work/photo.jpg" "$T/work/my clip.mp4"
run_sort_env STUB_BAD=1
expect_rc "bad metadata fails" 1
expect_out "bad metadata is named" "cannot parse Encoded_Date"
if [ -f "$T/work/clip.mp4" ] && [ ! -d "$T/work/2024" ]; then
	ok "unparseable file is left in place"
else
	bad "unparseable file was moved"
fi

# 4. Unknown arguments are rejected with usage.
setup
run_sort_arg --bogus
expect_rc "unknown argument exits 2" 2
expect_out "unknown argument prints usage" "usage: sort_photos [--dry-run]"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
