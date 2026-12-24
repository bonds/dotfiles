#!/usr/bin/env bash
# nr-wrapper tests — the `nr` wrapper around __nr_run: --wait, the per-run
# status file, argument passing, and the leftover-session guard.
#
# Uses a throwaway HOME, a stub __nr_run, and a fake tmux so no build, tmux
# server, or real dotfiles checkout is touched.
#
#   bash ~/bin/tests/nr-wrapper-test.sh
set -uo pipefail

# Never inherit a hook's GIT_DIR/GIT_WORK_TREE: fixtures make their own repos.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NR_SRC="$(cd "$HERE/../.." && pwd)/.config/fish/functions/nr.fish"
T="$(mktemp -d "${TMPDIR:-/tmp}/nr-wrapper-tests.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
cleanup() {
	local f
	for f in "$T/tmux"/*.pid; do
		[ -f "$f" ] || continue
		kill "$(cat "$f")" 2>/dev/null || true
	done
	rm -rf "${T:?}"
}
trap cleanup EXIT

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

# Build the fixture: the wrapper part of nr.fish (everything before __nr_run)
# plus a stub worker, and a fake tmux that records sessions as pidfiles.
setup() {
	rm -rf "${T:?}/home" "${T:?}/tmux" "${T:?}/bin" "${T:?}/release" "${T:?}/out"
	mkdir -p "$T/home/.config/fish/functions" "$T/bin" "$T/tmux"
	# System fish config (nix-darwin's /etc/fish/config.fish) may reset PATH
	# via path_helper before user config runs; put the fixture bin first again.
	{
		printf "set -g fish_function_path \"\$HOME/.config/fish/functions\" \$fish_function_path\n"
		printf "set -gx PATH '%s' \$PATH\n" "$T/bin"
	} >"$T/home/.config/fish/config.fish"
	awk '/^function __nr_run/{exit} {print}' "$NR_SRC" >"$T/home/.config/fish/functions/nr.fish"
	cat >>"$T/home/.config/fish/functions/nr.fish" <<'FISH'
function __nr_run
    if set -q NR_STUB_KILL
        command kill -9 $fish_pid
    end
    if set -q NR_STUB_DELAY
        sleep $NR_STUB_DELAY
    end
    printf '%s\n' (string join '|' -- $argv) >$HOME/stub.args
    if set -q NR_STUB_LOG
        printf '%s\n' $NR_STUB_LOG >$HOME/.cache/nr/last.log
    end
    if set -q NR_STUB_RC
        return $NR_STUB_RC
    end
    return 0
end
FISH
	cat >"$T/bin/tmux" <<'TMUX'
#!/usr/bin/env bash
set -u
state="${FAKE_TMUX_STATE:?}"
mkdir -p "$state"
cmd=${1:-}
case "$cmd" in
has-session)
	shift
	name=""
	while [ $# -gt 0 ]; do
		case "$1" in
		-t) name=$2; shift 2 ;;
		*) shift ;;
		esac
	done
	pidfile="$state/$name.pid"
	if [ -f "$pidfile" ]; then
		pid=$(cat "$pidfile")
		if kill -0 "$pid" 2>/dev/null; then exit 0; fi
		rm -f "$pidfile"
	fi
	exit 1
	;;
new-session)
	shift
	name=""
	while [ $# -gt 0 ]; do
		case "$1" in
		-d) shift ;;
		-s) name=$2; shift 2 ;;
		*) break ;;
		esac
	done
	command_str="$*"
	pidfile="$state/$name.pid"
	(
		export TMUX=fake
		sh -c "$command_str"
		rm -f "$pidfile"
	) &
	pid=$!
	printf '%s\n' "$pid" >"$pidfile"
	if ! kill -0 "$pid" 2>/dev/null; then rm -f "$pidfile"; fi
	exit 0
	;;
kill-session)
	shift
	name=""
	while [ $# -gt 0 ]; do
		case "$1" in
		-t) name=$2; shift 2 ;;
		*) shift ;;
		esac
	done
	pidfile="$state/$name.pid"
	if [ -f "$pidfile" ]; then
		kill "$(cat "$pidfile")" 2>/dev/null || true
		rm -f "$pidfile"
	fi
	exit 0
	;;
*) exit 0 ;;
esac
TMUX
	chmod +x "$T/bin/tmux"
}

# run_nr <nr args...> — invoke the fish wrapper in the fixture.
# shellcheck disable=SC2120 # kept argument-capable for ad-hoc extra args
run_nr() {
	out=$(HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
		XDG_CONFIG_HOME="$T/home/.config" fish -c "nr $*" 2>&1)
	rc=$?
}

wait_session_gone() {
	local i=0
	while [ -f "$T/tmux/nr-build.pid" ] && [ "$i" -lt 100 ]; do
		sleep 0.1
		i=$((i + 1))
	done
}

run_nr_bg() {
	HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
		XDG_CONFIG_HOME="$T/home/.config" fish -c "nr $*" >"$T/out" 2>&1 &
	bg_pid=$!
}

wait_for_out() { # <text>
	local i=0
	while ! grep -qF -- "$1" "$T/out" 2>/dev/null && [ "$i" -lt 300 ]; do
		sleep 0.02
		i=$((i + 1))
	done
}

finish_bg() {
	wait "$bg_pid"
	rc=$?
	out=$(cat "$T/out" 2>/dev/null)
}

start_existing_session() { # <run-id> <command>
	FAKE_TMUX_STATE="$T/tmux" PATH="$T/bin:$PATH" "$T/bin/tmux" new-session -d -s nr-build "$2"
	if [ -n "$1" ]; then
		mkdir -p "$T/home/.cache/nr"
		printf '%s\n' "$1" >"$T/home/.cache/nr/run.id"
	fi
}

release_session() {
	touch "$T/release"
}

if ! command -v fish >/dev/null 2>&1; then
	echo "nr-wrapper: fish not on PATH — skipping"
	exit 0
fi

echo "nr-wrapper"

# 1. --wait runs the worker, returns its exit status, and preserves spaced args.
setup
out=$(HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
	XDG_CONFIG_HOME="$T/home/.config" NR_STUB_RC=7 fish \
	-c 'nr --wait --update "-U" "foo bar"' 2>&1)
rc=$?
expect_rc "--wait returns the worker's rc" 7
expect_out "--wait announces waiting" "waiting for tmux session 'nr-build'"
if [ "$(cat "$T/home/stub.args" 2>/dev/null)" = '--update|-U|foo bar' ]; then
	ok "--wait preserves args with spaces"
else
	bad "--wait args: $(cat "$T/home/stub.args" 2>/dev/null)"
fi
if [ "$(cat "$T/home/.cache/nr/last.rc" 2>/dev/null)" = 7 ]; then
	ok "--wait writes last.rc"
else
	bad "--wait last.rc: $(cat "$T/home/.cache/nr/last.rc" 2>/dev/null)"
fi

# 2. Plain detach returns 0 immediately and leaves last.rc for later readers.
setup
out=$(HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
	XDG_CONFIG_HOME="$T/home/.config" NR_STUB_RC=3 NR_STUB_DELAY=0.3 \
	fish -c 'nr plainarg' 2>&1)
rc=$?
expect_rc "plain detach returns the launcher's 0" 0
expect_out "plain detach says it started" "started in tmux session 'nr-build'"
wait_session_gone
if [ "$(cat "$T/home/.cache/nr/last.rc" 2>/dev/null)" = 3 ]; then
	ok "plain detach leaves the worker's last.rc"
else
	bad "plain detach last.rc: $(cat "$T/home/.cache/nr/last.rc" 2>/dev/null)"
fi
if [ "$(cat "$T/home/stub.args" 2>/dev/null)" = "plainarg" ]; then
	ok "plain detach passes its args"
else
	bad "plain detach args: $(cat "$T/home/stub.args" 2>/dev/null)"
fi

# 3. A leftover session blocks a plain nr.
setup
start_existing_session "" "while [ ! -f '$T/release' ]; do sleep 0.02; done"
run_nr
expect_rc "leftover session blocks plain nr" 1
expect_out "leftover session names itself" "a run is already in the 'nr-build' session"
release_session
wait_session_gone

# 4. --wait joining an existing session with no result for that run must not
#    return a stale last.rc from an earlier run.
setup
mkdir -p "$T/home/.cache/nr"
printf '0\n' >"$T/home/.cache/nr/last.rc"
start_existing_session "old-run" "while [ ! -f '$T/release' ]; do sleep 0.02; done"
run_nr_bg --wait
wait_for_out "waiting for the existing 'nr-build' session"
release_session
finish_bg
expect_rc "stale last.rc is not returned for a joined session" 1
expect_out "joined session missing result is named" "without writing a result for this run"
expect_out "joined session wait announces waiting" "waiting for the existing 'nr-build' session"

# 5. --wait joining an existing session without a run id refuses rather than
#    trusting whatever last.rc happens to be there.
setup
mkdir -p "$T/home/.cache/nr"
printf '0\n' >"$T/home/.cache/nr/last.rc"
start_existing_session "" "while [ ! -f '$T/release' ]; do sleep 0.02; done"
run_nr_bg --wait
wait_for_out "waiting for the existing 'nr-build' session"
release_session
finish_bg
expect_rc "joined session without run id fails" 1
expect_out "joined session without run id says why" "has no run id"

# 6. --wait joining a session that writes its per-run result succeeds.
setup
start_existing_session "joined-run" \
	"while [ ! -f '$T/release' ]; do sleep 0.02; done; HOME='$T/home' PATH='$T/bin:$PATH' XDG_CONFIG_HOME='$T/home/.config' NR_STUB_RC=5 env NR_RUN_ID=joined-run fish -c nr"
run_nr_bg --wait
wait_for_out "waiting for the existing 'nr-build' session"
release_session
finish_bg
expect_rc "--wait reads a joined run's result" 5
expect_out "--wait joined announces waiting" "waiting for the existing 'nr-build' session"

# 7. --wait on a fresh run whose worker dies before writing a result fails,
#    rather than reading the stale last.rc.
setup
mkdir -p "$T/home/.cache/nr"
printf '0\n' >"$T/home/.cache/nr/last.rc"
out=$(HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
	XDG_CONFIG_HOME="$T/home/.config" NR_STUB_KILL=1 fish \
	-c 'nr --wait' 2>&1)
rc=$?
expect_rc "worker killed before result fails" 1
expect_out "worker killed before result is named" "without writing a result for this run"

# 8. Per-run result files are pruned to the newest 20.
setup
mkdir -p "$T/home/.cache/nr"
for i in $(seq -w 1 25); do
	: >"$T/home/.cache/nr/result.old-$i"
	touch -t "2026010100$i" "$T/home/.cache/nr/result.old-$i"
done
out=$(HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
	XDG_CONFIG_HOME="$T/home/.config" fish -c 'nr --wait' 2>&1)
rc=$?
expect_rc "pruning run succeeds" 0
newid=$(cat "$T/home/.cache/nr/run.id")
count=$(find "$T/home/.cache/nr" -maxdepth 1 -name 'result.*' | wc -l | tr -d ' ')
if [ "$count" -eq 20 ]; then ok "keeps the newest 20 result files"; else bad "kept $count result files, want 20"; fi
if [ ! -e "$T/home/.cache/nr/result.old-01" ] && [ -e "$T/home/.cache/nr/result.old-07" ] &&
	[ -e "$T/home/.cache/nr/result.$newid" ]; then
	ok "prunes the oldest results and keeps the new one"
else
	bad "pruned the wrong result files"
fi

# 9. A failed run keeps its own log, not just the overwritten last.log.
setup
out=$(HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
	XDG_CONFIG_HOME="$T/home/.config" NR_STUB_RC=7 NR_STUB_LOG="failure output" \
	fish -c 'nr --wait' 2>&1)
rc=$?
expect_rc "failed run returns its rc" 7
runid=$(cat "$T/home/.cache/nr/run.id")
expect_out "failed run names its saved log" "log saved at $T/home/.cache/nr/run.$runid.log"
if [ "$(cat "$T/home/.cache/nr/run.$runid.log" 2>/dev/null)" = "failure output" ]; then
	ok "failed run log has the build output"
else
	bad "failed run log missing or wrong"
fi

# 10. Successful runs do not leave per-run logs, and old failed logs are pruned.
setup
out=$(HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
	XDG_CONFIG_HOME="$T/home/.config" NR_STUB_RC=0 NR_STUB_LOG="ok output" \
	fish -c 'nr --wait' 2>&1)
rc=$?
expect_rc "successful run succeeds" 0
count=$(find "$T/home/.cache/nr" -maxdepth 1 -name 'run.*.log' | wc -l | tr -d ' ')
if [ "$count" -eq 0 ]; then
	ok "successful run writes no failed-run log"
else
	bad "successful run wrote a failed-run log"
fi
setup
mkdir -p "$T/home/.cache/nr"
for i in $(seq -w 1 25); do
	: >"$T/home/.cache/nr/run.old-$i.log"
	touch -t "2026010100$i" "$T/home/.cache/nr/run.old-$i.log"
done
out=$(HOME="$T/home" PATH="$T/bin:$PATH" FAKE_TMUX_STATE="$T/tmux" \
	XDG_CONFIG_HOME="$T/home/.config" NR_STUB_RC=7 NR_STUB_LOG="failure output" \
	fish -c 'nr --wait' 2>&1)
rc=$?
expect_rc "failed run with old logs succeeds" 7
runid=$(cat "$T/home/.cache/nr/run.id")
count=$(find "$T/home/.cache/nr" -maxdepth 1 -name 'run.*.log' | wc -l | tr -d ' ')
if [ "$count" -eq 20 ] && [ ! -e "$T/home/.cache/nr/run.old-01.log" ] &&
	[ -e "$T/home/.cache/nr/run.old-07.log" ] && [ -e "$T/home/.cache/nr/run.$runid.log" ]; then
	ok "prunes old failed-run logs to the newest 20"
else
	bad "failed-run log pruning wrong (count=$count)"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
