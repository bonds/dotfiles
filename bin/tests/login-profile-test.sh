#!/usr/bin/env bash
# login-profile-test.sh — macOS login profiles restore Nix profile PATH precedence.
#
# Sources .config/nix/modules/home/bash-profile.sh with a synthetic PATH ordered
# the way macOS /etc/profile's path_helper leaves it, and checks the result for
# sh and bash.
#
#   bash ~/bin/tests/login-profile-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PROFILE_SRC="$ROOT/.config/nix/modules/home/bash-profile.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/login-profile-tests.XXXXXX")" || exit 1
trap 'rm -rf "${T:?}"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

home="$T/home"
user="$(id -un)"
hm_bin="/etc/profiles/per-user/$user/bin"
nix_prefix="$home/.nix-profile/bin:$hm_bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin"
# Deliberately mimics the order left by path_helper, including a duplicate.
path_helper_path="/usr/local/bin:/usr/bin:/bin:/nix/var/nix/profiles/default/bin:$home/.nix-profile/bin:$hm_bin:/run/current-system/sw/bin:/run/current-system/sw/bin"
rest="/usr/local/bin:/usr/bin:/bin"

run_profile() { # <interpreter> <done-marker> <path>
	env -i HOME="$home" PATH="$3" __NIX_DARWIN_SET_ENVIRONMENT_DONE="$2" \
		"$1" -c '. "$1"; printf "%s" "$PATH"' sh "$PROFILE_SRC"
}

for interp in sh bash; do
	bin="$(command -v "$interp" 2>/dev/null || true)"
	if [ -z "$bin" ]; then
		printf '  SKIP  %s not found\n' "$interp"
		continue
	fi
	out="$(run_profile "$bin" 1 "$path_helper_path")"
	rc=$?
	if [ "$rc" -eq 0 ] && [ "$out" = "$nix_prefix:$rest" ]; then
		ok "$interp login PATH puts Nix profiles first without duplicates"
	else
		bad "$interp login PATH wrong (exit $rc): $out"
	fi
	out="$(run_profile "$bin" "" "$path_helper_path")"
	rc=$?
	if [ "$rc" -eq 0 ] && [ "$out" = "$path_helper_path" ]; then
		ok "$interp leaves PATH alone without the nix-darwin marker"
	else
		bad "$interp changed PATH without the done marker (exit $rc): $out"
	fi
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
