#!/usr/bin/env bash
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
OVERLAY="$DIR/default.nix"

echo "Checking Orca latest version from GitHub releases..."
# Orca tags look like "v1.4.218"; the overlay version is without the 'v'.
release_json=$(curl -fsSL https://api.github.com/repos/stablyai/orca/releases/latest)
version=$(echo "$release_json" | jq -r '.tag_name | sub("^v"; "")')

if [ -z "$version" ] || [ "$version" = "null" ]; then
  echo "ERROR: Could not parse latest version" >&2
  exit 1
fi
echo "Latest version: $version"

current=$(sed -n 's/^[[:space:]]*version = "\(.*\)";/\1/p' "$OVERLAY" | head -1)
if [ "$version" = "$current" ]; then
  echo "orca-ade: already at $version"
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

ASSET="orca-macos-arm64.dmg"
DOWNLOAD_URL="https://github.com/stablyai/orca/releases/download/v${version}/${ASSET}"

expected=$(published_digest "$ASSET")
if [ -n "$expected" ]; then
  hash=$(to_sri "$expected")
  echo "OK: $ASSET hash from GitHub's published digest (sha256:$expected)"
else
  echo "WARNING: no published digest for $ASSET; downloading to hash"
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  echo "Downloading $DOWNLOAD_URL ..."
  curl -fsSL -o "$tmp" "$DOWNLOAD_URL"
  hash=$(nix hash file --type sha256 "$tmp")
fi
echo "SRI hash: $hash"

# Update the version and hash literals. Patterns are anchored to line start.
awk -v ver="$version" -v h="$hash" '
/^[[:space:]]*version = "[0-9][^"]*";/ { sub(/version = "[^"]*";/, "version = \"" ver "\";") }
/^[[:space:]]*hash = "sha256-[^"]*";/  { sub(/hash = "sha256-[^"]*";/, "hash = \"" h "\";") }
{ print }
' "$OVERLAY" > "$OVERLAY.tmp" && mv "$OVERLAY.tmp" "$OVERLAY"

echo "Updated orca-ade overlay to version $version"
