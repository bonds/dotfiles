#!/usr/bin/env bash
# check tests — bin/check's argument handling, abort paths, and the --skip-nix
# split between the fast checks and the Nix checks.
#
# Runs against a throwaway tree with stub docs-check/tests and a fake `nix`
# that executes the devShell helper with fake tools, so no real test suite,
# ShellCheck run or Nix build is invoked.
#
#   bash ~/bin/tests/check-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CHECK_SRC="$ROOT/bin/check"
HELPER_SRC="$ROOT/bin/check-devshell"
T="$(mktemp -d "${TMPDIR:-/tmp}/check-tests.XXXXXX")" || exit 1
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
	rm -rf "${T:?}/tree" "${T:?}/bin" "${T:?}/log" "${T:?}/home"
	mkdir -p "$T/tree/bin/darwin" "$T/tree/.config/nix/modules" "$T/bin" "$T/log" "$T/home"
	cp "$CHECK_SRC" "$T/tree/bin/check"
	cp "$HELPER_SRC" "$T/tree/bin/check-devshell"
	chmod +x "$T/tree/bin/check" "$T/tree/bin/check-devshell"
	printf 'flake\n' >"$T/tree/.config/nix/flake.nix"
	# Nested scripts prove shellcheck is not limited to bin/* and hooks.
	printf '#!/usr/bin/env bash\necho nested\n' >"$T/tree/bin/darwin/nested"
	printf '#!/bin/sh\necho nixscript\n' >"$T/tree/.config/nix/modules/nested.sh"
	printf 'function fixture\nend\n' >"$T/tree/.config/nix/fixture.fish"
	# A fish script without the .fish extension must still be syntax-checked.
	printf '#!/usr/bin/env fish\nfunction fixture\nend\n' >"$T/tree/bin/darwin/fishscript"
	chmod +x "$T/tree/bin/darwin/fishscript"
	printf 'print("fixture")\n' >"$T/tree/.config/nix/fixture.py"
	cat >"$T/bin/nix" <<'NIX'
#!/usr/bin/env bash
printf 'nix %s\n' "$*" >>"$NIX_LOG"
if [ "${1:-}" = develop ]; then
	shift
	while [ $# -gt 0 ] && [ "$1" != --command ]; do shift; done
	if [ "${1:-}" = --command ]; then
		shift
		exec "$@"
	fi
fi
if [ "${1:-}" = eval ] && [ -n "${EVAL_FAIL_TARGET:-}" ]; then
	case "$*" in
	*".#$EVAL_FAIL_TARGET"*)
		echo "error: fixture eval failure for $EVAL_FAIL_TARGET" >&2
		exit 1
		;;
	esac
fi
exit 0
NIX
	chmod +x "$T/bin/nix"
	for tool in fish_indent fish shellcheck ruff; do
		cat >"$T/bin/$tool" <<'TOOL'
#!/usr/bin/env bash
printf '%s %s\n' "$(basename "$0")" "$*" >>"$TOOL_LOG"
exit 0
TOOL
		chmod +x "$T/bin/$tool"
	done
	mkdir -p "$T/tree/bin/tests"
	cat >"$T/tree/bin/docs-check" <<'DOCS'
#!/usr/bin/env bash
printf 'docs-check\n' >>"$CHECK_LOG"
echo "docs-check: ok"
exit "${DOCS_RC:-0}"
DOCS
	cat >"$T/tree/bin/tests/run" <<'TESTS'
#!/usr/bin/env bash
printf 'tests/run\n' >>"$CHECK_LOG"
echo "tests: ok"
exit "${TESTS_RC:-0}"
TESTS
	chmod +x "$T/tree/bin/docs-check" "$T/tree/bin/tests/run"
	: >"$T/log/check"
	: >"$T/log/nix"
	: >"$T/log/tools"
	: >"$T/log/mem"
}

run_check() {
	out=$(HOME="$T/home" PATH="$T/bin:$PATH" CHECK_LOG="$T/log/check" NIX_LOG="$T/log/nix" \
		TOOL_LOG="$T/log/tools" MEM_LOG="$T/log/mem" MEM_RC="${MEM_RC:-0}" \
		EVAL_FAIL_TARGET="${EVAL_FAIL_TARGET:-}" \
		NR_CHECK_BACKGROUND="${NR_CHECK_BACKGROUND:-}" \
		"$T/tree/bin/check" "$@" 2>&1)
	rc=$?
}

echo "check"

# 1. --help and unknown arguments.
setup
run_check --help
expect_rc "--help exits 0" 0
expect_out "--help prints the header" "check — the single gate for a commit tree."
run_check --bogus
expect_rc "unknown argument exits 2" 2
expect_out "unknown argument is named" "unknown argument: --bogus"

# 2. --skip-nix runs docs-check, fish/shell lint, tests and ruff, but no flake checks.
setup
run_check --skip-nix
expect_rc "--skip-nix exits 0" 0
expect_out "--skip-nix runs docs-check" "docs-check: ok"
expect_out "--skip-nix runs tests" "tests: ok"
if grep -q '^nix develop .* --command .*check-devshell' "$T/log/nix" 2>/dev/null; then
	ok "--skip-nix runs the devShell helper once"
else
	bad "--skip-nix did not invoke check-devshell: $(cat "$T/log/nix" 2>/dev/null)"
fi
if grep -q '^fish_indent ' "$T/log/tools" 2>/dev/null &&
	grep -q '^fish --no-execute .*bin/darwin/fishscript' "$T/log/tools" 2>/dev/null &&
	grep -q '^shellcheck ' "$T/log/tools" 2>/dev/null &&
	grep -qF 'bin/darwin/nested' "$T/log/tools" 2>/dev/null &&
	grep -qF '.config/nix/modules/nested.sh' "$T/log/tools" 2>/dev/null; then
	ok "--skip-nix lints fish and all nested shell scripts"
else
	bad "--skip-nix missed a shell/fish check: $(cat "$T/log/tools" 2>/dev/null)"
fi
if grep -q '^ruff check ' "$T/log/tools" 2>/dev/null; then
	ok "--skip-nix runs ruff"
else
	bad "--skip-nix skipped ruff: $(cat "$T/log/tools" 2>/dev/null)"
fi
if grep -qE 'flake check|nix eval' "$T/log/nix" 2>/dev/null; then
	bad "--skip-nix invoked Nix checks: $(cat "$T/log/nix" 2>/dev/null)"
else
	ok "--skip-nix skips flake checks and evals"
fi

# 3. docs-check failure aborts before tests.
setup
out=$(PATH="$T/bin:$PATH" CHECK_LOG="$T/log/check" NIX_LOG="$T/log/nix" TOOL_LOG="$T/log/tools" \
	DOCS_RC=1 "$T/tree/bin/check" --skip-nix 2>&1)
rc=$?
expect_rc "docs-check failure exits 1" 1
expect_out "docs-check failure is reported" "docs-check FAILED"
if grep -q 'tests/run' "$T/log/check" 2>/dev/null || grep -q 'develop' "$T/log/nix" 2>/dev/null; then
	bad "tests or devShell ran after docs-check failed"
else
	ok "tests do not run after docs-check fails"
fi

# 4. tests failure exits 1.
setup
out=$(PATH="$T/bin:$PATH" CHECK_LOG="$T/log/check" NIX_LOG="$T/log/nix" TOOL_LOG="$T/log/tools" \
	TESTS_RC=1 "$T/tree/bin/check" --skip-nix 2>&1)
rc=$?
expect_rc "tests failure exits 1" 1
expect_out "tests failure is reported" "tests FAILED"

# 5. Full check runs ruff, flake checks and the direct evals.
setup
run_check
expect_rc "full check exits 0" 0
if grep -q '^ruff check ' "$T/log/tools" 2>/dev/null; then
	ok "full check runs ruff"
else
	bad "full check skipped ruff: $(cat "$T/log/tools" 2>/dev/null)"
fi
if grep -q 'nix flake check --no-build --all-systems' "$T/log/nix" 2>/dev/null &&
	grep -q 'nix flake check -L' "$T/log/nix" 2>/dev/null &&
	grep -q 'nix eval --raw .*darwinConfigurations.accismus' "$T/log/nix" 2>/dev/null; then
	ok "full check runs flake checks and direct evals"
else
	bad "full check skipped Nix checks: $(cat "$T/log/nix" 2>/dev/null)"
fi

# 5b. Host evals run in parallel: one failure still evaluates all three hosts,
#     and the failure is named.
setup
EVAL_FAIL_TARGET=nixosConfigurations.sophrosyne run_check
expect_rc "failed host eval exits 1" 1
expect_out "failed host eval is named" "check: direct eval of .#nixosConfigurations.sophrosyne FAILED."
if grep -q 'nix eval .*nixosConfigurations.metanoia' "$T/log/nix" &&
	grep -q 'nix eval .*darwinConfigurations.accismus' "$T/log/nix"; then
	ok "all host evals still run when one fails"
else
	bad "an eval was skipped after a sibling failed: $(cat "$T/log/nix")"
fi

# 5c. Background checks cap nix build fan-out (the daemon does not inherit nice).
setup
NR_CHECK_BACKGROUND=1 run_check
expect_rc "background check exits 0" 0
if grep -q 'nix flake check -L --no-write-lock-file --max-jobs 2 --cores 2' "$T/log/nix"; then
	ok "background check caps nix build jobs and cores"
else
	bad "background check did not cap nix builds: $(cat "$T/log/nix")"
fi
if grep -q 'nix flake check --no-build --all-systems --no-write-lock-file --max-jobs 2 --cores 2' "$T/log/nix"; then
	ok "background eval check also carries the caps"
else
	bad "background eval check missing caps: $(cat "$T/log/nix")"
fi

# 6. Local mem doctor runs only when ~/.local/share/agents exists.
setup
mkdir -p "$T/home/.local/share/agents"
cat >"$T/tree/bin/mem" <<'MEM'
#!/usr/bin/env bash
printf 'mem %s\n' "$*" >>"$MEM_LOG"
echo "mem doctor: fixture"
exit "${MEM_RC:-0}"
MEM
chmod +x "$T/tree/bin/mem"
run_check --skip-nix
expect_rc "local check passes with a clean mem doctor" 0
expect_out "local check reports mem doctor" "mem doctor: fixture"
if grep -q '^mem doctor$' "$T/log/mem" 2>/dev/null; then
	ok "mem doctor runs when the agents store exists"
else
	bad "mem doctor did not run: $(cat "$T/log/mem" 2>/dev/null)"
fi
setup
mkdir -p "$T/home/.local/share/agents"
cat >"$T/tree/bin/mem" <<'MEM'
#!/usr/bin/env bash
printf 'mem %s\n' "$*" >>"$MEM_LOG"
echo "mem doctor: failing fixture"
exit 1
MEM
chmod +x "$T/tree/bin/mem"
MEM_RC=1 run_check --skip-nix
expect_rc "mem doctor failure exits 1" 1
expect_out "mem doctor failure is reported" "mem doctor FAILED"
setup
run_check --skip-nix
if grep -q '^mem ' "$T/log/mem" 2>/dev/null; then
	bad "mem doctor ran without the agents store"
else
	ok "mem doctor is skipped without ~/.local/share/agents"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
