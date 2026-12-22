#!/usr/bin/env bash
# Known-item retrieval benchmark — the curated docs in this repo.
#
# Each case is a query plus a fragment of the file that should answer it. The
# question is deliberately "can it find what I know is there", not "is the
# ranking pretty": every case here has exactly one right answer, and a miss
# means recall cannot be trusted by the phase-5 dedupe, which uses it to check
# a candidate principle against what docs/learnings already says.
#
# Self-contained: the corpus is the repo's docs/learnings and the memory store
# is a throwaway fixture, so this runs in CI without the machine's archive.
#
#   bash ~/bin/tests/recall-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MEM="${MEM_BIN:-$HERE/../mem}"
TOP=3

T="$(mktemp -d "${TMPDIR:-/tmp}/recall-tests.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/mem/principles" "$T/raw" "$T/index"
cat > "$T/mem/principles/proposed-2026-01-01.md" <<'MD'
# Proposed principles

## Signal: fixture

### pipe-masks-exit-code
**Status**: proposed
**Statement**: A pipeline reports only the last command's exit status, so a failed push can exit 0 behind tail; verify with rev-parse.

### new-widget-rule
**Status**: proposed
**Statement**: Widgets must be greased quarterly with unobtainium.
MD

export MEMORY_DIR="$T/mem" MEMORY_RAW="$T/raw" MEM_INDEX_DIR="$T/index"
export MEM_DOCS="$ROOT/docs/learnings" MEM_EMBED_KEY_FILE="$T/absent-secret"

ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
pass=0
fail=0
details=()

check() {
    local query="$1" want="$2" found snapshot
    # The JSON goes through a file: python3 reading its program from stdin
    # cannot also read the pipe, which is exactly how this test first failed.
    snapshot="$(mktemp)"
    "$MEM" recall "$query" --days 3650 --limit 20 --json >"$snapshot" 2>/dev/null
    found=$(python3 -c 'import json, sys
want, path = sys.argv[1], sys.argv[2]
try:
    hits = json.load(open(path))
except Exception:
    print("none"); raise SystemExit
for rank, hit in enumerate(hits, 1):
    if want in hit.get("session", ""):
        print(rank); break
else:
    print("none")' "$want" "$snapshot")
    rm -f "$snapshot"
    if [ "$found" = "none" ]; then
        printf '  MISS  %-42s %s\n' "$query" "$want"
        fail=$((fail + 1))
        details+=("$query -> $want")
    elif [ "$found" -le "$TOP" ]; then
        printf '  HIT   %-42s %s (rank %s)\n' "$query" "$want" "$found"
        pass=$((pass + 1))
    else
        printf '  WEAK  %-42s %s (rank %s)\n' "$query" "$want" "$found"
        fail=$((fail + 1))
        details+=("$query -> $want (rank $found)")
    fi
}

echo "== known-item retrieval (top $TOP) =="
check "pipe masks exit code"              "pipe-masks-exit-code"
check "Secretive TouchID push refused"    "secretive-touchid"
check "Osaurus snapshot too large"        "osaurus-shell-run-needs"
check "protocol relative URL host"        "url-relative-path-becomes-host"
check "opencode plugin reload registry"   "plugin-reload-breaks"
check "opencode remembers variant"        "remembers-variant-per-model"
check "showuntrackedfiles hides untracked" "showuntrackedfiles-hides"
check "url resolution is a library bug"   "url-relative-path-becomes-host"

echo "== proposals: audit against the curated docs =="
out=$("$MEM" principles --audit 2>&1)
case "$out" in
    *"already documented"*) ok "audit classifies proposals as documented or new" ;;
    *) bad "audit produced no verdict: $(printf '%s' "$out" | head -1)" ;;
esac
if printf '%s' "$out" | grep -qE '^  (DOC|NEW) '; then
    ok "audit lists each proposal with its verdict"
else
    bad "audit produced no per-proposal rows"
fi

echo
if [ ${#details[@]} -gt 0 ]; then
    printf 'missed:\n'
    for d in ${details[@]+"${details[@]}"}; do printf '  - %s\n' "$d"; done
fi
printf 'summarized: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
