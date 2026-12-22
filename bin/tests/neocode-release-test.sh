#!/usr/bin/env bash
# neocode-release tests — versioning, flake.nix rewrite, release notes and the
# git push, against a throwaway repo and stub xcodebuild/hdiutil/gh/nix tools.
#
#   bash ~/bin/tests/neocode-release-test.sh
set -uo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
RELEASE="$ROOT/bin/neocode-release"
T="$(mktemp -d "${TMPDIR:-/tmp}/neocode-release-tests.XXXXXX")" || exit 1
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
	rm -rf "${T:?}/repo" "${T:?}/origin.git" "${T:?}/bin" "${T:?}/log" "${T:?}/build"
	mkdir -p "$T/bin" "$T/log"
	git init -q --bare "$T/origin.git"
	git init -q "$T/repo"
	git -C "$T/repo" symbolic-ref HEAD refs/heads/main
	git -C "$T/repo" config user.name t
	git -C "$T/repo" config user.email t@t
	git -C "$T/repo" remote add origin "$T/origin.git"
	cat >"$T/repo/flake.nix" <<'FLAKE'
{
  neocode = {
    version = "0.8.0";
    hash = "sha256-oldhash";
  };
}
FLAKE
	git -C "$T/repo" add flake.nix
	git -C "$T/repo" commit -q -m initial
	git -C "$T/repo" push -q origin main

	for tool in xcodebuild hdiutil nix-prefetch-url nix; do
		cat >"$T/bin/$tool" <<'TOOL'
#!/usr/bin/env bash
printf '%s %s\n' "$(basename "$0")" "$*" >>"$TOOL_LOG"
if [ "$(basename "$0")" = nix-prefetch-url ]; then
	echo "FAKEHASH"
elif [ "$(basename "$0")" = nix ]; then
	echo "sha256-FIXTUREHASH"
fi
exit 0
TOOL
		chmod +x "$T/bin/$tool"
	done
	cat >"$T/bin/gh" <<'GH'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$TOOL_LOG"
prev=
for arg in "$@"; do
	if [ "$prev" = "--notes-file" ] && [ -r "$arg" ]; then
		cat "$arg" >"$NOTES_OUT"
	fi
	prev=$arg
done
exit 0
GH
	chmod +x "$T/bin/gh"
	: >"$T/log/tools"
	: >"$T/log/notes"
}

run_release() {
	out=$(cd "$T" && PATH="$T/bin:$PATH" TOOL_LOG="$T/log/tools" NOTES_OUT="$T/log/notes" \
		NEOCODE_REPO="$T/repo" NEOCODE_VERSION="0.8.1" NEOCODE_BUILD_DIR="$T/build" \
		"$RELEASE" 2>&1)
	rc=$?
}

echo "neocode-release"

# 1. Dirty working tree (unstaged) is refused before building.
setup
printf '\n# edit\n' >>"$T/repo/flake.nix"
run_release
expect_rc "unstaged changes fail" 1
expect_out "unstaged changes are named" "uncommitted changes"
if [ -s "$T/log/tools" ]; then
	bad "tools ran on a dirty tree: $(cat "$T/log/tools")"
else
	ok "no build/release tools run on a dirty tree"
fi

# 2. Staged changes are refused too.
setup
printf '\n# staged\n' >>"$T/repo/flake.nix"
git -C "$T/repo" add flake.nix
run_release
expect_rc "staged changes fail" 1
expect_out "staged changes are named" "uncommitted changes"

# 3. Clean release: builds, creates the DMG, releases, rewrites flake.nix, commits, pushes.
setup
run_release
expect_rc "clean release succeeds" 0
expect_out "build step is announced" "=== Building NeoCode 0.8.1-"
expect_out "release step is announced" "=== Released NeoCode 0.8.1-"
if grep -q '^xcodebuild build -project NeoCode.xcodeproj -scheme NeoCode -configuration Release' "$T/log/tools" &&
	grep -qF -- "-derivedDataPath $T/build" "$T/log/tools"; then
	ok "xcodebuild runs in the configured build dir"
else
	bad "xcodebuild invocation wrong: $(cat "$T/log/tools")"
fi
if grep -q '^hdiutil create -volname NeoCode ' "$T/log/tools" &&
	grep -q 'NeoCode.dmg$' "$T/log/tools"; then
	ok "hdiutil creates NeoCode.dmg"
else
	bad "hdiutil invocation wrong: $(cat "$T/log/tools")"
fi
version=$(sed -n 's/.*version = "\(.*\)";/\1/p' "$T/repo/flake.nix")
if printf '%s' "$version" | grep -qE '^0\.8\.1-[0-9]{12}-[0-9a-f]{7}$'; then
	ok "flake.nix gets a timestamped version ($version)"
else
	bad "unexpected flake.nix version: $version"
fi
if grep -qF 'hash = "sha256-FIXTUREHASH";' "$T/repo/flake.nix"; then
	ok "flake.nix gets the prefetched SRI hash"
else
	bad "flake.nix hash not updated: $(cat "$T/repo/flake.nix")"
fi
if grep -qF "gh release create v${version} NeoCode.dmg --repo bonds/NeoCode" "$T/log/tools" &&
	grep -qF -- "--title NeoCode ${version}" "$T/log/tools"; then
	ok "gh release create targets bonds/NeoCode"
else
	bad "gh invocation wrong: $(cat "$T/log/tools")"
fi
if [ "$(cat "$T/log/notes")" = "Initial release." ]; then
	ok "first release uses initial notes"
else
	bad "unexpected initial notes: $(cat "$T/log/notes")"
fi
if [ "$(git -C "$T/repo" log -1 --format=%s)" = "release: $version" ] &&
	[ "$(git -C "$T/repo" rev-parse HEAD)" = "$(git -C "$T/origin.git" rev-parse main)" ]; then
	ok "release commit is pushed to origin/main"
else
	bad "commit/push state wrong: $(git -C "$T/repo" log -1 --oneline)"
fi
if [ -z "$(git -C "$T/repo" status --porcelain)" ]; then
	ok "worktree is clean after release"
else
	bad "worktree dirty after release: $(git -C "$T/repo" status --porcelain)"
fi

# 4. Notes since the previous tag.
setup
git -C "$T/repo" tag v0.7.0
printf '\n# second change\n' >>"$T/repo/flake.nix"
git -C "$T/repo" commit -q -am "second change"
git -C "$T/repo" push -q origin main
run_release
expect_rc "release after a tag succeeds" 0
if grep -qF "second change" "$T/log/notes" && ! grep -qF "Initial release." "$T/log/notes"; then
	ok "notes list commits since the previous tag"
else
	bad "unexpected notes: $(cat "$T/log/notes")"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
