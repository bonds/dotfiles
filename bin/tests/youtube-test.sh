#!/usr/bin/env bash
# youtube tests — option parsing, the mpv/yt-dlp/polyptych dispatch paths and
# the download retry loop, against stub binaries in a throwaway directory.
#
#   bash ~/bin/tests/youtube-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
YOUTUBE="$ROOT/bin/youtube"
T="$(mktemp -d "${TMPDIR:-/tmp}/youtube-tests.XXXXXX")" || exit 1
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
	if grep -qF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
}

mkdir -p "$T/bin" "$T/home/Documents/undated/repos/polyptych/polyptych.app/Contents/MacOS"
cat >"$T/bin/yt-dlp" <<'SH'
#!/bin/sh
printf 'yt-dlp:%s\n' "$*" >>"$STUB_LOG"
if [ "${STUB_FAIL_ONCE:-0}" = 1 ] && [ ! -e "$STUB_STATE" ]; then
	: >"$STUB_STATE"
	exit 1
fi
exit 0
SH
cat >"$T/bin/mpv" <<'SH'
#!/bin/sh
printf 'mpv:%s\n' "$*" >>"$STUB_LOG"
SH
cat >"$T/bin/sleep" <<'SH'
#!/bin/sh
printf 'sleep:%s\n' "$*" >>"$STUB_LOG"
SH
cat >"$T/home/Documents/undated/repos/polyptych/polyptych.app/Contents/MacOS/polyptych" <<'SH'
#!/bin/sh
printf 'polyptych:%s\n' "$*" >>"$STUB_LOG"
SH
chmod +x "$T/bin/yt-dlp" "$T/bin/mpv" "$T/bin/sleep" \
	"$T/home/Documents/undated/repos/polyptych/polyptych.app/Contents/MacOS/polyptych"

run_youtube() { # [VAR=value...] -- args...
	: >"$T/log"
	out=$(env HOME="$T/home" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" STUB_LOG="$T/log" "$@" 2>&1)
	rc=$?
}

echo "youtube"

# 1. No arguments prints usage and exits 3.
run_youtube "$YOUTUBE"
expect_rc "no arguments exits 3" 3
expect_out "no arguments prints usage" "Usage: youtube [-adp] <search terms>"

# 2. An unknown option prints usage and exits 2.
run_youtube "$YOUTUBE" -x cats
expect_rc "bad option exits 2" 2
expect_out "bad option prints usage" "Usage: youtube [-adp] <search terms>"

# 3. A plain search plays through mpv with ytdl.
run_youtube "$YOUTUBE" cats
expect_rc "search exits 0" 0
expect_log "search plays with mpv" "mpv:"
expect_log "search builds the ytdl URL" "ytdl://cats"
expect_log "search uses ytsearch" "default-search=ytsearch"

# 4. -a picks the audio-only mpv format.
run_youtube "$YOUTUBE" -a cats
expect_rc "audio search exits 0" 0
expect_log "audio uses the bestaudio format" "format=bestaudio"
expect_log "audio builds the ytdl URL" "ytdl://cats"

# 5. -p opens polyptych with the ytdl URL.
run_youtube "$YOUTUBE" -p cats
expect_rc "polyptych search exits 0" 0
expect_log "polyptych receives the ytdl URL" "polyptych:ytdl://cats"

# 6. -d downloads with yt-dlp and aria2c.
run_youtube "$YOUTUBE" -d cats
expect_rc "download exits 0" 0
expect_log "download calls yt-dlp" "yt-dlp:"
expect_log "download uses ytsearch" "--default-search ytsearch"
expect_log "download passes aria2c" "--external-downloader aria2c"
expect_log "download passes the search term" "cats"

# 7. -d -a downloads the audio-only format.
run_youtube "$YOUTUBE" -d -a cats
expect_rc "audio download exits 0" 0
expect_log "audio download uses bestaudio" "yt-dlp:--format bestaudio"
expect_log "audio download passes the search term" "cats"

# 8. A failed download retries after sleeping 60 seconds.
rm -f "$T/state"
run_youtube STUB_FAIL_ONCE=1 STUB_STATE="$T/state" "$YOUTUBE" -d cats
expect_rc "retry succeeds" 0
attempts=$(grep -c '^yt-dlp:' "$T/log")
if [ "$attempts" = 2 ]; then
	ok "failed download is retried once"
else
	bad "yt-dlp ran $attempts times, want 2: $(cat "$T/log")"
fi
expect_log "retry sleeps 60 seconds" "sleep:60"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
