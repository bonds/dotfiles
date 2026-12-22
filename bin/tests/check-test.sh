#!/usr/bin/env bash
# check tests — bin/check's argument handling, abort paths, and the --skip-nix
# split between the fast checks and the Nix checks.
#
# Runs against a throwaway tree with stub docs-check/tests and a fake `nix`,
# so no real test suite or Nix build is invoked.
#
#   bash ~/bin/tests/check-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK_SRC="$(cd "$HERE/../.." && pwd)/bin/check"
T="$(mktemp -d "${TMPDIR:-/tmp}/check-tests.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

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
	rm -rf "$T/tree" "$T/bin" "$T/log"
	mkdir -p "$T/tree/bin" "$T/tree/.config/nix" "$T/bin" "$T/log"
	cp "$CHECK_SRC" "$T/tree/bin/check"
	chmod +x "$T/tree/bin/check"
	printf 'flake\n' >"$T/tree/.config/nix/flake.nix"
	cat >"$T/bin/nix" <<'NIX'
#!/usr/bin/env bash
printf 'nix %s\n' "$*" >>"$NIX_LOG"
exit 0
NIX
	chmod +x "$T/bin/nix"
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
}

run_check() {
	out=$(PATH="$T/bin:$PATH" CHECK_LOG="$T/log/check" NIX_LOG="$T/log/nix" \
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

# 2. --skip-nix runs docs-check, fish/shell lint and tests, but no ruff or flake checks.
setup
run_check --skip-nix
expect_rc "--skip-nix exits 0" 0
expect_out "--skip-nix runs docs-check" "docs-check: ok"
expect_out "--skip-nix runs tests" "tests: ok"
if grep -q '^nix .*shellcheck' "$T/log/nix" 2>/dev/null; then
	ok "--skip-nix still runs shellcheck"
else
	bad "--skip-nix skipped shellcheck: $(cat "$T/log/nix" 2>/dev/null)"
fi
if grep -qE 'ruff|flake check|nix eval' "$T/log/nix" 2>/dev/null; then
	bad "--skip-nix invoked Nix checks: $(cat "$T/log/nix" 2>/dev/null)"
else
	ok "--skip-nix skips ruff, flake checks and evals"
fi

# 3. docs-check failure aborts before tests.
setup
out=$(PATH="$T/bin:$PATH" CHECK_LOG="$T/log/check" NIX_LOG="$T/log/nix" \
	DOCS_RC=1 "$T/tree/bin/check" --skip-nix 2>&1)
rc=$?
expect_rc "docs-check failure exits 1" 1
expect_out "docs-check failure is reported" "docs-check FAILED"
if grep -q 'tests/run' "$T/log/check" 2>/dev/null; then
	bad "tests ran after docs-check failed"
else
	ok "tests do not run after docs-check fails"
fi

# 4. tests failure exits 1.
setup
out=$(PATH="$T/bin:$PATH" CHECK_LOG="$T/log/check" NIX_LOG="$T/log/nix" \
	TESTS_RC=1 "$T/tree/bin/check" --skip-nix 2>&1)
rc=$?
expect_rc "tests failure exits 1" 1
expect_out "tests failure is reported" "tests FAILED"

# 5. Full check runs ruff, flake checks and the direct evals.
setup
run_check
expect_rc "full check exits 0" 0
if grep -q 'nix develop .* --command ruff check' "$T/log/nix" 2>/dev/null; then
	ok "full check runs ruff"
else
	bad "full check skipped ruff: $(cat "$T/log/nix" 2>/dev/null)"
fi
if grep -q 'nix flake check --no-build --all-systems' "$T/log/nix" 2>/dev/null &&
	grep -q 'nix flake check -L' "$T/log/nix" 2>/dev/null &&
	grep -q 'nix eval --raw .*darwinConfigurations.accismus' "$T/log/nix" 2>/dev/null; then
	ok "full check runs flake checks and direct evals"
else
	bad "full check skipped Nix checks: $(cat "$T/log/nix" 2>/dev/null)"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
