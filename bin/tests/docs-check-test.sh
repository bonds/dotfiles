#!/usr/bin/env bash
# docs-check test — the drift checker passes on the tree and fails on each kind
# of drift it claims to catch, and --fix repairs the generated counts.
#
# Works on a throwaway copy of the tree, so the real docs are never touched.
#
#   bash ~/bin/tests/docs-check-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/docs-check-tests.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

fresh() {
	rm -rf "$T/tree"
	mkdir -p "$T/tree"
	rsync -a --exclude .git "$ROOT/" "$T/tree/"
}

check() { # run docs-check in the copy; sets $out and $rc
	out=$(cd "$T/tree" && ./bin/docs-check "$@" 2>&1)
	rc=$?
}

echo "== docs-check: clean tree =="
fresh
check
[ "$rc" -eq 0 ] && ok "the real tree passes" || bad "clean tree failed: $out"
case "$out" in
*"docs-check: ok"*) ok "reports ok" ;;
*) bad "no ok line: $out" ;;
esac

echo "== docs-check: README skills table =="
fresh
grep -v '^| `memory` |' "$T/tree/README.md" >"$T/tree/README.tmp" && mv "$T/tree/README.tmp" "$T/tree/README.md"
check
[ "$rc" -ne 0 ] && ok "a missing skill row fails" || bad "skill drift passed"
case "$out" in
*"skills table drifts"*) ok "names the skills table" ;;
*) bad "no drift message: $out" ;;
esac

echo "== docs-check: pi counts and --fix =="
fresh
perl -0pi -e 's/19(\s+)extensions/18$1extensions/' "$T/tree/README.md"
check
[ "$rc" -ne 0 ] && ok "a stale extension count fails" || bad "count drift passed"
case "$out" in
*"README.md says 18 extensions"*) ok "names the stale count" ;;
*) bad "no count message: $out" ;;
esac
check --fix
[ "$rc" -eq 0 ] && ok "--fix repairs the generated counts" || bad "--fix failed: $out"
check
[ "$rc" -eq 0 ] && ok "the repaired tree passes" || bad "still failing: $out"

echo "== docs-check: an unlisted extension =="
fresh
printf '// fixture\n' >"$T/tree/.config/nix/pkgs/pi/extensions/zz-fixture.ts"
check
[ "$rc" -ne 0 ] && ok "a new extension without a table row fails" || bad "unlisted extension passed"
case "$out" in
*"Extensions table is missing zz-fixture"*) ok "names the missing extension" ;;
*) bad "no extension message: $out" ;;
esac

echo "== docs-check: a missing Layout path =="
fresh
rm -rf "$T/tree/.config/passage"
check
[ "$rc" -ne 0 ] && ok "a missing layout path fails" || bad "missing path passed"
case "$out" in
*"does not exist"*) ok "names the missing path" ;;
*) bad "no path message: $out" ;;
esac

echo "== docs-check: a broken relative link =="
fresh
printf '\n[missing](does-not-exist.md)\n' >>"$T/tree/README.md"
check
[ "$rc" -ne 0 ] && ok "a broken relative link fails" || bad "broken link passed"
case "$out" in
*"broken relative link: README.md -> does-not-exist.md"*) ok "names the broken link" ;;
*) bad "no link message: $out" ;;
esac

echo "== docs-check: a plan without a Status line =="
fresh
printf '# Fixture plan\n\nNo status here.\n' >"$T/tree/docs/plans/2026-12-31-fixture.md"
printf -- '- [fixture](2026-12-31-fixture.md)\n' >>"$T/tree/docs/plans/README.md"
check
[ "$rc" -ne 0 ] && ok "a plan with no Status line fails" || bad "missing plan status passed"
case "$out" in
*"2026-12-31-fixture.md has no Status line"*) ok "names the plan status" ;;
*) bad "no status message: $out" ;;
esac

echo "== docs-check: an unindexed plan =="
fresh
printf '# Fixture plan\n\nStatus: **proposed** (2026-12-31).\n' >"$T/tree/docs/plans/2026-12-31-fixture.md"
check
[ "$rc" -ne 0 ] && ok "a plan missing from the index fails" || bad "unindexed plan passed"
case "$out" in
*"2026-12-31-fixture.md is not listed"*) ok "names the unindexed plan" ;;
*) bad "no index message: $out" ;;
esac

echo "== docs-check: an unlisted bin script =="
fresh
printf '#!/bin/sh\nexit 0\n' >"$T/tree/bin/zz-fixture"
chmod +x "$T/tree/bin/zz-fixture"
check
[ "$rc" -ne 0 ] && ok "a new executable without an inventory entry fails" || bad "unlisted bin script passed"
case "$out" in
*"inventory.md Scripts section is missing bin/zz-fixture"*) ok "names the missing script" ;;
*) bad "no missing-script message: $out" ;;
esac

echo
printf 'summarized: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
