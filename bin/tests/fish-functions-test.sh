#!/usr/bin/env bash
# fish-functions tests — the shell helpers with real logic: myip, myweather,
# nix-shell and newpost, against stub tools in a throwaway HOME.
#
#   bash ~/bin/tests/fish-functions-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/fish-functions-tests.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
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
expect_log() {
	if grep -qxF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
}
expect_no_log() {
	if grep -qF -- "$2" "$T/log"; then bad "$1 — found '$2' in: $(cat "$T/log")"; else ok "$1"; fi
}

if ! command -v fish >/dev/null 2>&1; then
	echo "SKIP: fish not on PATH"
	exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
	echo "SKIP: jq not on PATH"
	exit 0
fi
FISH_BIN="$(command -v fish)"
JQ_DIR="$(dirname "$(command -v jq)")"

mkdir -p "$T/bin"
cat >"$T/bin/mylocation" <<'SH'
#!/bin/sh
printf 'mylocation\n' >>"$STUB_LOG"
case "${STUB_ML:-}" in
ip) printf '{"ip":"203.0.113.9"}\n' ;;
weather) printf '{"loc":"37.7,-122.4","city":"Testville","region":"CA"}\n' ;;
empty) printf '{}\n' ;;
*) exit 1 ;;
esac
SH
cat >"$T/bin/curl" <<'SH'
#!/bin/sh
printf 'curl:%s\n' "$*" >>"$STUB_LOG"
case "${STUB_CURL:-}" in
ip) printf '198.51.100.4\n' ;;
weather) printf 'Sunny 20C\n' ;;
*) exit 22 ;;
esac
SH
cat >"$T/bin/nix-shell" <<'SH'
#!/bin/sh
for a in "$@"; do
	printf 'nix-shell:arg:%s\n' "$a" >>"$STUB_LOG"
done
SH
cat >"$T/bin/date" <<'SH'
#!/bin/sh
printf '2026-12-22\n'
SH
cat >"$T/bin/hugo" <<'SH'
#!/bin/sh
for a in "$@"; do
	printf 'hugo:arg:%s\n' "$a" >>"$STUB_LOG"
done
exit "${STUB_HUGO_RC:-0}"
SH
cat >"$T/bin/editor" <<'SH'
#!/bin/sh
for a in "$@"; do
	printf 'editor:arg:%s\n' "$a" >>"$STUB_LOG"
done
SH
chmod +x "$T/bin/mylocation" "$T/bin/curl" "$T/bin/nix-shell" "$T/bin/date" \
	"$T/bin/hugo" "$T/bin/editor"

TEST_HOME="$T/home"
TEST_PATH="$T/bin:$JQ_DIR:/usr/bin:/bin:/usr/sbin:/sbin"
TEST_EDITOR="$T/bin/editor"
mkdir -p "$T/home"

run_fish() { # <fish code>; STUB_* variables come from the caller
	: >"$T/log"
	out=$(env HOME="$TEST_HOME" PATH="$TEST_PATH" STUB_LOG="$T/log" \
		STUB_ML="${STUB_ML:-}" STUB_CURL="${STUB_CURL:-}" \
		STUB_HUGO_RC="${STUB_HUGO_RC:-0}" EDITOR="$TEST_EDITOR" \
		"$FISH_BIN" --no-config -c "$1" 2>&1)
	rc=$?
}

echo "fish functions"

# ---- myip -------------------------------------------------------------------

STUB_ML=ip run_fish "source '$ROOT/.config/fish/functions/myip.fish'; myip"
expect_rc "myip uses mylocation's ip" 0
expect_out "myip prints the mylocation ip" "203.0.113.9"
expect_log "myip calls mylocation" "mylocation"
expect_no_log "myip does not call curl when mylocation answers" "curl:"

STUB_ML=fail STUB_CURL=ip run_fish "source '$ROOT/.config/fish/functions/myip.fish'; myip"
expect_rc "myip falls back to curl" 0
expect_out "myip prints the icanhazip answer" "198.51.100.4"
expect_log "myip queries icanhazip with a timeout" "curl:-sf --max-time 5 https://icanhazip.com"

STUB_ML=fail STUB_CURL=fail run_fish "source '$ROOT/.config/fish/functions/myip.fish'; myip"
expect_rc "myip with no source exits 1" 1
expect_out "myip failure is explained" "Could not determine IP"

# ---- myweather --------------------------------------------------------------

STUB_ML=weather STUB_CURL=weather run_fish "source '$ROOT/.config/fish/functions/myweather.fish'; myweather"
expect_rc "myweather exits 0" 0
expect_out "myweather prints city and region" "Weather report: Testville, CA"
expect_out "myweather prints the forecast" "Sunny 20C"
expect_log "myweather queries wttr.in for loc" "curl:-s wttr.in/~37.7,-122.4?uQ0"

STUB_ML=empty run_fish "source '$ROOT/.config/fish/functions/myweather.fish'; myweather"
expect_rc "myweather without a location exits 1" 1
expect_out "myweather explains the missing location" "Could not determine location"

# ---- nix-shell --------------------------------------------------------------

run_fish "source '$ROOT/.config/fish/functions/nix-shell.fish'; nix-shell -p jq"
expect_rc "nix-shell wrapper exits 0" 0
expect_log "nix-shell passes -p" "nix-shell:arg:-p"
expect_log "nix-shell passes the package" "nix-shell:arg:jq"
expect_log "nix-shell defaults to fish" "nix-shell:arg:--command"
expect_log "nix-shell passes fish as the command" "nix-shell:arg:fish"

run_fish "source '$ROOT/.config/fish/functions/nix-shell.fish'; nix-shell --run 'echo hi'"
expect_rc "nix-shell --run exits 0" 0
expect_log "nix-shell --run is forwarded" "nix-shell:arg:--run"
expect_log "nix-shell --run keeps its spaced command" "nix-shell:arg:echo hi"
expect_no_log "nix-shell --run does not add --command" "nix-shell:arg:--command"

run_fish "source '$ROOT/.config/fish/functions/nix-shell.fish'; nix-shell --command 'echo hi'"
expect_rc "nix-shell --command exits 0" 0
expect_log "nix-shell --command is forwarded" "nix-shell:arg:--command"
expect_log "nix-shell --command keeps its spaced command" "nix-shell:arg:echo hi"
expect_no_log "nix-shell --command is not duplicated" "nix-shell:arg:fish"

# ---- newpost ----------------------------------------------------------------

NEWPOST="set -g _os linux; source '$ROOT/.config/fish/conf.d/10-aliases.fish'; newpost"
mkdir -p "$T/home/Documents/undated/repos/blog"

run_fish "$NEWPOST 'Hello, World! Again'"
expect_rc "newpost exits 0" 0
expect_log "newpost asks hugo for a dated slug" "hugo:arg:content/posts/2026-12-22-hello-world-again.md"
expect_log "newpost opens the new post in the editor" "editor:arg:content/posts/2026-12-22-hello-world-again.md"

run_fish "$NEWPOST Hello, World!"
expect_rc "newpost joins multiple title args" 0
expect_log "newpost joins args into one slug" "hugo:arg:content/posts/2026-12-22-hello-world.md"

run_fish "$NEWPOST"
expect_rc "newpost without a title exits 1" 1
expect_out "newpost prints usage" "usage: newpost <title>"
expect_no_log "newpost does not call hugo without a title" "hugo:arg:"

TEST_HOME="$T/emptyhome"
mkdir -p "$T/emptyhome"
run_fish "$NEWPOST Some Title"
expect_rc "newpost without a blog dir exits 1" 1
expect_out "newpost names the missing blog dir" "newpost: blog dir not found"
TEST_HOME="$T/home"

STUB_HUGO_RC=1 run_fish "$NEWPOST Some Title"
expect_rc "newpost propagates hugo failure" 1
expect_no_log "newpost does not edit when hugo fails" "editor:arg:"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
