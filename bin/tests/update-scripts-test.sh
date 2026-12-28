#!/usr/bin/env bash
# update-scripts tests — the prebuilt-package updaters exit early when already
# current and use publisher digests instead of downloading large assets.
#
# Copies each updater and a tiny fixture of its pin file into a temp dir, with
# curl and nix stubbed so no network, download or real nix store is touched.
#
#   bash ~/bin/tests/update-scripts-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
NIXCFG="$ROOT/.config/nix"
T="$(mktemp -d "${TMPDIR:-/tmp}/update-scripts-tests.XXXXXX")" || exit 1
trap 'rm -rf "${T:?}"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

if ! command -v jq >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
	echo "update-scripts: jq or python3 not on PATH — skipping"
	exit 0
fi

# --- stubs -----------------------------------------------------------------
setup_stubs() {
	rm -rf "${T:?}/bin" "${T:?}/fx"
	mkdir -p "$T/bin" "$T/fx"
	: >"$T/curl.log"
	: >"$T/nix.log"
	cat >"$T/bin/nix" <<'NIX'
#!/usr/bin/env bash
printf 'nix %s\n' "$*" >>"$NIX_LOG"
if [ "${1:-}" = hash ] && [ "${2:-}" = to-sri ]; then
	hex=""
	for a in "$@"; do hex="$a"; done
	python3 -c 'import base64,sys; print("sha256-" + base64.b64encode(bytes.fromhex(sys.argv[1])).decode())' "$hex"
	exit 0
fi
if [ "${1:-}" = hash ] && [ "${2:-}" = file ]; then
	echo "${NIX_FILE_SRI:-sha256-FALLBACKDOWNLOAD}"
	exit 0
fi
exit 1
NIX
	cat >"$T/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"$CURL_LOG"
out=""
url=""
while [ $# -gt 0 ]; do
	case "$1" in
	-o) out="$2"; shift 2 ;;
	-*) shift ;;
	*) url="$1"; shift ;;
	esac
done
body=""
case "$url" in
*release.files.ghostty.org/appcast.xml) body="$FX/appcast.xml" ;;
*ghostty*Ghostty.dmg) body="$FX/ghostty.dmg" ;;
*api.github.com/repos/RightNow-AI/openfang/releases/latest) body="$FX/openfang.latest.json" ;;
*api.github.com/repos/maxgoedjen/secretive/releases/latest) body="$FX/secretive.latest.json" ;;
*api.github.com/repos/stablyai/orca/releases/latest) body="$FX/orca.latest.json" ;;
*api.github.com/repos/osaurus-ai/osaurus/releases/latest) body="$FX/osaurus.latest.json" ;;
*api.github.com/repos/zen-browser/desktop/releases/latest) body="$FX/zen.latest.json" ;;
*api.github.com/repos/anomalyco/opencode/git/refs/tags/v2*) body="$FX/opencode.tags.json" ;;
*api.github.com/repos/anomalyco/opencode/releases/tags/*) body="$FX/opencode.release.json" ;;
*registry.npmjs.org/*opencode*) body="$FX/opencode.npm.json" ;;
*openfang*OpenFang_aarch64.app.tar.gz | *orca-macos-arm64.dmg | *osaurus-ai/osaurus/releases/download/* | *zen-browser/desktop/releases/download/* | *anomalyco/opencode/releases/download/* | *maxgoedjen/secretive/releases/download/*)
	body="$FX/asset.bin"
	;;
*)
	echo "unexpected URL: $url" >&2
	exit 1
	;;
esac
if [ -n "$out" ]; then
	cp "$body" "$out"
else
	cat "$body"
fi
CURL
	chmod +x "$T/bin/nix" "$T/bin/curl"
}

run_updater() { # <script-relative-path> <fixture-dir> [extra env...]
	local fx="$2"
	shift 2
	printf 'dummy asset\n' >"$T/fx/$fx/asset.bin"
	printf 'dummy dmg\n' >"$T/fx/$fx/ghostty.dmg"
	out=$(cd "$T/fx/$fx" && env PATH="$T/bin:$PATH" CURL_LOG="$T/curl.log" NIX_LOG="$T/nix.log" \
		FX="$T/fx/$fx" NIX_FILE_SRI="${NIX_FILE_SRI:-sha256-FALLBACKDOWNLOAD}" "$@" \
		bash "$T/fx/$fx/update.sh" 2>&1)
	rc=$?
}

# Copy an updater and give it a fixture default.nix (and sources.json if needed).
fixture_for() { # <rel> <name>
	local rel="$1" name="$2"
	mkdir -p "$T/fx/$name"
	cp "$NIXCFG/$rel" "$T/fx/$name/update.sh"
	chmod +x "$T/fx/$name/update.sh"
}

appcast() { # <version>
	cat >"$T/fx/ghostty/appcast.xml" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel><item>
    <enclosure url="https://release.files.ghostty.org/$1/Ghostty.dmg"/>
    <sparkle:shortVersionString>$1</sparkle:shortVersionString>
  </item></channel>
</rss>
XML
}

# 1. Every overlay updater exits early at its current version without fetching
#    the release asset.
echo "update-scripts: early exit"

setup_stubs
fixture_for modules/overlays/ghostty/update.sh ghostty
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/ghostty/default.nix"
appcast 1.2.3
run_updater modules/overlays/ghostty/update.sh ghostty
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already at 1.2.3' && ok "ghostty exits early" || bad "ghostty: rc=$rc $out"
grep -q 'Ghostty.dmg' "$T/curl.log" && bad "ghostty downloaded the dmg at the same version" || ok "ghostty did not download at the same version"

setup_stubs
fixture_for modules/overlays/openfang/update.sh openfang
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/openfang/default.nix"
printf '{"tag_name":"v1.2.3","assets":[]}\n' >"$T/fx/openfang/openfang.latest.json"
run_updater modules/overlays/openfang/update.sh openfang
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already at 1.2.3' && ok "openfang exits early" || bad "openfang: rc=$rc $out"
grep -q 'OpenFang_aarch64' "$T/curl.log" && bad "openfang downloaded the asset at the same version" || ok "openfang did not download at the same version"

setup_stubs
fixture_for modules/overlays/secretive/update.sh secretive
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/secretive/default.nix"
printf '{"tag_name":"v1.2.3","assets":[]}\n' >"$T/fx/secretive/secretive.latest.json"
run_updater modules/overlays/secretive/update.sh secretive
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already at 1.2.3' && ok "secretive exits early" || bad "secretive: rc=$rc $out"
grep -q 'Secretive.zip' "$T/curl.log" && bad "secretive downloaded the zip at the same version" || ok "secretive did not download at the same version"

setup_stubs
fixture_for modules/overlays/orca-ade/update.sh orca
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/orca/default.nix"
printf '{"tag_name":"v1.2.3","assets":[]}\n' >"$T/fx/orca/orca.latest.json"
run_updater modules/overlays/orca-ade/update.sh orca
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already at 1.2.3' && ok "orca-ade exits early" || bad "orca: rc=$rc $out"
grep -q 'orca-macos-arm64.dmg' "$T/curl.log" && bad "orca downloaded the dmg at the same version" || ok "orca-ade did not download at the same version"

setup_stubs
fixture_for modules/overlays/osaurus/update.sh osaurus
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/osaurus/default.nix"
printf '{"tag_name":"1.2.3","assets":[]}\n' >"$T/fx/osaurus/osaurus.latest.json"
run_updater modules/overlays/osaurus/update.sh osaurus
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already at 1.2.3' && ok "osaurus exits early" || bad "osaurus: rc=$rc $out"
grep -q 'Osaurus-' "$T/curl.log" && bad "osaurus downloaded the dmg at the same version" || ok "osaurus did not download at the same version"

setup_stubs
fixture_for modules/overlays/zen-browser/update.sh zen
printf '{"version":"1.2.3"}\n' >"$T/fx/zen/sources.json"
printf '{"tag_name":"1.2.3","assets":[]}\n' >"$T/fx/zen/zen.latest.json"
run_updater modules/overlays/zen-browser/update.sh zen
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already at 1.2.3' && ok "zen-browser exits early" || bad "zen: rc=$rc $out"
grep -q 'zen.macos-universal.dmg\|zen.linux-x86_64' "$T/curl.log" && bad "zen downloaded assets at the same version" || ok "zen-browser did not download at the same version"

setup_stubs
fixture_for modules/overlays/opencode/update.sh opencode
printf '{\n  cliVersion = "2.1.2";\n  cliHash = "sha256-old";\n  desktopVersion = "2.1.2";\n  desktopHash = "sha256-old";\n}\n' >"$T/fx/opencode/default.nix"
printf '[{"ref":"refs/tags/v2.1.2"}]\n' >"$T/fx/opencode/opencode.tags.json"
run_updater modules/overlays/opencode/update.sh opencode
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already at 2.1.2' && ok "opencode exits early" || bad "opencode: rc=$rc $out"
grep -q 'registry.npmjs.org\|releases/download' "$T/curl.log" && bad "opencode fetched metadata/assets at the same version" || ok "opencode only checked the tag at the same version"

# 2. A version bump uses publisher digests without downloading the asset.
echo "update-scripts: digest fast path"
hex="00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
want_sri="$(python3 -c 'import base64,sys; print("sha256-" + base64.b64encode(bytes.fromhex(sys.argv[1])).decode())' "$hex")"

setup_stubs
fixture_for modules/overlays/orca-ade/update.sh orca
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/orca/default.nix"
printf '{"tag_name":"v2.0.0","assets":[{"name":"orca-macos-arm64.dmg","digest":"sha256:%s"}]}\n' "$hex" >"$T/fx/orca/orca.latest.json"
run_updater modules/overlays/orca-ade/update.sh orca
[ "$rc" -eq 0 ] && ok "orca-ade bump exits 0" || bad "orca bump: rc=$rc $out"
grep -q 'version = "2.0.0"' "$T/fx/orca/default.nix" && ok "orca-ade version rewritten" || bad "orca version: $(cat "$T/fx/orca/default.nix")"
grep -qF "hash = \"$want_sri\"" "$T/fx/orca/default.nix" && ok "orca-ade hash from GitHub digest" || bad "orca hash: $(cat "$T/fx/orca/default.nix")"
grep -q 'orca-macos-arm64.dmg' "$T/curl.log" && bad "orca bump downloaded the dmg" || ok "orca-ade bump did not download the dmg"
if grep -q 'nix hash file' "$T/nix.log"; then bad "orca bump hashed a downloaded file"; else ok "orca bump used digest conversion only"; fi

setup_stubs
fixture_for modules/overlays/secretive/update.sh secretive
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/secretive/default.nix"
printf '{"tag_name":"v2.0.0","assets":[{"name":"Secretive.zip","digest":"sha256:%s"}]}\n' "$hex" >"$T/fx/secretive/secretive.latest.json"
run_updater modules/overlays/secretive/update.sh secretive
[ "$rc" -eq 0 ] && ok "secretive bump exits 0" || bad "secretive bump: rc=$rc $out"
grep -q 'version = "2.0.0"' "$T/fx/secretive/default.nix" && ok "secretive version rewritten" || bad "secretive version: $(cat "$T/fx/secretive/default.nix")"
grep -qF "hash = \"$want_sri\"" "$T/fx/secretive/default.nix" && ok "secretive hash from GitHub digest" || bad "secretive hash: $(cat "$T/fx/secretive/default.nix")"
grep -q 'Secretive.zip' "$T/curl.log" && bad "secretive bump downloaded the zip" || ok "secretive bump did not download the zip"
if grep -q 'nix hash file' "$T/nix.log"; then bad "secretive bump hashed a downloaded file"; else ok "secretive bump used digest conversion only"; fi

setup_stubs
fixture_for modules/overlays/zen-browser/update.sh zen
printf '{"version":"1.2.3"}\n' >"$T/fx/zen/sources.json"
hex2="ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100"
want2="$(python3 -c 'import base64,sys; print("sha256-" + base64.b64encode(bytes.fromhex(sys.argv[1])).decode())' "$hex2")"
printf '{"tag_name":"2.0.0","assets":[{"name":"zen.macos-universal.dmg","digest":"sha256:%s"},{"name":"zen.linux-x86_64.tar.xz","digest":"sha256:%s"}]}\n' "$hex" "$hex2" >"$T/fx/zen/zen.latest.json"
run_updater modules/overlays/zen-browser/update.sh zen
[ "$rc" -eq 0 ] && ok "zen-browser bump exits 0" || bad "zen bump: rc=$rc $out"
jq -e --arg d "$want_sri" --arg l "$want2" '.version == "2.0.0" and .["aarch64-darwin"].hash == $d and .["x86_64-linux"].hash == $l' "$T/fx/zen/sources.json" >/dev/null \
	&& ok "zen-browser sources.json carries both digest hashes" || bad "zen sources: $(cat "$T/fx/zen/sources.json")"
grep -q 'zen.macos-universal.dmg\|zen.linux-x86_64' "$T/curl.log" && bad "zen bump downloaded assets" || ok "zen-browser bump did not download assets"

setup_stubs
fixture_for modules/overlays/opencode/update.sh opencode
printf '{\n  cliVersion = "1.2.3";\n  cliHash = "sha256-old";\n  desktopVersion = "1.2.3";\n  desktopHash = "sha256-old";\n}\n' >"$T/fx/opencode/default.nix"
printf '[{"ref":"refs/tags/v2.0.0"}]\n' >"$T/fx/opencode/opencode.tags.json"
printf '{"dist":{"tarball":"https://registry.npmjs.org/@opencode/cli-darwin-arm64/-/cli-darwin-arm64-2.0.0.tgz","integrity":"sha512-FIXTUREINTEGRITY=="}}\n' >"$T/fx/opencode/opencode.npm.json"
printf '{"assets":[{"name":"opencode-desktop-mac-arm64.zip","digest":"sha256:%s"}]}\n' "$hex" >"$T/fx/opencode/opencode.release.json"
run_updater modules/overlays/opencode/update.sh opencode
[ "$rc" -eq 0 ] && ok "opencode bump exits 0" || bad "opencode bump: rc=$rc $out"
grep -q 'cliVersion = "2.0.0"' "$T/fx/opencode/default.nix" && grep -qF 'cliHash = "sha512-FIXTUREINTEGRITY=="' "$T/fx/opencode/default.nix" \
	&& ok "opencode CLI pinned to npm sha512 integrity" || bad "opencode CLI: $(cat "$T/fx/opencode/default.nix")"
grep -q 'desktopVersion = "2.0.0"' "$T/fx/opencode/default.nix" && grep -qF "desktopHash = \"$want_sri\"" "$T/fx/opencode/default.nix" \
	&& ok "opencode desktop pinned from GitHub digest" || bad "opencode desktop: $(cat "$T/fx/opencode/default.nix")"
grep -q 'cli-darwin-arm64-2.0.0.tgz\|opencode-desktop-mac-arm64.zip' "$T/curl.log" && bad "opencode bump downloaded assets" || ok "opencode bump downloaded no assets"

# 3. Without a published digest the updater falls back to downloading + hashing.
echo "update-scripts: digest fallback"
setup_stubs
fixture_for modules/overlays/orca-ade/update.sh orca
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/orca/default.nix"
printf '{"tag_name":"v2.0.0","assets":[{"name":"orca-macos-arm64.dmg"}]}\n' >"$T/fx/orca/orca.latest.json"
NIX_FILE_SRI="sha256-DOWNLOADEDFALLBACK" run_updater modules/overlays/orca-ade/update.sh orca
[ "$rc" -eq 0 ] && grep -qF 'hash = "sha256-DOWNLOADEDFALLBACK"' "$T/fx/orca/default.nix" \
	&& ok "orca-ade falls back to download+hash when digest is absent" \
	|| bad "orca fallback: rc=$rc $out $(cat "$T/fx/orca/default.nix")"
grep -q 'orca-macos-arm64.dmg' "$T/curl.log" && ok "fallback actually downloaded the asset" || bad "fallback did not download"

setup_stubs
fixture_for modules/overlays/secretive/update.sh secretive
printf '{\n  version = "1.2.3";\n  hash = "sha256-old";\n}\n' >"$T/fx/secretive/default.nix"
printf '{"tag_name":"v2.0.0","assets":[{"name":"Secretive.zip"}]}\n' >"$T/fx/secretive/secretive.latest.json"
NIX_FILE_SRI="sha256-DOWNLOADEDFALLBACK" run_updater modules/overlays/secretive/update.sh secretive
[ "$rc" -eq 0 ] && grep -qF 'hash = "sha256-DOWNLOADEDFALLBACK"' "$T/fx/secretive/default.nix" \
	&& ok "secretive falls back to download+hash when digest is absent" \
	|| bad "secretive fallback: rc=$rc $out $(cat "$T/fx/secretive/default.nix")"
grep -q 'Secretive.zip' "$T/curl.log" && ok "secretive fallback actually downloaded the asset" || bad "secretive fallback did not download"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
