#!/usr/bin/env bash
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
SOURCES="$DIR/sources.json"
MANIFEST="https://client-update.steamstatic.com/steam_client_osx"
BASE="https://client-update.steamstatic.com"

echo "Checking Steam macOS universal bootstrapper from the update manifest..."
manifest=$(curl -fsSL "$MANIFEST")
file=$(printf '%s\n' "$manifest" | grep -o 'appdmg_osx\.zip\.[0-9a-f]*' | head -1)
if [ -z "$file" ]; then
  echo "ERROR: appdmg_osx entry not found in $MANIFEST" >&2
  exit 1
fi
url="$BASE/$file"

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
curl -fsSL -o "$tmp" "$url"
hash=$(nix hash file --type sha256 "$tmp")

current=$(jq -r '.hash // empty' "$SOURCES" 2>/dev/null || true)
if [ "$hash" = "$current" ]; then
  echo "steam: already current"
  exit 0
fi

# The manifest URL is unversioned and the bootstrapper's Info.plist version
# (6.1) changes separately from the manifest hash, so stamp the bump with the
# date; the hash is what actually pins the bytes.
version=$(date -u +%Y.%m.%d)

jq -n \
  --arg version "$version" \
  --arg url "$url" \
  --arg hash "$hash" \
  '{version: $version, url: $url, hash: $hash}' > "$SOURCES.tmp" && mv "$SOURCES.tmp" "$SOURCES"

echo "Updated steam overlay to $version"
