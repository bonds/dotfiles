#!/usr/bin/env bash
# Bump pkgs/xboxctl to the latest xboxctl release.
#
# xboxctl is a prebuilt-binary package, not a flake input, so `nr --update`
# cannot bump it with `nix flake update` — it runs this script instead (see the
# overlay-pin section of nr-pins). The script only rewrites the version and the
# two hash lines in default.nix, so the resulting diff is pin-only and
# `nr-pins diagnose` can revert a release that fails to build or breaks the
# smoke test.
#
# Hashes come from the release's .sha256 sidecars, so no asset is downloaded
# here; nix fetches (and verifies against these) at build time.
#
# Usage: update.sh
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
REPO="bb441db/xboxctl"

tag=$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" | jq -r '.tag_name // empty')
if [ -z "$tag" ]; then
    echo "xboxctl: could not resolve the latest release" >&2
    exit 1
fi
version=${tag#v}

# SRI, because that is what the derivation pins. `nix hash to-sri` is gone in
# some newer nix builds (Lix here still has it), so fall back to `convert`.
to_sri() {
    if nix hash to-sri --type sha256 "$1" 2> /dev/null; then
        return
    fi
    nix hash convert --hash-algo sha256 --to sri "$1"
}

hash_for() { # hash_for <asset-name> → SRI, or empty when the sidecar is missing
    local hex
    hex=$(curl -fsSL "https://github.com/$REPO/releases/download/$tag/$1.sha256" 2> /dev/null | awk '{print $1; exit}')
    [ -n "$hex" ] || return 0
    to_sri "$hex"
}

darwin=$(hash_for xboxctl-macos-aarch64)
linux=$(hash_for xboxctl-linux-x86_64)
if [ -z "$darwin" ] || [ -z "$linux" ]; then
    echo "xboxctl: $tag is missing xboxctl-macos-aarch64 or xboxctl-linux-x86_64" >&2
    exit 1
fi

current=$(sed -n 's/^  version = "\(.*\)";/\1/p' "$DIR/default.nix")
if [ "$version" = "$current" ] \
    && [ "$darwin" = "$(sed -n 's/^  hash = "\(.*\)";/\1/p' "$DIR/default.nix")" ] \
    && [ "$linux" = "$(sed -n 's/^  linuxHash = "\(.*\)";/\1/p' "$DIR/default.nix")" ]; then
    echo "xboxctl: already at $version"
    exit 0
fi

awk -v ver="$version" -v h="$darwin" -v lh="$linux" '
    /^  version = "/   { sub(/^  version = ".*";/, "  version = \"" ver "\";") }
    /^  hash = "/      { sub(/^  hash = ".*";/, "  hash = \"" h "\";") }
    /^  linuxHash = "/ { sub(/^  linuxHash = ".*";/, "  linuxHash = \"" lh "\";") }
    { print }
' "$DIR/default.nix" > "$DIR/default.nix.tmp" && mv "$DIR/default.nix.tmp" "$DIR/default.nix"

echo "xboxctl: $version (macos-aarch64 $darwin)"
