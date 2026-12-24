#!/usr/bin/env bash
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
SOURCES="$DIR/sources.json"
URL="https://cdn.fastly.steamstatic.com/client/installer/steam.dmg"

echo "Checking Steam macOS bootstrapper..."
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
curl -fsSL -o "$tmp" "$URL"
hash=$(nix hash file --type sha256 "$tmp")

current=$(jq -r '.hash // empty' "$SOURCES" 2>/dev/null || true)
if [ "$hash" = "$current" ]; then
  echo "steam: already current"
  exit 0
fi

# The DMG URL is unversioned and its Info.plist has no CFBundleShortVersionString,
# so stamp the bump with the date; the hash is what actually pins the bytes.
version=$(date -u +%Y.%m.%d)

jq -n \
  --arg version "$version" \
  --arg url "$URL" \
  --arg hash "$hash" \
  '{version: $version, url: $url, hash: $hash}' > "$SOURCES.tmp" && mv "$SOURCES.tmp" "$SOURCES"

echo "Updated steam overlay to $version"
