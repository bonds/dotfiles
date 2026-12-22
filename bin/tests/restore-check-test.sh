#!/usr/bin/env bash
# restore-check tests — the local-only restore checklist, against a throwaway
# HOME and stubbed credential tools (no hardware, Keychain, or network).
#
#   bash ~/bin/tests/restore-check-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
RESTORE="$ROOT/bin/restore-check"
BASH_BIN="$(command -v bash)"
T="$(mktemp -d "${TMPDIR:-/tmp}/restore-check-tests.XXXXXX")" || exit 1
trap 'rm -rf "${T:?}"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
expect_rc() {
	if [ "$rc" -eq "$2" ]; then ok "$1 (exit $2)"; else bad "$1 (exit $rc, want $2): $out"; fi
}
expect_out() {
	if printf '%s' "$out" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — no '$2' in: $out"; fi
}

setup() {
	rm -rf "${T:?}/home" "${T:?}/age" "${T:?}/agenix" "${T:?}/agenix.d1" "${T:?}/bin"
	mkdir -p "$T/home/.config/nix" "$T/home/.config/git/hooks" \
		"$T/home/.config/passage/store" "$T/age" "$T/agenix" "$T/bin"
	printf 'flake\n' >"$T/home/.config/nix/flake.nix"
	printf '#!/bin/sh\nexit 0\n' >"$T/home/.config/git/hooks/pre-commit"
	chmod +x "$T/home/.config/git/hooks/pre-commit"
	printf 'AGE-PLUGIN-YUBIKEY-TEST\n' >"$T/home/.config/passage/identities"
	printf 'AGE-ENCRYPTED\n' >"$T/home/.config/passage/store/NIX_CONFIG.age"
	printf 'AGE-SECRET-KEY-TEST\n' >"$T/age/identity"
	printf 'secret\n' >"$T/agenix/hermes-deepinfra"
	printf 'dst-token\n' >"$T/dst-token"
	: >"$T/secretive.sock"
	cat >"$T/bin/passage" <<'SH'
#!/bin/sh
exit 0
SH
	cat >"$T/bin/age-plugin-yubikey" <<'SH'
#!/bin/sh
if [ "${STUB_FAIL:-}" = yubikey ]; then echo "no YubiKey found" >&2; exit 1; fi
echo "# Serial: 12345678"
exit 0
SH
	cat >"$T/bin/gh" <<'SH'
#!/bin/sh
if [ "${STUB_FAIL:-}" = gh ]; then echo "You are not logged into any GitHub hosts" >&2; exit 1; fi
echo "Logged in to github.com"
exit 0
SH
	cat >"$T/bin/ssh-add" <<'SH'
#!/bin/sh
if [ "${STUB_NO_IDS:-}" = 1 ]; then exit 1; fi
if [ "${STUB_FAIL:-}" = ssh ]; then echo "Error connecting to agent" >&2; exit 2; fi
echo "256 SHA256:test (ED25519)"
exit 0
SH
	cat >"$T/bin/security" <<'SH'
#!/bin/sh
if [ "${STUB_FAIL:-}" = security ]; then exit 1; fi
exit 0
SH
	chmod +x "$T/bin/passage" "$T/bin/age-plugin-yubikey" "$T/bin/gh" "$T/bin/ssh-add" "$T/bin/security"
}

run_check() { # <platform> <host> [VAR=value...]
	local platform="$1" host="$2"
	shift 2
	out=$(env HOME="$T/home" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
		RESTORE_CHECK_PLATFORM="$platform" RESTORE_CHECK_HOST="$host" \
		RESTORE_CHECK_AGE_IDENTITY="$T/age/identity" \
		RESTORE_CHECK_AGENIX_DIR="$T/agenix" \
		RESTORE_CHECK_SECRETIVE_SOCKET="$T/secretive.sock" \
		RESTORE_CHECK_DST_TOKEN="$T/dst-token" \
		"$@" "$BASH_BIN" "$RESTORE" 2>&1)
	rc=$?
}

echo "restore-check"

# 1. Healthy accismus: every macOS check passes.
setup
run_check Darwin accismus
expect_rc "healthy accismus passes" 0
expect_out "checks Secretive" "Secretive SSH agent"
expect_out "checks passage/YubiKey" "passage/YubiKey"
expect_out "checks passage store" "passage store"
expect_out "checks gh auth" "gh auth"
expect_out "checks Keychain token" "gh-public Keychain token"
expect_out "checks agenix identity" "agenix identity"
expect_out "checks agenix secrets" "agenix secrets"

# 2. Missing Secretive socket.
setup
rm "$T/secretive.sock"
run_check Darwin accismus
expect_rc "missing Secretive socket fails" 1
expect_out "missing socket is named" "socket not found"

# 3. Reachable agent with no identities.
setup
run_check Darwin accismus STUB_NO_IDS=1
expect_rc "agent with no identities fails" 1
expect_out "no identities is named" "no identities loaded"

# 4. Missing passage command.
setup
rm "$T/bin/passage"
run_check Darwin accismus
expect_rc "missing passage fails" 1
expect_out "missing passage is named" "passage is not on PATH"

# 5. YubiKey not detected.
setup
run_check Darwin accismus STUB_FAIL=yubikey
expect_rc "missing YubiKey fails" 1
expect_out "YubiKey failure is reported" "age-plugin-yubikey --list failed"

# 6. gh not logged in.
setup
run_check Darwin accismus STUB_FAIL=gh
expect_rc "missing gh auth fails" 1
expect_out "gh failure is reported" "not logged in"

# 7. Missing public_repo Keychain token.
setup
run_check Darwin accismus STUB_FAIL=security
expect_rc "missing Keychain token fails" 1
expect_out "Keychain failure is reported" "missing Keychain item"

# 8. Missing agenix identity.
setup
rm "$T/age/identity"
run_check Darwin accismus
expect_rc "missing agenix identity fails" 1
expect_out "agenix identity failure is reported" "agenix identity"

# 9. No decrypted agenix secrets.
setup
rm "$T/agenix/hermes-deepinfra"
run_check Darwin accismus
expect_rc "empty agenix mount fails" 1
expect_out "empty agenix mount is reported" "no decrypted secrets"

# 10. Linux sophrosyne: skips macOS-only checks and checks its DST token.
setup
run_check Linux sophrosyne
expect_rc "healthy Linux sophrosyne passes" 0
expect_out "Secretive is skipped on Linux" "macOS only"
expect_out "checks the DST token" "sophrosyne DST token"

# 11. Missing sophrosyne DST token.
setup
rm "$T/dst-token"
run_check Linux sophrosyne
expect_rc "missing DST token fails" 1
expect_out "DST token failure is reported" "missing or empty: $T/dst-token"

# 12. macOS mounts /run/agenix as a symlink to a versioned directory.
setup
mv "$T/agenix" "$T/agenix.d1"
ln -s "$T/agenix.d1" "$T/agenix"
run_check Darwin accismus
expect_rc "symlinked agenix mount passes" 0
expect_out "symlinked agenix mount is read" "decrypted secrets present"

# 13. Missing or empty passage store.
setup
rm -rf "$T/home/.config/passage/store"
run_check Darwin accismus
expect_rc "missing passage store fails" 1
expect_out "missing passage store is named" "missing: $T/home/.config/passage/store"
setup
rm "$T/home/.config/passage/store/NIX_CONFIG.age"
run_check Darwin accismus
expect_rc "empty passage store fails" 1
expect_out "empty passage store is named" "no entries (*.age)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
