#!/usr/bin/env bash
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
OVERLAY="$DIR/default.nix"

echo "Checking OpenFang latest version from GitHub releases..."
release_json=$(curl -fsSL https://api.github.com/repos/RightNow-AI/openfang/releases/latest)
version=$(echo "$release_json" | jq -r '.tag_name | sub("^v"; "")')

if [ -z "$version" ] || [ "$version" = "null" ]; then
  echo "ERROR: Could not parse latest version" >&2
  exit 1
fi
echo "Latest version: $version"

current=$(sed -n 's/^[[:space:]]*version = "\(.*\)";/\1/p' "$OVERLAY" | head -1)
if [ "$version" = "$current" ]; then
  echo "openfang: already at $version"
  exit 0
fi

# Look up GitHub's published sha256 digest for one asset (empty when absent).
# GitHub publishes a per-asset digest as part of every release; using it avoids
# downloading the asset in the update script and lets nix fetch it once at build
# time. A jq lookup keeps this free of associative arrays, so it runs on macOS's
# bash 3.2.
published_digest() {
  echo "$release_json" \
    | jq -r --arg name "$1" \
        '.assets[] | select(.name == $name and .digest != null) | .digest | sub("^sha256:"; "")'
}

to_sri() {
  if nix hash to-sri --type sha256 "$1" 2> /dev/null; then
    return
  fi
  nix hash convert --hash-algo sha256 --to sri "$1"
}

ASSET="OpenFang_aarch64.app.tar.gz"
URL="https://github.com/RightNow-AI/openfang/releases/download/v${version}/${ASSET}"

expected=$(published_digest "$ASSET")
if [ -n "$expected" ]; then
  hash=$(to_sri "$expected")
  echo "OK: $ASSET hash from GitHub's published digest (sha256:$expected)"
else
  echo "WARNING: no published digest for $ASSET; downloading to hash"
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  echo "Downloading $URL ..."
  curl -fsSL -o "$tmp" "$URL"
  hash=$(nix hash file --type sha256 "$tmp")
fi
echo "SRI hash: $hash"

# Update the version literal and the fetchurl hash. Scoped rules:
#   - version line: the only `version = "<digits…>";`
#   - hash line:    the only `hash = "sha256-…";`
awk -v ver="$version" -v h="$hash" '
/^[[:space:]]*version = "[0-9.]+";/ { sub(/version = "[0-9.]+";/, "version = \"" ver "\";") }
/hash = "sha256-[^"]*";/        { sub(/hash = "sha256-[^"]*";/, "hash = \"" h "\";") }
{ print }
' "$OVERLAY" > "$OVERLAY.tmp" && mv "$OVERLAY.tmp" "$OVERLAY"

echo "Updated openfang overlay to version $version"
