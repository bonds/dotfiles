#!/usr/bin/env bash
# hm-links tests — audit, --fix, --scan and --generation against a throwaway
# $HOME and a fake home-manager generation. Covers the two failure classes the
# script exists for (directory-symlink orphan, stale/missing links), conflict
# preservation, and the report-only --scan path.
#
#   bash ~/bin/tests/hm-links-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HM_LINKS="$(cd "$HERE/.." && pwd)/hm-links"
T="$(mktemp -d "${TMPDIR:-/tmp}/hm-links-tests.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

expect_rc() {
	if [ "$rc" -eq "$2" ]; then ok "$1 (exit $2)"; else bad "$1 (exit $rc, want $2)"; fi
}
expect_out() {
	if printf '%s' "$out" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — no '$2' in: $out"; fi
}
expect_no_out() {
	if printf '%s' "$out" | grep -qF -- "$2"; then bad "$1 — unexpected '$2' in: $out"; else ok "$1"; fi
}

check() {
	out=$(HOME="$T/home" bash "$HM_LINKS" "$@" 2>&1)
	rc=$?
}

REL_FILES=".config/app/a.conf .config/app/b.conf .pi/agent/skills/foo/SKILL.md"

setup() {
	rm -rf "${T:?}/home" "${T:?}/gen" "${T:?}/store"
	mkdir -p "$T/home" "$T/gen" "$T/store/hash-home-manager-files"
	HF="$T/store/hash-home-manager-files"
	ln -s "$HF" "$T/gen/home-files"
	for rel in $REL_FILES; do
		mkdir -p "$HF/$(dirname "$rel")"
		printf 'managed:%s\n' "$rel" >"$HF/$rel"
	done
}

link_rel() {
	mkdir -p "$T/home/$(dirname "$1")"
	ln -sfn "$HF/$1" "$T/home/$1"
}

link_all() {
	for rel in $REL_FILES; do link_rel "$rel"; done
}

echo "hm-links"

# 1. Clean tree located through the current-home gcroot.
setup
mkdir -p "$T/home/.local/state/home-manager/gcroots"
ln -s "$T/gen" "$T/home/.local/state/home-manager/gcroots/current-home"
link_all
check
expect_rc "clean tree via current-home gcroot" 0
expect_out "clean tree summary" "hm-links: 0 problem(s)"
expect_no_out "clean tree reports no problems" "MISSING"

# 2. Missing gcroot.
setup
check
expect_rc "missing current-home gcroot" 2
expect_out "missing gcroot message" "no current home-manager generation"

# 3. Generation without home-files.
setup
rm "$T/gen/home-files"
check --generation "$T/gen"
expect_rc "generation without home-files" 2
expect_out "missing home-files message" "home-files is missing"

# 4. Empty generation.
setup
rm -rf "$HF/.config" "$HF/.pi"
check --generation "$T/gen"
expect_rc "generation with no managed files" 2
expect_out "empty generation message" "no managed files"

# 5. Argument errors and help.
setup
check --bogus
expect_rc "unknown option" 2
expect_out "unknown option message" "unknown option: --bogus"
check --generation
expect_rc "--generation without a path" 2
expect_out "--generation argument message" "--generation needs a path"
check --help
expect_rc "--help" 0
expect_out "--help prints usage" "Usage:"

# 6. --quiet on a clean tree prints only the summary.
setup
link_all
check --quiet --generation "$T/gen"
expect_rc "--quiet clean tree" 0
if [ "$out" = "hm-links: 0 problem(s)" ]; then ok "--quiet prints only the summary"; else bad "--quiet output: $out"; fi

# 7. Missing link: audit reports it, --fix creates it.
setup
link_rel .config/app/a.conf
link_rel .config/app/b.conf
check --generation "$T/gen"
expect_rc "missing link audit" 1
expect_out "missing link named" "MISSING $T/home/.pi/agent/skills/foo/SKILL.md"
check --fix --generation "$T/gen"
expect_rc "missing link repaired" 0
expect_out "missing link action" "linked: $T/home/.pi/agent/skills/foo/SKILL.md"
expect_out "missing link fixed summary" "hm-links: fixed 1, remaining 0"
if [ "$(readlink "$T/home/.pi/agent/skills/foo/SKILL.md")" = "$HF/.pi/agent/skills/foo/SKILL.md" ]; then
	ok "missing link points into the current generation"
else
	bad "missing link target: $(readlink "$T/home/.pi/agent/skills/foo/SKILL.md")"
fi
check --generation "$T/gen"
expect_rc "clean after repair" 0

# 8. Stale link to an old generation: audit reports it, --fix relinks it.
setup
link_all
ln -sfn "$T/store/old-home-manager-files/.config/app/a.conf" "$T/home/.config/app/a.conf"
check --generation "$T/gen"
expect_rc "stale link audit" 1
expect_out "stale link named" "STALE $T/home/.config/app/a.conf"
check --fix --generation "$T/gen"
expect_rc "stale link repaired" 0
expect_out "stale link action" "relinked: $T/home/.config/app/a.conf"
expect_out "stale link fixed summary" "hm-links: fixed 1, remaining 0"
if [ "$(readlink "$T/home/.config/app/a.conf")" = "$HF/.config/app/a.conf" ]; then
	ok "stale link repointed to the current generation"
else
	bad "stale link target: $(readlink "$T/home/.config/app/a.conf")"
fi

# 9. Directory-symlink orphan: audit reports it; --fix replaces it with a real
#    directory and links the managed files inside it.
setup
rm -rf "$T/home/.config/app"
mkdir -p "$T/home/.config" "$T/store/old-home-manager-files/.config/app"
ln -s "$T/store/old-home-manager-files/.config/app" "$T/home/.config/app"
link_rel .pi/agent/skills/foo/SKILL.md
check --generation "$T/gen"
expect_rc "directory-symlink orphan audit" 1
expect_out "directory symlink named" "DIR-SYMLINK $T/home/.config/app"
check --fix --generation "$T/gen"
expect_rc "directory-symlink orphan repaired" 0
expect_out "directory symlink action" "unlinked directory symlink: $T/home/.config/app"
expect_out "directory symlink fixed summary" "hm-links: fixed 3, remaining 0"
if [ ! -L "$T/home/.config/app" ] && [ -d "$T/home/.config/app" ]; then
	ok "directory symlink replaced by a real directory"
else
	bad "directory symlink still present"
fi
if [ "$(readlink "$T/home/.config/app/a.conf")" = "$HF/.config/app/a.conf" ] &&
	[ "$(readlink "$T/home/.config/app/b.conf")" = "$HF/.config/app/b.conf" ]; then
	ok "managed files inside the replaced directory are linked"
else
	bad "managed files inside the replaced directory are wrong"
fi
check --generation "$T/gen"
expect_rc "clean after directory repair" 0

# 10. Conflicting real file: audit reports it and --fix leaves it alone.
setup
link_all
rm "$T/home/.config/app/b.conf"
printf 'local edit\n' >"$T/home/.config/app/b.conf"
check --generation "$T/gen"
expect_rc "conflict audit" 1
expect_out "conflict named" "CONFLICT $T/home/.config/app/b.conf"
check --fix --generation "$T/gen"
expect_rc "conflict remains after --fix" 1
expect_out "conflict fixed summary" "hm-links: fixed 0, remaining 1"
if [ ! -L "$T/home/.config/app/b.conf" ] && [ "$(cat "$T/home/.config/app/b.conf")" = "local edit" ]; then
	ok "conflicting real file is preserved"
else
	bad "conflicting real file was changed"
fi
check --generation "$T/gen"
expect_rc "conflict still reported" 1

# 11. Identical real file: acceptable, left in place.
setup
link_all
rm "$T/home/.config/app/b.conf"
cp "$HF/.config/app/b.conf" "$T/home/.config/app/b.conf"
check --generation "$T/gen"
expect_rc "identical real file is clean" 0
expect_out "identical real file summary" "hm-links: 0 problem(s)"
check --fix --generation "$T/gen"
expect_rc "identical real file repaired as no-op" 0
expect_out "identical real file fixed summary" "hm-links: fixed 0, remaining 0"
if [ ! -L "$T/home/.config/app/b.conf" ] && cmp -s "$HF/.config/app/b.conf" "$T/home/.config/app/b.conf"; then
	ok "identical real file stays a real file"
else
	bad "identical real file was replaced"
fi

# 12. --scan reports links to unmanaged home-manager paths; --fix does not remove them.
setup
link_all
mkdir -p "$T/home/.config/old"
ln -s "$T/store/old-home-manager-files/.config/old/link" "$T/home/.config/old/link"
check --generation "$T/gen"
expect_rc "unmanaged link ignored without --scan" 0
check --scan --generation "$T/gen"
expect_rc "orphan found by --scan" 1
expect_out "orphan named" "ORPHAN $T/home/.config/old/link"
check --fix --scan --generation "$T/gen"
expect_rc "orphan remains after --fix --scan" 1
expect_out "orphan scan fixed summary" "hm-links: fixed 0, remaining 1"
if [ -L "$T/home/.config/old/link" ]; then
	ok "orphan link is not removed"
else
	bad "orphan link was removed"
fi
check --scan --quiet --generation "$T/gen"
expect_rc "quiet scan still reports orphan" 1
expect_out "quiet scan summary" "hm-links: 1 problem(s)"
expect_out "quiet scan names orphan" "ORPHAN $T/home/.config/old/link"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
