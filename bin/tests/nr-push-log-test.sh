#!/usr/bin/env bash
# nr-push-log-test.sh — __nr_run's speculative background check, single gate,
# two-remote push with --no-verify, and push/check log preservation.
#
# Runs the real __nr_run against a throwaway HOME that is a real git apply
# checkout (bare git dir + worktree), with stub update scripts, nr-pins, nh,
# sudo, bin/check, nice and taskpolicy. No build, switch or real remote is
# touched.
#
#   bash ~/bin/tests/nr-push-log-test.sh
set -uo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NR_SRC="$(cd "$HERE/../.." && pwd)/.config/fish/functions/nr.fish"
T="$(mktemp -d "${TMPDIR:-/tmp}/nr-push-log-tests.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "${T:?}"' EXIT

H="$T/home"
DG="$H/.local/share/dotfiles/bare"
g() { git --git-dir="$DG" --work-tree="$H" "$@"; }

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
expect_out() {
	if printf '%s' "$out" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — no '$2' in: $out"; fi
}

setup() {
	rm -rf "${T:?}/home" "${T:?}/remotes" "${T:?}/bin" "${T:?}/events" "${T:?}/nice.log"
	mkdir -p "$H/.cache/nr" "$H/bin" "$H/.config/nix" "$T/bin" "$T/remotes"
	git init -q --bare "$T/remotes/origin.git"
	git init -q --bare "$T/remotes/sophrosyne.git"
	git init -q --bare "$DG"
	g symbolic-ref HEAD refs/heads/main
	g config remote.origin.url "$T/remotes/origin.git"
	g config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
	g config remote.sophrosyne.url "$T/remotes/sophrosyne.git"
	g config remote.sophrosyne.fetch '+refs/heads/*:refs/remotes/sophrosyne/*'

	for script in \
		pkgs/pi/update.sh \
		pkgs/swival/update.sh \
		modules/overlays/zen-browser/update.sh \
		modules/overlays/opencode/update.sh \
		modules/overlays/osaurus/update.sh \
		modules/overlays/openfang/update.sh \
		modules/overlays/ghostty/update.sh \
		modules/overlays/orca-ade/update.sh \
		modules/overlays/secretive/update.sh; do
		mkdir -p "$H/.config/nix/$(dirname "$script")"
		if [ "$script" = pkgs/pi/update.sh ]; then
			cat >"$H/.config/nix/$script" <<'SH'
#!/usr/bin/env bash
echo "pi update ran"
if [ "${NR_TEST_NO_BUMP:-0}" != 1 ]; then
	printf 'bump\n' >> "$HOME/.config/nix/flake.lock"
fi
exit 0
SH
		else
			printf '#!/usr/bin/env bash\necho "%s ran"\nexit 0\n' "$script" >"$H/.config/nix/$script"
		fi
		chmod +x "$H/.config/nix/$script"
	done

	cat >"$H/.config/nix/nr-pins" <<'SH'
#!/usr/bin/env bash
echo "nr-pins $*" >> "$EVENT_LOG"
exit 0
SH
	chmod +x "$H/.config/nix/nr-pins"
	printf '{\n  "pins": [],\n  "base": []\n}\n' >"$H/.config/nix/flake-pins.json"
	printf 'flake\n' >"$H/.config/nix/flake.nix"
	printf 'lock\n' >"$H/.config/nix/flake.lock"

	cat >"$H/bin/nr-guard" <<'SH'
#!/usr/bin/env bash
exit 0
SH
	cat >"$H/bin/nr-update-recover" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--paths" ]; then
	for f in flake.lock flake-pins.json flake.nix; do
		[ -e "$HOME/.config/nix/$f" ] && printf '%s\n' "$HOME/.config/nix/$f"
	done
fi
exit 0
SH
	cat >"$H/bin/check" <<'SH'
#!/usr/bin/env bash
echo "check start args=$* background=${NR_CHECK_BACKGROUND:-0}" >> "$EVENT_LOG"
echo "check fixture output args=$*"
if [ "${CHECK_DELAY:-0}" != 0 ]; then sleep "$CHECK_DELAY"; fi
if [ "${CHECK_RC:-0}" != 0 ]; then
	echo "check fixture failure" >&2
	echo "check done rc=${CHECK_RC}" >> "$EVENT_LOG"
	exit "${CHECK_RC}"
fi
echo "check done rc=0" >> "$EVENT_LOG"
exit 0
SH
	chmod +x "$H/bin/nr-guard" "$H/bin/nr-update-recover" "$H/bin/check"

	cat >"$T/bin/nh" <<'SH'
#!/usr/bin/env bash
if [ "${WAIT_FOR_CHECK:-0}" = 1 ]; then
	i=0
	while ! grep -q '^check start ' "$EVENT_LOG" 2>/dev/null && [ "$i" -lt 100 ]; do
		sleep 0.02
		i=$((i + 1))
	done
fi
echo "nh $*" >> "$EVENT_LOG"
if [ "${NH_MODIFY_TREE:-0}" = 1 ]; then
	printf 'nh-change\n' >> "$HOME/.config/nix/flake.lock"
fi
echo "building"
exit "${NH_RC:-0}"
SH
	cat >"$T/bin/sudo" <<'SH'
#!/usr/bin/env bash
echo "switch ok"
exit 0
SH
	cat >"$T/bin/nix" <<'SH'
#!/usr/bin/env bash
echo "nix $*" >> "$EVENT_LOG"
exit 0
SH
	for tool in alejandra what-changed; do
		printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/$tool"
		chmod +x "$T/bin/$tool"
	done
	cat >"$T/bin/readlink" <<'SH'
#!/usr/bin/env bash
last=""
for a in "$@"; do last="$a"; done
case "$last" in
/nix/var/nix/profiles/system | /run/current-system)
	echo "${FAKE_SYSTEM:-/nix/store/fake-system}"
	exit 0
	;;
esac
exec /usr/bin/readlink "$@"
SH
	# Log the priority prefix instead of applying real scheduling policy in the
	# fixture, so the test can prove both the check and unattended update work
	# are niced on every platform.
	cat >"$T/bin/taskpolicy" <<'SH'
#!/usr/bin/env bash
printf 'taskpolicy %s\n' "$*" >> "$NICE_LOG"
shift 3
exec "$@"
SH
	cat >"$T/bin/nice" <<'SH'
#!/usr/bin/env bash
printf 'nice %s\n' "$*" >> "$NICE_LOG"
shift 2
exec "$@"
SH
	chmod +x "$T/bin/nh" "$T/bin/sudo" "$T/bin/nix" "$T/bin/alejandra" \
		"$T/bin/what-changed" "$T/bin/taskpolicy" "$T/bin/nice" "$T/bin/readlink"

	g add bin .config/nix
	g commit -q -m initial
	g push -q -u origin main
	g push -q sophrosyne main
	: >"$T/events"
	: >"$T/nice.log"
}

run_nr_update() {
	out=$(HOME="$H" PATH="$T/bin:$PATH" XDG_CACHE_HOME="$H/.cache" \
		EVENT_LOG="$T/events" NICE_LOG="$T/nice.log" \
		CHECK_RC="${CHECK_RC:-0}" CHECK_DELAY="${CHECK_DELAY:-0}" \
		WAIT_FOR_CHECK="${WAIT_FOR_CHECK:-0}" \
		NH_MODIFY_TREE="${NH_MODIFY_TREE:-0}" NH_RC="${NH_RC:-0}" \
		NR_TEST_NO_BUMP="${NR_TEST_NO_BUMP:-0}" \
		fish --no-config -c "set -g _os darwin; source '$NR_SRC'; __nr_run --update" 2>&1)
	rc=$?
}

remote_sha() { # remote_sha <origin|sophrosyne>
	git --git-dir="$T/remotes/$1.git" rev-parse main
}

echo "nr-push-log"

# 1. Successful update: the check starts before nh builds, is reused after the
#    commit, and pushes both remotes with --no-verify, verifying both refs.
setup
old="$(g rev-parse HEAD)"
CHECK_DELAY=0.3 WAIT_FOR_CHECK=1 run_nr_update
[ "$rc" -eq 0 ] && ok "update exits 0" || bad "update exited $rc: $out"
new="$(g rev-parse HEAD)"
[ "$new" != "$old" ] && ok "update committed the bump" || bad "no new commit"
check_line="$(grep -n '^check start ' "$T/events" | head -1 | cut -d: -f1)"
nh_line="$(grep -n '^nh ' "$T/events" | head -1 | cut -d: -f1)"
if [ -n "$check_line" ] && [ -n "$nh_line" ] && [ "$check_line" -lt "$nh_line" ]; then
	ok "background check starts before nh builds"
else
	bad "check did not overlap the build: $(cat "$T/events")"
fi
if grep -q '^check start args= background=1$' "$T/events"; then
	ok "background check runs full check with NR_CHECK_BACKGROUND=1"
else
	bad "unexpected check invocation: $(grep '^check start' "$T/events")"
fi
ncheck="$(grep -c '^check start ' "$T/events" || true)"
[ "$ncheck" -eq 1 ] && ok "the gate runs once, not once per remote" || bad "check ran $ncheck times"
if [ "$(remote_sha origin)" = "$new" ] && [ "$(remote_sha sophrosyne)" = "$new" ]; then
	ok "both remotes advanced to the new commit"
else
	bad "remote refs: origin=$(remote_sha origin) sophrosyne=$(remote_sha sophrosyne) local=$new"
fi
if [ -f "$H/.cache/nr/last-push.log" ] &&
	grep -qF "origin.git" "$H/.cache/nr/last-push.log" &&
	grep -qF "sophrosyne.git" "$H/.cache/nr/last-push.log"; then
	ok "both push outputs are saved in last-push.log"
else
	bad "push outputs missing from last-push.log: $(cat "$H/.cache/nr/last-push.log" 2>/dev/null)"
fi
case "$out" in
*"push to origin FAILED"* | *"push to sophrosyne FAILED"*)
	bad "successful pushes reported a failure: $out"
	;;
*) ok "successful pushes report no failure" ;;
esac
if grep -q '^taskpolicy -b -d throttle nice -n 19 ' "$T/nice.log"; then
	ok "background check is throttled with taskpolicy"
else
	bad "no taskpolicy prefix for the background check: $(cat "$T/nice.log")"
fi
if grep -q '^nice -n 19 .*nix flake update' "$T/nice.log" &&
	! grep -q '^taskpolicy .*\(update\.sh\|nr-pins\|nix flake update\)' "$T/nice.log"; then
	ok "update work is nice-only, without the taskpolicy throttle"
else
	bad "update work priority prefix wrong: $(cat "$T/nice.log")"
fi

# 2. A failing background check aborts the push, leaves the commit local, and
#    names the saved check log.
setup
old="$(g rev-parse HEAD)"
CHECK_RC=1 run_nr_update
[ "$rc" -eq 0 ] && ok "failed check still returns the switch status" || bad "update exited $rc: $out"
expect_out "failed check is reported" "background check FAILED — push aborted"
expect_out "failed check names the saved log" "full check output saved at $H/.cache/nr/last-check.log"
[ "$(g rev-parse HEAD)" != "$old" ] && ok "bump commit stays local" || bad "commit missing"
if [ "$(remote_sha origin)" = "$old" ] && [ "$(remote_sha sophrosyne)" = "$old" ]; then
	ok "neither remote moved after a failed check"
else
	bad "a remote moved despite a failed check"
fi
if [ -f "$H/.cache/nr/last-check.log" ] &&
	grep -qF "check fixture failure" "$H/.cache/nr/last-check.log"; then
	ok "failed check output is preserved"
else
	bad "check output missing from last-check.log: $(cat "$H/.cache/nr/last-check.log" 2>/dev/null)"
fi

# 3. A failed push names the saved push log, and its full output is preserved.
setup
printf '#!/usr/bin/env bash\necho "rejected by fixture" >&2\nexit 1\n' \
	>"$T/remotes/sophrosyne.git/hooks/pre-receive"
chmod +x "$T/remotes/sophrosyne.git/hooks/pre-receive"
old="$(g rev-parse HEAD)"
run_nr_update
expect_out "failed push is reported" "push to sophrosyne FAILED"
expect_out "failed push names the saved log" "push output saved at $H/.cache/nr/last-push.log"
if [ -f "$H/.cache/nr/last-push.log" ] &&
	grep -qF "origin.git" "$H/.cache/nr/last-push.log" &&
	grep -qF "rejected by fixture" "$H/.cache/nr/last-push.log"; then
	ok "failed push output is preserved"
else
	bad "failed push output missing from last-push.log: $(cat "$H/.cache/nr/last-push.log" 2>/dev/null)"
fi
[ "$(remote_sha origin)" != "$old" ] && ok "origin still received the commit" || bad "origin did not advance"
[ "$(remote_sha sophrosyne)" = "$old" ] && ok "rejected remote stayed put" || bad "rejected remote moved"

# 4. A no-change update does not run the gate and does not push. The first run
#    builds and records the last-built stamp; the second skips build/switch.
setup
old="$(g rev-parse HEAD)"
NR_TEST_NO_BUMP=1 run_nr_update
[ "$rc" -eq 0 ] && ok "no-change update exits 0" || bad "no-change update exited $rc: $out"
expect_out "no-change update says nothing to commit" "no dependency bumps to commit"
if grep -q '^check start ' "$T/events"; then
	bad "check ran for a no-change update: $(cat "$T/events")"
else
	ok "no-change update does not start the gate"
fi
if [ "$(remote_sha origin)" = "$old" ] && [ "$(remote_sha sophrosyne)" = "$old" ]; then
	ok "no-change update pushes nothing"
else
	bad "no-change update moved a remote"
fi
: >"$T/events"
NR_TEST_NO_BUMP=1 run_nr_update
[ "$rc" -eq 0 ] && ok "repeat no-change update exits 0" || bad "repeat no-change update exited $rc: $out"
expect_out "repeat no-change update skips build and switch" "already built"
if grep -q 'already built' "$H/.cache/nr/last.log" 2>/dev/null; then
	ok "skip message is recorded in last.log"
else
	bad "skip message missing from last.log"
fi
if grep -q '^nh ' "$T/events"; then
	bad "repeat no-change update still ran nh: $(cat "$T/events")"
else
	ok "repeat no-change update skips nh build/switch"
fi
if grep -q '^check start ' "$T/events"; then
	bad "repeat no-change update started the gate: $(cat "$T/events")"
else
	ok "repeat no-change update does not start the gate"
fi

# 5. A tree changed during the build (revert/pin) discards the speculative check
#    and runs the gate synchronously on the committed tree before pushing.
setup
old="$(g rev-parse HEAD)"
NH_MODIFY_TREE=1 run_nr_update
[ "$rc" -eq 0 ] && ok "reverted-tree update exits 0" || bad "update exited $rc: $out"
expect_out "tree mismatch falls back to a synchronous check" "running bin/check on the committed tree"
if grep -q '^check start args= background=0$' "$T/events"; then
	ok "fallback check runs on the committed tree without background caps"
else
	bad "fallback check missing: $(cat "$T/events")"
fi
new="$(g rev-parse HEAD)"
if [ "$(remote_sha origin)" = "$new" ] && [ "$(remote_sha sophrosyne)" = "$new" ]; then
	ok "both remotes advanced after the fallback check"
else
	bad "remote refs after fallback: origin=$(remote_sha origin) sophrosyne=$(remote_sha sophrosyne) local=$new"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
