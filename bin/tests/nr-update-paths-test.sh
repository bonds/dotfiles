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

# Collect relative paths from the two shapes nr.fish uses after `cd`ing to
# .config/nix: `bash <path>/update.sh` and `alejandra <file.nix> ...`.
paths="$T/paths"
: > "$paths"
sed -n 's/^[[:space:]]*bash \([^[:space:]]*update\.sh\).*/\1/p' "$NR_SRC" >> "$paths"
sed -n 's/^[[:space:]]*alejandra \(.*\)$/\1/p' "$NR_SRC" | tr ' ' '\n' | grep '\.nix$' >> "$paths" || true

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
	printf '            bash modules/overlays/gone/update.sh\n'
	printf '            alejandra modules/overlays/gone/default.nix\n'
} > "$fixture"
found="$(sed -n 's/^[[:space:]]*bash \([^[:space:]]*update\.sh\).*/\1/p' "$fixture")"
if [ "$found" = "modules/overlays/gone/update.sh" ]; then
	ok "the scanner extracts update.sh paths"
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
