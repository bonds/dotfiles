#!/usr/bin/env bash
# Smoke-test the freshly built steam package (called by `nr-pins verify`).
# usage: verify-darwin.sh <system-path> <pname> <package-out-path>
set -euo pipefail
. "$(dirname "$0")/../lib-verify.sh"

[ "$2" = "steam" ] || {
    echo "verify: unexpected package name '$2'" >&2
    exit 1
}
app="$3/Applications/Steam.app"
[ -d "$app" ] || {
    echo "verify: $app is missing from the built package" >&2
    exit 1
}
# undmg must preserve Valve's Developer ID signature + notarization ticket; a
# broken seal makes macOS refuse to launch the app.
if ! codesign --verify --deep --strict "$app" > /dev/null 2>&1; then
    echo "verify: $app fails 'codesign --verify --deep --strict' — the signature seal is broken" >&2
    codesign --verify --deep --strict "$app" 2>&1 | head -3 >&2
    exit 1
fi
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2> /dev/null || true)"
[ "$bundle_id" = "com.valvesoftware.steam" ] || {
    echo "verify: $app has unexpected CFBundleIdentifier '$bundle_id'" >&2
    exit 1
}
[ -x "$app/Contents/MacOS/steam_osx" ] || {
    echo "verify: $app/Contents/MacOS/steam_osx is missing or not executable" >&2
    exit 1
}
# The update-manifest bootstrapper must be universal (x86_64 + arm64); the
# website steam.dmg is Intel-only and triggers the macOS 28 Rosetta warning.
archs="$(lipo -archs "$app/Contents/MacOS/steam_osx" 2>/dev/null || true)"
case " $archs " in
    *" arm64 "*)
        ;;
    *)
        echo "verify: $app/Contents/MacOS/steam_osx is not arm64-capable (archs: '$archs')" >&2
        exit 1
        ;;
esac
