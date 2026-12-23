#!/usr/bin/env bash
# nr-update-paths tests — every relative update path named by `nr --update`
# must exist in the flake tree.
#
# `nr --update` runs `bash <overlay>/update.sh` and `alejandra <file>` after
# cd'ing into `$HOME/.config/nix`. A removed overlay left a dangling command
# there (daisydisk-overlay, removed 2026-12-03), so `nr --update` printed noise
# every time until this check caught it. The test reads nr.fish itself, not a
# duplicate list, so new update steps are covered as soon as they are wired in.
#
#   bash ~/bin/tests/nr-update-paths-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
NR_SRC="$ROOT/.config/fish/functions/nr.fish"
FLAKE="$ROOT/.config/nix"
T="$(mktemp -d "${TMPDIR:-/tmp}/nr-update-paths-tests.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

# Collect relative paths nr.fish uses after `cd`ing to .config/nix: every
# `<overlay-or-pkg>/update.sh` token (they now live in script lists run in
# parallel) and every `alejandra <file.nix> ...` path.
paths="$T/paths"
: > "$paths"
grep -oE '(modules/overlays|pkgs)/[^"[:space:]]*update\.sh' "$NR_SRC" >> "$paths" || true
sed -n 's/^[[:space:]]*alejandra \(.*\)$/\1/p' "$NR_SRC" | tr ' ' '\n' | grep '\.nix$' >> "$paths" || true
# Keep the order deterministic and drop duplicates.
sort -u "$paths" -o "$paths"

if [ ! -s "$paths" ]; then
	bad "found no update paths in nr.fish"
else
	ok "found update paths in nr.fish"
fi

while IFS= read -r rel; do
	[ -n "$rel" ] || continue
	case "$rel" in
	/* | '$HOME'* | *'$'*)
		# Dynamic or absolute paths are not relative to the flake tree.
		continue
		;;
	esac
	if [ -e "$FLAKE/$rel" ]; then
		ok "$rel exists"
	else
		bad "$rel is referenced by nr.fish but missing under .config/nix"
	fi
done < "$paths"

# Self-check: the scanner must notice a missing path in a fixture copy.
fixture="$T/nr.fish"
{
	printf '            set -a _nr_update_scripts modules/overlays/gone/update.sh\n'
	printf '            bash modules/overlays/also-gone/update.sh\n'
	printf '            alejandra modules/overlays/gone/default.nix\n'
} > "$fixture"
found="$(grep -oE '(modules/overlays|pkgs)/[^"[:space:]]*update\.sh' "$fixture" | sort -u | tr '\n' ' ')"
if [ "$found" = "modules/overlays/also-gone/update.sh modules/overlays/gone/update.sh " ]; then
	ok "the scanner extracts update.sh paths from both shapes"
else
	bad "scanner missed update.sh path: $found"
fi
found="$(sed -n 's/^[[:space:]]*alejandra \(.*\)$/\1/p' "$fixture" | tr ' ' '\n' | grep '\.nix$' || true)"
if [ "$found" = "modules/overlays/gone/default.nix" ]; then
	ok "the scanner extracts alejandra paths"
else
	bad "scanner missed alejandra path: $found"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
