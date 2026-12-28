#!/usr/bin/env bash
# dst-controller-steam tests — patch DST's LaunchOptions in a fixture localconfig.vdf.
#
#   bash ~/bin/tests/dst-controller-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
HELPER="$ROOT/.config/nix/modules/home/dst-controller-steam.py"
OPT="/etc/profiles/per-user/scott/bin/dst-launch %command%"
T="$(mktemp -d "${TMPDIR:-/tmp}/dst-controller-tests.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

run() {
	out=$(python3 "$HELPER" --launch-option "$OPT" --no-steam-check "$@" 2>&1)
	rc=$?
}

fixture() {
	local existing="${1-__missing__}"
	local with_app="${2-yes}"
	{
		printf '"UserLocalConfigStore"\n{\n\t"Software"\n\t{\n\t\t"Valve"\n\t\t{\n\t\t\t"Steam"\n\t\t\t{\n'
		if [ "$with_app" = "no-apps" ]; then
			printf '\t\t\t\t"other"\t\t"1"\n'
		else
			printf '\t\t\t\t"apps"\n\t\t\t\t{\n'
			if [ "$with_app" = "yes" ]; then
				printf '\t\t\t\t\t"322330"\n\t\t\t\t\t{\n'
				if [ "$existing" != "__missing__" ]; then
					printf '\t\t\t\t\t\t"LaunchOptions"\t\t"%s"\n' "$existing"
				fi
				printf '\t\t\t\t\t\t"LastPlayed"\t\t"1798139393"\n\t\t\t\t\t\t"cloud"\n\t\t\t\t\t\t{\n\t\t\t\t\t\t\t"last_sync_state"\t\t"synchronized"\n\t\t\t\t\t\t}\n\t\t\t\t\t}\n'
			fi
			printf '\t\t\t\t\t"70"\n\t\t\t\t\t{\n\t\t\t\t\t\t"LastPlayed"\t\t"1760913916"\n\t\t\t\t\t}\n'
			printf '\t\t\t\t}\n'
		fi
		printf '\t\t\t}\n\t\t}\n\t}\n}\n'
	} > "$T/localconfig.vdf"
}

echo "dst-controller-steam"

# 1. Missing LaunchOptions in an existing app block is inserted; everything else survives.
fixture
cp "$T/localconfig.vdf" "$T/original.vdf"
run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && grep -qF '"LaunchOptions"' "$T/localconfig.vdf" && grep -qF "$OPT" "$T/localconfig.vdf"; then
	ok "inserts LaunchOptions into the DST block"
else
	bad "insert failed (rc=$rc): $out"
fi
if grep -qF '"LastPlayed"		"1798139393"' "$T/localconfig.vdf" && grep -qF '"last_sync_state"		"synchronized"' "$T/localconfig.vdf"; then
	ok "preserves surrounding Steam config"
else
	bad "surrounding config changed"
fi
changes="$(diff "$T/original.vdf" "$T/localconfig.vdf")"
if printf '%s' "$changes" | grep -q '^> .*"LaunchOptions"' && [ "$(printf '%s\n' "$changes" | grep -c '^>')" -eq 1 ]; then
	ok "only adds the launch option line"
else
	bad "unexpected diff: $changes"
fi

# 2. Second run is a no-op and reports already set.
cp "$T/localconfig.vdf" "$T/before.vdf"
run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && cmp -s "$T/before.vdf" "$T/localconfig.vdf" && printf '%s' "$out" | grep -q 'already set'; then
	ok "rerun is idempotent"
else
	bad "rerun changed the file or misreported (rc=$rc): $out"
fi
run --quiet --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
	ok "--quiet suppresses the already-set message"
else
	bad "--quiet output: $out"
fi

# 3. An existing wrapper path is replaced with the current launcher.
fixture "/old/path/dst-controller-wrapper %command%"
run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && grep -qF "$OPT" "$T/localconfig.vdf" && ! grep -qF "/old/path" "$T/localconfig.vdf"; then
	ok "upgrades an older dst-controller-wrapper path"
else
	bad "wrapper path replacement failed (rc=$rc): $out"
fi

# 3b. An older dst-launch path is replaced too.
fixture "/old/path/dst-launch %command%"
run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && grep -qF "$OPT" "$T/localconfig.vdf" && ! grep -qF "/old/path" "$T/localconfig.vdf"; then
	ok "replaces an older dst-launch path"
else
	bad "launcher path replacement failed (rc=$rc): $out"
fi

# 4. An empty LaunchOptions is filled in.
fixture ""
run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && grep -qF "$OPT" "$T/localconfig.vdf"; then
	ok "fills an empty LaunchOptions"
else
	bad "empty value not filled (rc=$rc): $out"
fi

# 5. A conflicting non-empty LaunchOptions is preserved unless --force is given.
fixture "-console"
cp "$T/localconfig.vdf" "$T/before.vdf"
run --config "$T/localconfig.vdf"
if [ "$rc" -ne 0 ] && cmp -s "$T/before.vdf" "$T/localconfig.vdf" && printf '%s' "$out" | grep -q 'conflict'; then
	ok "leaves a conflicting LaunchOptions alone"
else
	bad "conflict handling failed (rc=$rc): $out"
fi
run --force --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && grep -qF "$OPT" "$T/localconfig.vdf"; then
	ok "--force replaces a conflicting value"
else
	bad "--force failed (rc=$rc): $out"
fi

# 6. A missing DST app block is created inside apps.
fixture "__missing__" "no-app"
run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && grep -qF '"322330"' "$T/localconfig.vdf" && grep -qF "$OPT" "$T/localconfig.vdf"; then
	ok "creates the 322330 app block when absent"
else
	bad "app block creation failed (rc=$rc): $out"
fi
run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already set'; then
	ok "created app block is idempotent"
else
	bad "created app block not idempotent (rc=$rc): $out"
fi

# 7. A config without an apps section is skipped without modifying it.
fixture "__missing__" "no-apps"
cp "$T/localconfig.vdf" "$T/before.vdf"
run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && cmp -s "$T/before.vdf" "$T/localconfig.vdf" && printf '%s' "$out" | grep -q 'skipped'; then
	ok "skips a config with no apps section"
else
	bad "missing apps handling failed (rc=$rc): $out"
fi

# 8. --dry-run reports without writing.
fixture
cp "$T/localconfig.vdf" "$T/before.vdf"
run --dry-run --config "$T/localconfig.vdf"
if [ "$rc" -eq 0 ] && cmp -s "$T/before.vdf" "$T/localconfig.vdf" && printf '%s' "$out" | grep -q 'would update'; then
	ok "--dry-run leaves the file untouched"
else
	bad "--dry-run failed (rc=$rc): $out"
fi

# 9. The Steam-running guard skips writes and warns.
fixture
mkdir -p "$T/fakebin"
printf '#!/bin/sh\nexit 0\n' > "$T/fakebin/pgrep"
chmod +x "$T/fakebin/pgrep"
cp "$T/localconfig.vdf" "$T/before.vdf"
out=$(PATH="$T/fakebin:$PATH" python3 "$HELPER" --launch-option "$OPT" --config "$T/localconfig.vdf" 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$T/before.vdf" "$T/localconfig.vdf" && printf '%s' "$out" | grep -q 'Steam is running'; then
	ok "skips while Steam is running"
else
	bad "Steam-running guard failed (rc=$rc): $out"
fi

# 9b. The guard finds the system pgrep even when PATH (activation) has no /usr/bin.
cat > "$T/guard_check.py" <<'PY'
import importlib.util
import os
import sys

helper = sys.argv[1]
spec = importlib.util.spec_from_file_location("dst_steam", helper)
mod = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = mod
spec.loader.exec_module(mod)

calls = []


def fake_run(argv, **kwargs):
    calls.append(argv[0])

    class Result:
        returncode = 0 if argv[0] == "/usr/bin/pgrep" else 1

    return Result()


mod.subprocess.run = fake_run
os.environ["PATH"] = "/nonexistent"
result = mod.steam_running()
if result is not True or "/usr/bin/pgrep" not in calls:
    print(f"calls={calls} result={result}")
    sys.exit(1)
PY
if out=$(python3 "$T/guard_check.py" "$HELPER" 2>&1); then
	ok "finds system pgrep when activation PATH lacks /usr/bin"
else
	bad "pgrep fallback failed: $out"
fi

# 10. Default discovery finds userdata/*/config/localconfig.vdf under $HOME.
mkdir -p "$T/home/Library/Application Support/Steam/userdata/123/config"
fixture
cp "$T/localconfig.vdf" "$T/home/Library/Application Support/Steam/userdata/123/config/localconfig.vdf"
out=$(HOME="$T/home" python3 "$HELPER" --launch-option "$OPT" --no-steam-check 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -qF "$OPT" "$T/home/Library/Application Support/Steam/userdata/123/config/localconfig.vdf"; then
	ok "discovers Steam userdata configs"
else
	bad "discovery failed (rc=$rc): $out"
fi

printf 'summarized: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
