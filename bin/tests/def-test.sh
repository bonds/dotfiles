#!/usr/bin/env bash
# def tests — usage, Scrabble cache handling, the dictionaryapi path, the
# Wiktionary fallback and HTML/entity cleanup, against stub curl in a
# throwaway HOME.
#
#   bash ~/bin/tests/def-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
DEF="$ROOT/bin/def"
T="$(mktemp -d "${TMPDIR:-/tmp}/def-tests.XXXXXX")" || exit 1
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
	if grep -qF -- "$2" "$T/log"; then ok "$1"; else bad "$1 — no '$2' in: $(cat "$T/log")"; fi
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

mkdir -p "$T/bin"
cat >"$T/bin/curl" <<'SH'
#!/bin/sh
printf 'curl:%s\n' "$*" >>"$STUB_LOG"
case "$*" in
*scrabble*)
	if [ "${STUB_SCRABBLE:-ok}" = ok ]; then
		printf 'hello\nworld\n-e\n'
		exit 0
	fi
	exit 22
	;;
*dictionaryapi.dev*)
	if [ "${STUB_DICT:-ok}" = ok ]; then
		cat <<'JSON'
[{"word":"hello","phonetics":[{"text":"/həˈləʊ/"},{"text":""}],"meanings":[{"partOfSpeech":"noun","definitions":[{"definition":"A <b>greeting</b> &amp; salutation"}]},{"partOfSpeech":"verb","definitions":[{"definition":"To greet"}]}]}]
JSON
		exit 0
	fi
	exit 22
	;;
*wiktionary.org*)
	if [ "${STUB_WIKTIONARY:-ok}" = ok ]; then
		printf '{"en":[{"partOfSpeech":"noun","definitions":[{"definition":"A <i>word</i> &quot;test&quot;"}]}]}\n'
		exit 0
	fi
	exit 22
	;;
esac
exit 1
SH
chmod +x "$T/bin/curl"

setup() { # [words-file content]
	rm -rf "${T:?}/home"
	mkdir -p "$T/home/.local/share"
	if [ $# -gt 0 ]; then
		printf '%s' "$1" >"$T/home/.local/share/scrabble-words.txt"
	fi
}

run_def() { # args...; STUB_* variables are read from the caller's environment
	: >"$T/log"
	out=$(env HOME="$T/home" PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
		STUB_LOG="$T/log" \
		STUB_SCRABBLE="${STUB_SCRABBLE:-ok}" \
		STUB_DICT="${STUB_DICT:-ok}" \
		STUB_WIKTIONARY="${STUB_WIKTIONARY:-ok}" \
		"$FISH_BIN" "$DEF" "$@" 2>&1)
	rc=$?
}

echo "def"

# 1. No arguments prints usage and fails.
setup
run_def
expect_rc "no arguments exits 1" 1
expect_out "no arguments prints usage" "usage: def <word>"

# 2. A cached word list and dictionaryapi result: phonetics, Scrabble verdict
#    and cleaned definitions.
setup $'hello\nworld\n'
STUB_DICT=ok STUB_WIKTIONARY=ok run_def hello
expect_rc "dictionaryapi path exits 0" 0
expect_out "prints the word" $'\nhello\n'
expect_out "prints the phonetic spelling" "/həˈləʊ/"
expect_out "marks a valid Scrabble word" "✅ valid Scrabble word"
expect_out "strips tags and decodes &amp;" "greeting & salutation"
expect_out "prints a second meaning" "To greet"
if grep -qF 'curl:-sL --connect-timeout 5 https://api.dictionaryapi.dev/api/v2/entries/en/hello' "$T/log"; then
	ok "queries dictionaryapi for the lowercased word"
else
	bad "dictionaryapi URL wrong: $(cat "$T/log")"
fi
if grep -q 'wiktionary.org' "$T/log"; then
	bad "wiktionary was queried after a successful dictionaryapi lookup"
else
	ok "does not fall back after a successful lookup"
fi

# 3. A word absent from the list is reported as not a Scrabble word.
setup $'hello\nworld\n'
STUB_DICT=fail STUB_WIKTIONARY=fail run_def zzz
expect_rc "unknown word still exits 0" 0
expect_out "marks an invalid Scrabble word" "❌ not a Scrabble word"
expect_out "reports when no definitions are found" "no definitions found"

# 4. A dash-leading word is looked up as a fixed string, not a grep option.
setup $'hello\nworld\n-e\n'
STUB_DICT=fail STUB_WIKTIONARY=fail run_def -e
expect_rc "dash-leading word exits 0" 0
expect_out "dash-leading word is found in the word list" "✅ valid Scrabble word"

# 5. dictionaryapi failure falls back to Wiktionary and cleans its entities.
setup $'hello\nworld\n'
STUB_DICT=fail STUB_WIKTIONARY=ok run_def hello
expect_rc "wiktionary fallback exits 0" 0
expect_log "dictionaryapi is tried first" "curl:-sL --connect-timeout 5 https://api.dictionaryapi.dev/api/v2/entries/en/hello"
expect_log "wiktionary fallback is queried" "curl:-sL --connect-timeout 5 https://en.wiktionary.org/api/rest_v1/page/definition/hello"
expect_out "wiktionary definition is cleaned" 'A word "test"'

# 6. A missing word list is downloaded and cached.
setup
STUB_SCRABBLE=ok STUB_DICT=fail STUB_WIKTIONARY=fail run_def hello
expect_rc "first run with no cache exits 0" 0
expect_out "cache download is announced" "caching Scrabble word list... done"
expect_log "scrabble list is downloaded" "curl:-sL --connect-timeout 10 https://raw.githubusercontent.com/redbo/scrabble/master/dictionary.txt"
if [ -f "$T/home/.local/share/scrabble-words.txt" ]; then
	ok "downloaded word list is cached"
else
	bad "word list was not cached"
fi
expect_out "downloaded list is used immediately" "✅ valid Scrabble word"

# 7. A failed download does not leave an empty file that poisons future runs.
setup
STUB_SCRABBLE=fail STUB_DICT=fail STUB_WIKTIONARY=fail run_def hello
expect_rc "failed cache download exits 0" 0
expect_out "failed cache download is reported" "caching Scrabble word list... failed"
if [ -e "$T/home/.local/share/scrabble-words.txt" ]; then
	bad "failed download left a cache file behind"
else
	ok "failed download leaves no cache file"
fi
STUB_SCRABBLE=ok STUB_DICT=fail STUB_WIKTIONARY=fail run_def hello
expect_rc "retry after failed download exits 0" 0
expect_out "retry downloads the list again" "caching Scrabble word list... done"
if [ -s "$T/home/.local/share/scrabble-words.txt" ]; then
	ok "retry caches the word list"
else
	bad "retry did not populate the cache"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
