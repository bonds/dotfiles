#!/usr/bin/env bash
# pre-commit tests — direct tools, devShell fallback, .pyc rejection, secret
# scan and fish format/syntax failures.
#
# Runs the real hook in a throwaway git repo with fake tools, so no real
# formatter, gitleaks binary or Nix evaluation is invoked.
#
#   bash ~/bin/tests/pre-commit-test.sh
set -uo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
HOOK_SRC="$ROOT/.config/git/hooks/pre-commit"
GIT_BIN="$(command -v git)"
T="$(mktemp -d "${TMPDIR:-/tmp}/pre-commit-tests.XXXXXX")" || exit 1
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
expect_log() { # file substring label
	if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else bad "$3 — no '$2' in $(cat "$1" 2>/dev/null)"; fi
}

setup() {
	rm -rf "${T:?}/repo" "${T:?}/bin" "${T:?}/nix.log" "${T:?}/tools.log"
	mkdir -p "$T/repo/.config/nix" "$T/repo/.config/git/hooks" "$T/bin"
	cp "$HOOK_SRC" "$T/repo/.config/git/hooks/pre-commit"
	: >"$T/repo/.config/nix/.gitleaks.toml"
	git init -q "$T/repo"
	git -C "$T/repo" symbolic-ref HEAD refs/heads/main
	cat >"$T/bin/nix" <<'SH'
#!/bin/sh
printf 'nix %s\n' "$*" >>"$NIX_LOG"
exit "${NIX_RC:-0}"
SH
	cat >"$T/bin/gitleaks" <<'SH'
#!/bin/sh
printf 'gitleaks %s\n' "$*" >>"$TOOLS_LOG"
exit "${GITLEAKS_RC:-0}"
SH
	cat >"$T/bin/alejandra" <<'SH'
#!/bin/sh
printf 'alejandra %s\n' "$*" >>"$TOOLS_LOG"
printf 'alejandra argc=%s\n' "$#" >>"$TOOLS_LOG"
exit "${ALEJANDRA_RC:-0}"
SH
	cat >"$T/bin/fish_indent" <<'SH'
#!/bin/sh
printf 'fish_indent %s\n' "$*" >>"$TOOLS_LOG"
printf 'fish_indent argc=%s\n' "$#" >>"$TOOLS_LOG"
exit "${FISH_INDENT_RC:-0}"
SH
	cat >"$T/bin/fish" <<'SH'
#!/bin/sh
printf 'fish %s\n' "$*" >>"$TOOLS_LOG"
printf 'fish argc=%s\n' "$#" >>"$TOOLS_LOG"
exit "${FISH_RC:-0}"
SH
	chmod +x "$T/bin/"*
	# Keep the host's git available without adding the whole host bin dir
	# (which would also expose real alejandra/fish/gitleaks and defeat the
	# fallback cases).
	ln -s "$GIT_BIN" "$T/bin/git"
}

stage() { # <path> <content>
	mkdir -p "$T/repo/$(dirname "$1")"
	printf '%s\n' "$2" >"$T/repo/$1"
	git -C "$T/repo" add "$1"
}

run_hook() {
	out=$(cd "$T/repo" && env PATH="$T/bin:/usr/bin:/bin" NIX_LOG="$T/nix.log" TOOLS_LOG="$T/tools.log" \
		"$@" sh "$T/repo/.config/git/hooks/pre-commit" 2>&1)
	rc=$?
}

echo "pre-commit"

# 1. Direct alejandra when installed.
setup
stage foo.nix '{ a = 1; }'
run_hook
expect_rc "formatted nix passes" 0
expect_log "$T/tools.log" "alejandra --check foo.nix" "runs alejandra directly"
if [ ! -s "$T/nix.log" ]; then ok "does not call nix when tools are present"; else bad "nix called despite tools: $(cat "$T/nix.log")"; fi

# 2. Missing alejandra falls back to the devShell.
setup
rm "$T/bin/alejandra"
stage foo.nix '{ a = 1; }'
run_hook
expect_rc "nix fallback passes" 0
expect_log "$T/nix.log" "develop path:.config/nix --command alejandra --check foo.nix" "falls back to devShell alejandra"

# 3. Missing fish tools fall back to the devShell for both format and syntax.
setup
rm "$T/bin/fish_indent" "$T/bin/fish"
stage foo.fish 'function x; end'
run_hook
expect_rc "fish fallback passes" 0
expect_log "$T/nix.log" "develop path:.config/nix --command fish_indent --check foo.fish" "falls back for fish_indent"
expect_log "$T/nix.log" "develop path:.config/nix --command fish --no-execute foo.fish" "falls back for fish syntax"

# 4. Missing gitleaks falls back to the devShell.
setup
rm "$T/bin/gitleaks"
stage README.md 'hello'
run_hook
expect_rc "gitleaks fallback passes" 0
expect_log "$T/nix.log" "develop path:.config/nix --command gitleaks git --staged -c .config/nix/.gitleaks.toml --no-banner" "falls back for gitleaks"

# 5. gitleaks failure blocks the commit.
setup
stage README.md 'hello'
run_hook GITLEAKS_RC=1
expect_rc "gitleaks failure exits 1" 1
expect_out "gitleaks failure is explained" "gitleaks found a potential secret"

# 6. .pyc files are rejected before the secret scan.
setup
stage bad.pyc 'compiled'
run_hook
expect_rc ".pyc is rejected" 1
expect_out ".pyc rejection is explained" "pyc files cannot be committed"
if [ ! -s "$T/tools.log" ]; then ok ".pyc rejection stops before gitleaks"; else bad "tools ran for a .pyc: $(cat "$T/tools.log")"; fi

# 7. Fish formatting failure.
setup
stage foo.fish 'function x; end'
run_hook FISH_INDENT_RC=1
expect_rc "unformatted fish exits 1" 1
expect_out "fish format failure is explained" "Fish file is not formatted correctly"

# 8. Fish syntax failure.
setup
stage foo.fish 'function x; end'
run_hook FISH_RC=1
expect_rc "invalid fish syntax exits 1" 1
expect_out "fish syntax failure is explained" "Syntax error in foo.fish"

# 9. Staged paths with spaces are passed intact to each tool.
setup
stage 'dir with space/foo bar.nix' '{ a = 1; }'
stage 'dir with space/foo bar.fish' 'function x; end'
run_hook
expect_rc "paths with spaces pass" 0
expect_log "$T/tools.log" "alejandra argc=2" "alejandra receives a spaced path as one argument"
expect_log "$T/tools.log" "fish_indent argc=2" "fish_indent receives a spaced path as one argument"
expect_log "$T/tools.log" "fish argc=2" "fish syntax receives a spaced path as one argument"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
