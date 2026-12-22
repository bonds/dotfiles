#!/usr/bin/env bash
# repo2txt tests — a git-repo dump at the root, the non-root warning, and the
# not-a-repo error, against a throwaway repository.
#
#   bash ~/bin/tests/repo2txt-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
REPO2TXT="$ROOT/bin/repo2txt"
T="$(mktemp -d "${TMPDIR:-/tmp}/repo2txt-tests.XXXXXX")" || exit 1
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
expect_in() {
	if grep -qF -- "$2" "$3"; then ok "$1"; else bad "$1 — no '$2' in $3"; fi
}
expect_not_in() {
	if grep -qF -- "$2" "$3"; then bad "$1 — found '$2' in $3"; else ok "$1"; fi
}

if ! command -v fish >/dev/null 2>&1; then
	echo "SKIP: fish not on PATH"
	exit 0
fi
FISH_BIN="$(command -v fish)"
if ! command -v git >/dev/null 2>&1; then
	echo "SKIP: git not on PATH"
	exit 0
fi

setup() {
	rm -rf "$T/MyRepo" "$T/outside" "$T/myrepo.txt" "${T:?}/home"
	mkdir -p "$T/MyRepo/sub" "$T/outside" "$T/home"
	git -C "$T/MyRepo" init -q -b main
	printf '# Hello\n' >"$T/MyRepo/README.md"
	printf 'print("hi")\n' >"$T/MyRepo/app.py"
	printf 'not included\n' >"$T/MyRepo/blob.bin"
	printf '{"a": 1}\n' >"$T/MyRepo/sub/data.json"
	git -C "$T/MyRepo" add .
}

run_repo2txt() { # <dir>
	out=$(cd "$1" && env HOME="$T/home" "$FISH_BIN" "$REPO2TXT" 2>&1)
	rc=$?
}

echo "repo2txt"

# 1. At the repo root it writes a lowercased sibling dump with the selected files.
setup
run_repo2txt "$T/MyRepo"
expect_rc "repo root exits 0" 0
if [ -f "$T/myrepo.txt" ]; then
	ok "writes <lowercased-repo>.txt next to the repo"
	expect_in "records the working directory" "\$ cd $T/MyRepo" "$T/myrepo.txt"
	expect_in "records git ls-files" "\$ git ls-files" "$T/myrepo.txt"
	expect_in "lists a markdown file" "README.md" "$T/myrepo.txt"
	expect_in "lists a nested json file" "sub/data.json" "$T/myrepo.txt"
	expect_in "includes python source" 'print("hi")' "$T/myrepo.txt"
	expect_in "includes nested json source" '{"a": 1}' "$T/myrepo.txt"
	expect_not_in "skips non-listed extensions" "not included" "$T/myrepo.txt"
else
	bad "no output file at $T/myrepo.txt"
fi

# 2. From a subdirectory it warns and writes the dump next to the subdirectory.
setup
run_repo2txt "$T/MyRepo/sub"
expect_rc "subdirectory exits 0" 0
expect_out "subdirectory warns" "warning: not at git root"
if [ -f "$T/MyRepo/myrepo.txt" ]; then
	ok "writes the dump relative to the cwd"
	expect_in "records the subdirectory as cwd" "\$ cd $T/MyRepo/sub" "$T/MyRepo/myrepo.txt"
else
	bad "no output file at $T/MyRepo/myrepo.txt"
fi

# 3. Outside a git repo it fails without writing anything.
setup
run_repo2txt "$T/outside"
expect_rc "outside a git repo exits 1" 1
expect_out "names the problem" "not a git repo"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
