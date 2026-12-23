#!/usr/bin/env bash
# Bump modules/overlays/opencode/default.nix to the newest release on the
# OpenCode **V2** line.
#
# Why the V2 line is special (see default.nix for the full story):
#   - the GitHub "latest release" is ambiguous — the newest V1 and the newest
#     V2 are both live — so `releases/latest` must never pick a V2 version;
#   - the CLI is published on npm (payload @opencode/cli-darwin-arm64), so it
#     comes from the npm tarball and is pinned to npm's own sha512 integrity;
#   - the desktop app has no npm package — it comes from the release zip, which
#     V2 only started publishing at v2.2.5. Both pins move together, but a tag
#     without a desktop asset leaves that pin alone instead of faking it.
#
# Both halves use the version/URL metadata first and exit early when already at
# the latest tag. When a pin moves, its hash comes from the publisher's own
# metadata (npm dist.integrity, GitHub asset digest) without downloading the
# asset here; nix fetches it once at build time and verify-darwin.sh smoke-tests
# the built payload. Older releases without a GitHub digest fall back to
# downloading and verifying the zip against SHA256SUMS.
#
# Run by `nr --update` on accismus.
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
OVERLAY="$DIR/default.nix"
REPO=anomalyco/opencode
PLATFORM_PKG=@opencode/cli-darwin-arm64

die() {
  echo "ERROR: $*" >&2
  exit 1
}

to_sri() {
  if nix hash to-sri --type sha256 "$1" 2> /dev/null; then
    return
  fi
  nix hash convert --hash-algo sha256 --to sri "$1"
}

# Rewrite `  <name> = "…";` in the overlay. Used for both halves (CLI + desktop).
set_var() { # name value
  awk -v n="$1" -v v="$2" '
    $0 ~ "^  " n " = \"" { sub(/= ".*";$/, "= \"" v "\";") }
    { print }
  ' "$OVERLAY" > "$OVERLAY.tmp" && mv "$OVERLAY.tmp" "$OVERLAY"
}

# --- 1. Newest V2 tag -------------------------------------------------------
# Walk the v2.* git tags (not /releases/latest, which can and does still point
# at the V1 line). Sort -V handles 2.0.9 < 2.0.10. The `v2` prefix means a future
# V3 is ignored on purpose: moving lines is a manual decision, not a nightly one.
echo "Checking opencode V2 tags on GitHub..."
# `|| true` keeps `set -e` from exiting on an empty pipeline (curl 4xx, no tag
# matching, or an API rate limit) so the die below can explain what happened.
version=$(curl -fsSL "https://api.github.com/repos/$REPO/git/refs/tags/v2" \
  | jq -r '.[].ref | sub("^refs/tags/v"; "")' \
  | grep -E '^2\.[0-9]+\.[0-9]+$' \
  | sort -V \
  | tail -1 || true)

[ -n "$version" ] || die "found no v2.x.y tags for $REPO"
echo "Latest V2 tag: $version"

current_cli=$(awk -F'"' '/^  cliVersion = /{ print $2; exit }' "$OVERLAY")
current_desktop=$(awk -F'"' '/^  desktopVersion = /{ print $2; exit }' "$OVERLAY")
if [ "$version" = "$current_cli" ] && [ "$version" = "$current_desktop" ]; then
  echo "opencode: already at $version"
  exit 0
fi

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

# --- 2. CLI pin from npm metadata ------------------------------------------
if [ "$version" != "$current_cli" ]; then
  echo "Resolving $PLATFORM_PKG@$version on npm..."
  meta_url="https://registry.npmjs.org/${PLATFORM_PKG/@/%40}/$version"
  meta=$(curl -fsSL "$meta_url") || die "npm has no $PLATFORM_PKG@$version (is the V2 CLI published there?)"

  tarball=$(echo "$meta" | jq -r '.dist.tarball // empty')
  integrity=$(echo "$meta" | jq -r '.dist.integrity // empty')
  [ -n "$tarball" ] || die "$PLATFORM_PKG@$version has no dist.tarball"
  case "$integrity" in
    sha512-*) ;;
    *) die "$PLATFORM_PKG@$version has no sha512 dist.integrity" ;;
  esac

  # npm's dist.integrity is already an SRI hash (sha512). Pin it directly: nix
  # verifies the fetched tarball against it, and verify-darwin.sh checks the
  # binary's --version and config compatibility after the build.
  cli_hash="$integrity"
  echo "OK: CLI hash from npm dist.integrity ($cli_hash)"

  set_var cliVersion "$version"
  set_var cliHash "$cli_hash"

  grep -q "^  cliVersion = \"$version\";" "$OVERLAY" \
    || die "failed to rewrite cliVersion in $OVERLAY"
  grep -qF "cliHash = \"$cli_hash\";" "$OVERLAY" \
    || die "failed to rewrite cliHash in $OVERLAY"

  echo "Updated opencode CLI pin to V2 $version"
else
  echo "opencode: CLI already at $version"
fi

# --- 3. Desktop pin from release metadata ----------------------------------
# The desktop app has no npm package, so it comes from the release zip — which
# the V2 line only started shipping at v2.2.5. Bump it from the same tag, but
# only when the asset is actually there: a tag without a desktop build must
# leave the previous pin intact (an older desktop still runs next to a newer
# CLI) instead of writing a URL that 404s. Prefer GitHub's published asset
# digest; fall back to downloading, cross-checking SHA256SUMS and verifying the
# bundle layout only when the digest is absent.
desktop_asset=opencode-desktop-mac-arm64.zip
desktop_url="https://github.com/$REPO/releases/download/v$version/$desktop_asset"

if [ "$version" != "$current_desktop" ]; then
  release_json=$(curl -fsSL "https://api.github.com/repos/$REPO/releases/tags/v$version" 2>/dev/null || true)
  asset_count=$(printf '%s' "$release_json" \
    | jq -r --arg name "$desktop_asset" '[.assets[]? | select(.name == $name)] | length' 2>/dev/null || echo 0)

  if [ "$asset_count" != 0 ]; then
    desktop_digest=$(printf '%s' "$release_json" \
      | jq -r --arg name "$desktop_asset" \
          '.assets[] | select(.name == $name and .digest != null) | .digest | sub("^sha256:"; "")' 2>/dev/null || true)

    if [ -n "$desktop_digest" ]; then
      desktop_hash=$(to_sri "$desktop_digest")
      echo "OK: desktop hash from GitHub's published digest (sha256:$desktop_digest)"
    else
      echo "WARNING: no published digest for $desktop_asset; downloading to verify"
      dzip="$tmpdir/$desktop_asset"
      echo "Downloading $desktop_url ..."
      curl -fsSL -o "$dzip" "$desktop_url"

      # GitHub release assets carry no integrity metadata of their own, but
      # upstream publishes a SHA256SUMS file next to them — same idea as the npm
      # dist.integrity check above, so a truncated CDN response cannot stamp a
      # wrong hash.
      sums=$(curl -fsSL "https://github.com/$REPO/releases/download/v$version/SHA256SUMS" 2>/dev/null || true)
      want_sha=$(printf '%s\n' "$sums" | awk -v f="$desktop_asset" '$2 == f { print $1 }')
      got_sha=$(shasum -a 256 "$dzip" | awk '{ print $1 }')
      if [ -z "$want_sha" ]; then
        echo "WARN: no SHA256SUMS entry for $desktop_asset at v$version — relying on the SRI pin and the build-time verify"
      elif [ "$want_sha" != "$got_sha" ]; then
        die "downloaded desktop zip does not match the release's SHA256SUMS
  got:  $got_sha
  want: $want_sha"
      fi
      [ -z "$want_sha" ] || echo "OK: desktop zip matches the release SHA256SUMS ($got_sha)"

      unzip -Z1 "$dzip" > "$tmpdir/desktop-files.txt"
      grep -qx 'OpenCode.app/Contents/Info.plist' "$tmpdir/desktop-files.txt" \
        || die "$desktop_asset has no OpenCode.app/Contents/Info.plist — the bundle layout no longer matches upstream's"
      if ! grep -qx 'OpenCode.app/Contents/Resources/app-update.yml' "$tmpdir/desktop-files.txt"; then
        echo "OK: $desktop_asset ships no app-update.yml (upstream dropped the auto-updater)"
      fi

      # The bundle must be the version the tag names: a stale CDN copy or the
      # wrong platform builds fine and only fails much later, in verify-darwin.sh.
      mkdir -p "$tmpdir/d"
      unzip -qo "$dzip" -d "$tmpdir/d" 'OpenCode.app/Contents/Info.plist'
      bundle_ver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
        "$tmpdir/d/OpenCode.app/Contents/Info.plist" 2>/dev/null || true)
      [ "$bundle_ver" = "$version" ] \
        || die "$desktop_asset reports CFBundleShortVersionString '$bundle_ver', expected '$version'"

      desktop_hash=$(nix hash file --type sha256 "$dzip")
      echo "Desktop SRI hash: $desktop_hash"
    fi

    set_var desktopVersion "$version"
    set_var desktopHash "$desktop_hash"

    grep -q "^  desktopVersion = \"$version\";" "$OVERLAY" \
      || die "failed to rewrite desktopVersion in $OVERLAY"
    grep -qF "desktopHash = \"$desktop_hash\";" "$OVERLAY" \
      || die "failed to rewrite desktopHash in $OVERLAY"
    echo "Updated opencode-desktop pin to V2 $version"
  else
    # Not a failure: a packaging-only tag can ship the CLI without a desktop
    # build. Say so loudly — a desktop that silently stops tracking the CLI is
    # the exact drift this overlay was written to end.
    pinned=$(awk -F'"' '/^  desktopVersion = /{ print $2 }' "$OVERLAY")
    echo "WARN: no $desktop_asset at v$version — leaving opencode-desktop pinned at $pinned."
  fi
else
  echo "opencode: desktop already at $version"
fi
