#!/usr/bin/env bash
# bootstrap tests — the three bare-repo layouts are recreated from a local
# fixture remote, without network access.
#
#   bash ~/bin/tests/bootstrap-test.sh
set -uo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BOOTSTRAP="$ROOT/bin/bootstrap"
T="$(mktemp -d "${TMPDIR:-/tmp}/bootstrap-tests.XXXXXX")" || exit 1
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

make_fixture() {
	rm -rf "${T:?}/fixture"
	mkdir -p "$T/fixture/.config/git/hooks" "$T/fixture/bin"
	printf '#!/bin/sh\nexit 0\n' >"$T/fixture/.config/git/hooks/post-receive"
	chmod +x "$T/fixture/.config/git/hooks/post-receive"
	printf 'hello from fixture\n' >"$T/fixture/README.md"
	git init -q "$T/fixture"
	git -C "$T/fixture" symbolic-ref HEAD refs/heads/main
	git -C "$T/fixture" add .
	git -C "$T/fixture" commit -q -m initial
}

run_bootstrap() { # <home> <args...>
	local home="$1"
	shift
	out=$(HOME="$home" bash "$BOOTSTRAP" --remote "$T/fixture" "$@" 2>&1)
	rc=$?
}

echo "bootstrap"
make_fixture

# 1. accismus: nested bare repo + edit worktree, hooks path and sophrosyne remote.
mkdir -p "$T/home-acc"
run_bootstrap "$T/home-acc" --host accismus
expect_rc "accismus bootstrap succeeds" 0
gd="$T/home-acc/.local/share/dotfiles/bare"
if [ -d "$gd" ] && [ "$(git --git-dir="$gd" config --get core.hooksPath)" = "$T/home-acc/.config/git/hooks" ]; then
	ok "accismus sets core.hooksPath"
else
	bad "accismus hooksPath wrong: $(git --git-dir="$gd" config --get core.hooksPath 2>/dev/null)"
fi
if [ "$(git --git-dir="$gd" config --get status.showUntrackedFiles)" = "no" ]; then
	ok "accismus hides untracked files"
else
	bad "accismus showUntrackedFiles wrong"
fi
if [ "$(git --git-dir="$gd" config --get remote.sophrosyne.url)" = "scott@home.ggr.com:~/.local/share/dotfiles" ]; then
	ok "accismus adds the sophrosyne remote"
else
	bad "accismus sophrosyne remote missing"
fi
if [ -f "$T/home-acc/.local/share/dotfiles/worktree/README.md" ] &&
	[ -f "$T/home-acc/README.md" ] &&
	[ -x "$T/home-acc/.config/git/hooks/post-receive" ]; then
	ok "accismus checks out worktree and HOME with hooks"
else
	bad "accismus checkout incomplete"
fi
expect_out "accismus prints next steps" "nr (or nr --wait)"

# 2. Existing checkout is refused, not overwritten.
printf 'do not clobber\n' >"$T/home-acc/README.md"
run_bootstrap "$T/home-acc" --host accismus
expect_rc "existing checkout is refused" 1
expect_out "refusal names the path" "already exists"
if [ "$(cat "$T/home-acc/README.md")" = "do not clobber" ]; then
	ok "existing file was not overwritten"
else
	bad "existing checkout was modified"
fi

# 3. sophrosyne: flat bare repo at ~/.local/share/dotfiles, work tree HOME.
mkdir -p "$T/home-soph"
run_bootstrap "$T/home-soph" --host sophrosyne
expect_rc "sophrosyne bootstrap succeeds" 0
gd="$T/home-soph/.local/share/dotfiles"
if [ "$(git --git-dir="$gd" config --get core.bare)" = "true" ] &&
	[ -f "$T/home-soph/README.md" ] &&
	[ -x "$T/home-soph/.config/git/hooks/post-receive" ]; then
	ok "sophrosyne flat bare repo checks out HOME"
else
	bad "sophrosyne layout incomplete"
fi

# 4. metanoia: flat bare repo at ~/.config/dotfiles.
mkdir -p "$T/home-meta"
run_bootstrap "$T/home-meta" --host metanoia
expect_rc "metanoia bootstrap succeeds" 0
gd="$T/home-meta/.config/dotfiles"
if [ "$(git --git-dir="$gd" config --get core.bare)" = "true" ] && [ -f "$T/home-meta/README.md" ]; then
	ok "metanoia flat bare repo checks out HOME"
else
	bad "metanoia layout incomplete"
fi

# 5. --dry-run prints commands and creates nothing.
mkdir -p "$T/home-dry"
run_bootstrap "$T/home-dry" --host accismus --dry-run
expect_rc "dry run exits 0" 0
expect_out "dry run prints the clone" "git clone --bare"
if [ ! -e "$T/home-dry/.local/share/dotfiles/bare" ]; then
	ok "dry run created nothing"
else
	bad "dry run created the git dir"
fi

# 6. Unknown host is a usage error.
mkdir -p "$T/home-bad"
run_bootstrap "$T/home-bad" --host nowhere
expect_rc "unknown host exits 2" 2
expect_out "unknown host is named" "unknown host: nowhere"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
