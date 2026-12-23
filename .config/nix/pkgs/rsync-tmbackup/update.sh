#!/usr/bin/env bash
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)

sha=$(curl -fsSL "https://api.github.com/repos/laurent22/rsync-time-backup/commits/master" | jq -r '.sha')
url="https://raw.githubusercontent.com/laurent22/rsync-time-backup/$sha/rsync_tmbackup.sh"
date=$(curl -fsSL "https://api.github.com/repos/laurent22/rsync-time-backup/commits/$sha" | jq -r '.commit.committer.date | .[0:10]')

version="0-unstable-$date"

current_url=$(sed -n 's/^[[:space:]]*url = "\(.*\)";/\1/p' "$DIR/default.nix" | head -1)
current_version=$(sed -n 's/^[[:space:]]*version = "\(.*\)";/\1/p' "$DIR/default.nix" | head -1)
if [ "$url" = "$current_url" ] && [ "$version" = "$current_version" ]; then
  echo "rsync-tmbackup: already at $sha ($date)"
  exit 0
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
curl -fL -o "$tmp" "$url"
hash=$(nix hash file --type sha256 "$tmp")

sed -i.bak "s|version = \".*\";|version = \"$version\";|" "$DIR/default.nix"
sed -i.bak "s|hash = \".*\";|hash = \"$hash\";|" "$DIR/default.nix"
sed -i.bak "s|url = \".*/rsync_tmbackup.sh\";|url = \"$url\";|" "$DIR/default.nix"
rm -f "$DIR/default.nix.bak"

echo "Updated rsync-tmbackup to $sha ($date)"
