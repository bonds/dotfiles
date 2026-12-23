#!/usr/bin/env bash
# nr-push-log-test.sh — __nr_run saves push/pre-push output to last-push.log
# and names that file when a push fails.
#
# Runs the real __nr_run with a throwaway HOME and stubbed update scripts, nh,
# sudo and git, so no build, switch or real remote is touched.
#
#   bash ~/bin/tests/nr-push-log-test.sh
set -uo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NR_SRC="$(cd "$HERE/../.." && pwd)/.config/fish/functions/nr.fish"
T="$(mktemp -d "${TMPDIR:-/tmp}/nr-push-log-tests.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
trap 'rm -rf "${T:?}"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
expect_out() {
	if printf '%s' "$out" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — no '$2' in: $out"; fi
}

setup() {
	rm -rf "${T:?}/home" "${T:?}/bin"
	mkdir -p "$T/home/.cache/nr" "$T/home/bin" "$T/home/.local/share/dotfiles/bare" "$T/bin" \
		"$T/home/.config/nix/pkgs/pi" "$T/home/.config/nix/pkgs/swival" \
		"$T/home/.config/nix/modules/overlays/zen-browser" \
		"$T/home/.config/nix/modules/overlays/opencode" \
		"$T/home/.config/nix/modules/overlays/osaurus" \
		"$T/home/.config/nix/modules/overlays/openfang" \
		"$T/home/.config/nix/modules/overlays/ghostty" \
		"$T/home/.config/nix/modules/overlays/orca-ade"

	for script in \
		pkgs/pi/update.sh \
		pkgs/swival/update.sh \
		modules/overlays/zen-browser/update.sh \
		modules/overlays/opencode/update.sh \
		modules/overlays/osaurus/update.sh \
		modules/overlays/openfang/update.sh \
		modules/overlays/ghostty/update.sh \
		modules/overlays/orca-ade/update.sh; do
		: >"$T/home/.config/nix/$script"
	done
	printf '#!/usr/bin/env bash\nexit 0\n' >"$T/home/.config/nix/nr-pins"
	printf '#!/usr/bin/env bash\nexit 0\n' >"$T/home/bin/nr-guard"
	printf '#!/usr/bin/env bash\nexit 0\n' >"$T/home/bin/nr-update-recover"
	chmod +x "$T/home/bin/nr-guard" "$T/home/bin/nr-update-recover"

	for tool in nix nh alejandra what-changed; do
		printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/$tool"
		chmod +x "$T/bin/$tool"
	done
	cat >"$T/bin/sudo" <<'SH'
#!/usr/bin/env bash
echo "switch ok"
exit 0
SH
	cat >"$T/bin/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
*diff\ --cached\ --quiet*)
	exit 1
	;;
*rev-parse\ --verify\ -q\ origin/main*)
	echo deadbeef
	exit 0
	;;
*rev-list\ --count\ origin/main..HEAD*)
	echo 1
	exit 0
	;;
*push\ origin*)
	echo "origin push output"
	if [ "${NR_PUSH_FAIL_ORIGIN:-0}" = 1 ]; then
		echo "origin push error" >&2
		exit 1
	fi
	exit 0
	;;
*push\ sophrosyne*)
	echo "sophrosyne push output"
	if [ "${NR_PUSH_FAIL_SOPHROSYNE:-0}" = 1 ]; then
		echo "sophrosyne push error" >&2
		exit 1
	fi
	exit 0
	;;
esac
exit 0
SH
	chmod +x "$T/bin/sudo" "$T/bin/git"
}

run_nr_update() {
	out=$(HOME="$T/home" PATH="$T/bin:$PATH" XDG_CACHE_HOME="$T/home/.cache" \
		NR_PUSH_FAIL_ORIGIN="${NR_PUSH_FAIL_ORIGIN:-0}" \
		NR_PUSH_FAIL_SOPHROSYNE="${NR_PUSH_FAIL_SOPHROSYNE:-0}" \
		fish --no-config -c "set -g _os darwin; source '$NR_SRC'; __nr_run --update" 2>&1)
	rc=$?
}

echo "nr-push-log"

# 1. Successful pushes are captured in one log.
setup
run_nr_update
[ "$rc" -eq 0 ] && ok "update exits 0" || bad "update exited $rc: $out"
log="$T/home/.cache/nr/last-push.log"
if [ -f "$log" ] && grep -qF "origin push output" "$log" && grep -qF "sophrosyne push output" "$log"; then
	ok "both push outputs are saved in last-push.log"
else
	bad "push outputs missing from $log: $(cat "$log" 2>/dev/null)"
fi
case "$out" in
*"push to origin FAILED"* | *"push to sophrosyne FAILED"*)
	bad "successful pushes reported a failure: $out"
	;;
*) ok "successful pushes report no failure" ;;
esac

# 2. A failed push names the saved log, and its full output is preserved.
setup
NR_PUSH_FAIL_SOPHROSYNE=1 run_nr_update
expect_out "failed push is reported" "push to sophrosyne FAILED"
expect_out "failed push names the saved log" "push output saved at $T/home/.cache/nr/last-push.log"
if [ -f "$log" ] && grep -qF "origin push output" "$log" &&
	grep -qF "sophrosyne push output" "$log" && grep -qF "sophrosyne push error" "$log"; then
	ok "failed push output is preserved"
else
	bad "failed push output missing from $log: $(cat "$log" 2>/dev/null)"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
