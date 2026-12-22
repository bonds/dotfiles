#!/usr/bin/env bash
# push-both tests — one check on HEAD, then both pushes with --no-verify and
# rev-parse verification.
#
# Fixture: a throwaway repo with two local bare remotes (origin and sophrosyne)
# and a stub bin/check committed into the tree, so no real test suite runs.
#
#   bash ~/bin/tests/push-both-test.sh
set -uo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PUSH_SRC="$ROOT/bin/push-both"
T="$(mktemp -d "${TMPDIR:-/tmp}/push-both-tests.XXXXXX")" || exit 1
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
	rm -rf "${T:?}/repo" "${T:?}/origin.git" "${T:?}/sophrosyne.git" "$T/check.log"
	git init -q --bare "$T/origin.git"
	git init -q --bare "$T/sophrosyne.git"
	git init -q "$T/repo"
	git -C "$T/repo" symbolic-ref HEAD refs/heads/main
	git -C "$T/repo" remote add origin "$T/origin.git"
	git -C "$T/repo" remote add sophrosyne "$T/sophrosyne.git"
	mkdir -p "$T/repo/bin" "$T/repo/.config/nix"
	cp "$PUSH_SRC" "$T/repo/bin/push-both"
	chmod +x "$T/repo/bin/push-both"
	cat >"$T/repo/bin/check" <<'CHECK'
#!/usr/bin/env bash
printf 'check %s\n' "$*" >>"$CHECK_LOG"
exit "${CHECK_RC:-0}"
CHECK
	chmod +x "$T/repo/bin/check"
	printf 'readme\n' >"$T/repo/README.md"
	printf 'flake\n' >"$T/repo/.config/nix/flake.nix"
	git -C "$T/repo" add bin/push-both bin/check README.md .config/nix/flake.nix
	git -C "$T/repo" commit -q -m initial
	git -C "$T/repo" push -q origin main
	git -C "$T/repo" push -q sophrosyne main
}

run_push() {
	out=$(cd "$T/repo" && CHECK_LOG="$T/check.log" "$T/repo/bin/push-both" 2>&1)
	rc=$?
}

echo "push-both"

# 1. Non-nix change: one --skip-nix check, both remotes updated, refs verified.
setup
printf 'readme 2\n' >"$T/repo/README.md"
git -C "$T/repo" add README.md
git -C "$T/repo" commit -q -m docs
sha="$(git -C "$T/repo" rev-parse HEAD)"
run_push
expect_rc "non-nix change pushes" 0
expect_out "says the check was skip-nix" "bin/check --skip-nix"
if [ "$(wc -l <"$T/check.log" | tr -d ' ')" -eq 1 ] && grep -q '^check --skip-nix$' "$T/check.log"; then
	ok "runs bin/check once with --skip-nix"
else
	bad "unexpected check log: $(cat "$T/check.log" 2>/dev/null)"
fi
if [ "$(git -C "$T/repo" rev-parse origin/main)" = "$sha" ] &&
	[ "$(git -C "$T/repo" rev-parse sophrosyne/main)" = "$sha" ]; then
	ok "both remote-tracking refs point at HEAD"
else
	bad "refs did not advance: origin=$(git -C "$T/repo" rev-parse origin/main) sophrosyne=$(git -C "$T/repo" rev-parse sophrosyne/main)"
fi
expect_out "reports the verified origin ref" "push-both: origin/main -> ${sha:0:7}"
expect_out "reports the verified sophrosyne ref" "push-both: sophrosyne/main -> ${sha:0:7}"

# 2. Nix change: full check.
setup
printf 'flake 2\n' >"$T/repo/.config/nix/flake.nix"
git -C "$T/repo" add .config/nix/flake.nix
git -C "$T/repo" commit -q -m nix
run_push
expect_rc "nix change pushes" 0
if [ "$(wc -l <"$T/check.log" | tr -d ' ')" -eq 1 ] && grep -q '^check $' "$T/check.log"; then
	ok "runs the full bin/check once"
else
	bad "unexpected check log: $(cat "$T/check.log" 2>/dev/null)"
fi

# 3. A failing check aborts before either remote moves.
setup
old="$(git -C "$T/repo" rev-parse HEAD)"
printf 'readme 2\n' >"$T/repo/README.md"
git -C "$T/repo" add README.md
git -C "$T/repo" commit -q -m docs
out=$(cd "$T/repo" && CHECK_LOG="$T/check.log" CHECK_RC=1 "$T/repo/bin/push-both" 2>&1)
rc=$?
expect_rc "failed check exits 1" 1
expect_out "failed check is reported" "check FAILED — push aborted"
if [ "$(git -C "$T/repo" rev-parse origin/main)" = "$old" ] &&
	[ "$(git -C "$T/repo" rev-parse sophrosyne/main)" = "$old" ]; then
	ok "neither remote moved after a failed check"
else
	bad "a remote moved despite a failed check"
fi

# 4. A missing remote ref forces the full check.
setup
git -C "$T/repo" update-ref -d refs/remotes/sophrosyne/main
printf 'readme 2\n' >"$T/repo/README.md"
git -C "$T/repo" add README.md
git -C "$T/repo" commit -q -m docs
run_push
expect_rc "missing remote-tracking ref still pushes" 0
if grep -q '^check $' "$T/check.log"; then
	ok "missing remote-tracking ref takes the full check"
else
	bad "missing remote-tracking ref used --skip-nix: $(cat "$T/check.log")"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
