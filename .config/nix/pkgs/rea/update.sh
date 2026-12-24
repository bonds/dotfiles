#!/usr/bin/env bash
# Bump pkgs/rea to the latest `rea-agents-*` GitHub release.
#
# REA is a local source package, not a flake input, so `nr --update` runs this
# script instead of `nix flake update`. It rewrites only the `version` and
# `hash` lines in default.nix, so nr-pins can revert a bad release to the last
# committed pin.
#
# Usage: update.sh
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
REPO="morluto/rea"

tag=$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" | jq -r '.tag_name // empty')
case "$tag" in
rea-agents-*) ;;
*)
    echo "rea: unexpected latest release tag: ${tag:-<none>}" >&2
    exit 1
    ;;
esac
version=${tag#rea-agents-}

current=$(sed -n 's/^  version = "\(.*\)";/\1/p' "$DIR/default.nix")
if [ "$version" = "$current" ]; then
    echo "rea: already at $version"
    exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "https://github.com/$REPO/archive/refs/tags/$tag.tar.gz" -o "$tmp/src.tar.gz"
mkdir -p "$tmp/src"
tar -xzf "$tmp/src.tar.gz" --strip-components=1 -C "$tmp/src"

hex=$(nix hash path "$tmp/src")
if ! sri=$(nix hash to-sri --type sha256 "$hex" 2> /dev/null); then
    sri=$(nix hash convert --hash-algo sha256 --to sri "$hex")
fi
if [ -z "$sri" ]; then
    echo "rea: could not compute the source hash" >&2
    exit 1
fi

awk -v ver="$version" -v h="$sri" '
    /^  version = "/ { sub(/^  version = ".*";/, "  version = \"" ver "\";") }
    /^  hash = "/    { sub(/^  hash = ".*";/, "  hash = \"" h "\";") }
    { print }
' "$DIR/default.nix" > "$DIR/default.nix.tmp" && mv "$DIR/default.nix.tmp" "$DIR/default.nix"

echo "rea: $version ($sri)"
