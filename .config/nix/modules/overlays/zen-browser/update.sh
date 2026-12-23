#!/usr/bin/env bash
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
SOURCES="$DIR/sources.json"

echo "Checking zen-browser latest version from GitHub releases..."
# zen-browser tags look like "1.22.3b" (no 'v' prefix)
release_json=$(curl -fsSL https://api.github.com/repos/zen-browser/desktop/releases/latest)
version=$(echo "$release_json" | jq -r '.tag_name')

if [ -z "$version" ] || [ "$version" = "null" ]; then
  echo "ERROR: Could not parse latest version" >&2
  exit 1
fi
echo "Latest version: $version"

current=$(jq -r '.version // empty' "$SOURCES" 2>/dev/null || true)
if [ "$version" = "$current" ]; then
  echo "zen-browser: already at $version"
  exit 0
fi

# Look up GitHub's published sha256 digest for one asset (empty when absent).
# GitHub publishes a per-asset digest as part of every release; using it avoids
# downloading the assets in the update script and lets nix fetch only what
# changed, once, at build time. A jq lookup keeps this free of associative
# arrays, so it runs on macOS's bash 3.2.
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

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

# Fetch an asset, verify it against GitHub's published digest, and print its SRI
# hash. Only used when GitHub has no published digest for an asset.
fetch_verified() {
  local asset="$1"
  local url="https://github.com/zen-browser/desktop/releases/download/${version}/${asset}"
  local file="$TMPDIR/$asset"

  echo "Downloading $url ..." >&2
  curl -fsSL -o "$file" "$url"

  local expected
  expected=$(published_digest "$asset")
  if [ -n "$expected" ]; then
    local hex
    hex=$(shasum -a 256 -b "$file" | awk '{print $1}')
    if [ "$hex" != "$expected" ]; then
      echo "ERROR: $asset downloaded bytes do not match GitHub's published digest" >&2
      echo "  got (downloaded):   sha256:$hex" >&2
      echo "  published (GitHub): sha256:$expected" >&2
      exit 1
    fi
    echo "OK: $asset verified (sha256:$hex matches GitHub)" >&2
  else
    echo "WARNING: no published digest for $asset; skipping verification" >&2
  fi

  nix hash file --type sha256 "$file"
}

# Prefer GitHub's published digest (no download); fall back to downloading and
# hashing only for an asset that lacks one. Two platforms share this overlay: the
# darwin build takes the universal .dmg, the Linux build the x86_64 tarball.
hash_for() {
  local asset="$1" expected
  expected=$(published_digest "$asset")
  if [ -n "$expected" ]; then
    echo "OK: $asset hash from GitHub's published digest (sha256:$expected)" >&2
    to_sri "$expected"
  else
    echo "WARNING: no published digest for $asset; downloading to hash" >&2
    fetch_verified "$asset"
  fi
}

darwin_hash=$(hash_for "zen.macos-universal.dmg")
linux_hash=$(hash_for "zen.linux-x86_64.tar.xz")

echo "darwin SRI: $darwin_hash"
echo "linux  SRI: $linux_hash"

# Rewrite sources.json with the fresh version, URLs and hashes. The URLs are
# derived from the version so they always track the asset just verified.
jq -n \
  --arg version "$version" \
  --arg dh "$darwin_hash" \
  --arg lh "$linux_hash" \
  '{
    version: $version,
    "aarch64-darwin": {
      url: ("https://github.com/zen-browser/desktop/releases/download/" + $version + "/zen.macos-universal.dmg"),
      hash: $dh
    },
    "x86_64-linux": {
      url: ("https://github.com/zen-browser/desktop/releases/download/" + $version + "/zen.linux-x86_64.tar.xz"),
      hash: $lh
    }
  }' > "$SOURCES.tmp" && mv "$SOURCES.tmp" "$SOURCES"

echo "Updated zen-browser overlay to version $version"
