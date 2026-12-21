#!/usr/bin/env bash
# mem test suite — the shared memory CLI (bin/mem).
#
# Every case runs against a throwaway MEM_DIR and fixture session stores, so it
# never touches the real inbox, ~/DECISIONS.md or any harness' database.
#
#   bash ~/bin/tests/mem-test.sh
set -uo pipefail

# Never inherit a hook's GIT_DIR/GIT_WORK_TREE: fixtures make their own repos.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX

HERE="$(cd "$(dirname "$0")/.." && pwd)"
MEM="$HERE/mem"
T="$(mktemp -d "/tmp/mem-tests.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
pass=0
fail=0

ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
check_rc() { # check_rc <expected> <actual> <label>
    if [ "$1" -eq "$2" ]; then ok "$3 (rc $2)"; else bad "$3 (expected rc $1, got $2)"; fi
}

setup() {
    rm -rf "$T"
    mkdir -p "$T/mem" "$T/repo/docs/learnings" "$T/pi"
    printf '# Learnings\n\nDomain lessons.\n\n## Entries\n\n' > "$T/repo/docs/learnings/README.md"
    # A three-axis semantic space where "mutex" and "flock" share an axis, so a
    # query can match a passage containing none of its words; the third axis
    # dilutes a passage's vector, which is how a one-word query is made to score
    # under the absolute floor. Written by setup() because each section wipes $T.
    cat > "$T/embed.py" <<'EMBED'
import json, re, sys
SYN = {"mutex": 0, "flock": 0, "fcntl": 0, "push": 1, "remote": 1, "other": 2}
out = []
for text in json.load(sys.stdin):
    v = [0.0, 0.0, 0.0]
    for word in re.findall(r"[a-z]+", text.lower()):
        if word in SYN:
            v[SYN[word]] += 1.0
    out.append(v)
print(json.dumps(out))
EMBED
    (
        cd "$T/repo" || exit 1
        git init -q .
        git -c user.email=t@example.invalid -c user.name=test add -A
        git -c user.email=t@example.invalid -c user.name=test commit -qm init
    )
}

run() { # run <args...> — with the fixture store
    # MEM_EMBED_KEY_FILE points at nothing so a test can never reach the real
    # embeddings endpoint: an accidental network call in a test suite is a
    # flaky test that also costs money.
    MEMORY_DIR="$T/mem" MEM_PI_SESSIONS="$T/pi" MEM_OMP_SESSIONS="$T/omp" \
        MEM_OPENCODE_DB="$T/absent.db" MEM_HERMES_DB="$T/absent.db" \
        MEM_OSAURUS_DB="$T/absent.db" \
        MEMORY_RAW="$T/raw" MEM_INDEX_DIR="$T/index" MEM_DOCS="$T/repo/docs/learnings" \
        MEM_EMBED_KEY_FILE="$T/absent-secret" \
        "$MEM" "$@"
}

run_sem() { # run_sem <args...> — same, with the fixture embedder
    MEM_EMBED_CMD="python3 $T/embed.py" run "$@"
}

setup

printf '\n== help: one curated page, and per-command flags ==\n'
run --help > "$T/out" 2>&1
check_rc 0 $? "mem --help exits 0"
grep -q '^Ask — the closed loop' "$T/out" && ok "grouped by intent" || bad "no groups: $(head -3 "$T/out")"
grep -q '^Exit status:' "$T/out" && ok "documents exit status" || bad "no exit status"
grep -q '^usage: mem <command>' "$T/out" && ok "a short usage line" || bad "usage: $(head -1 "$T/out")"
run help > "$T/out2" 2>&1
cmp -s "$T/out" "$T/out2" && ok "mem help is the same page" || bad "help differs"
run help recall > "$T/out" 2>&1
grep -q '^usage: mem recall' "$T/out" && ok "mem help <command> is the command's flags" \
    || bad "no recall usage: $(head -2 "$T/out")"
run > "$T/out" 2>&1
check_rc 2 $? "bare mem is a usage error"

printf '\n== learn: writes the entry and indexes it ==\n'
setup
run learn flock-gap --repo "$T/repo" --title "flock is not on macOS" \
    --symptom "command -v flock exits 1" --cause "BSD userland has no flock(1)" \
    --fix "use fcntl.flock from python" > /dev/null
check_rc 0 $? "learn succeeds"
f="$(ls "$T/repo"/docs/learnings/*-flock-gap.md 2> /dev/null)"
[ -n "$f" ] && ok "wrote docs/learnings/<date>-flock-gap.md" || bad "no entry file"
grep -q '^## Symptom' "$f" && grep -q '^## Cause' "$f" && grep -q '^## Fix' "$f" \
    && ok "has the three required sections" || bad "sections missing"
grep -qF "[$(date +%Y-%m-%d) — flock is not on macOS](2026" "$T/repo/docs/learnings/README.md" \
    && ok "indexed in README.md" || bad "not indexed"
run learn flock-gap --repo "$T/repo" --title "again" --symptom s --cause c --fix f > /dev/null 2>&1
check_rc 1 $? "refuses to overwrite an existing entry"

printf '\n== graph: learning evidence, candidates, principles, gaps ==\n'
setup
mkdir -p "$T/mem/principles"
cat > "$T/repo/docs/learnings/2026-12-09-flock-gap.md" <<'EOF'
# flock is not on macOS

## Symptom

command -v flock exits 1.

## Evidence

- `session://pi/sess-graph#turn-4`
EOF
cat > "$T/repo/docs/learnings/2026-12-09-no-evidence.md" <<'EOF'
# No evidence yet

## Symptom

A memory with no provenance.

## Cause

Written before evidence was required.
EOF
cat > "$T/mem/principles/proposed-2026-12-09.md" <<'EOF'
# Proposed principles

### graph-without-provenance
**Statement**: A graph without provenance is a vibe, not a memory.
**Evidence**: session://omp/sess-graph#turn-9
EOF
printf -- '- [2026-12-09 10:00] note — candidate with evidence — session://omp/sess-graph#turn-2\n' \
    >> "$T/mem/inbox.md"
run graph --json > "$T/out" 2>&1
check_rc 0 $? "graph --json succeeds"
jq -e '.nodes[] | select(.kind=="learning" and .title=="flock is not on macOS") | select(.is_gap == false) | .id' \
    "$T/out" > /dev/null && ok "learning with Evidence is traced" || bad "traced learning missing"
jq -e '.nodes[] | select(.kind=="learning" and .title=="No evidence yet") | select(.is_gap == true) | .id' \
    "$T/out" > /dev/null && ok "learning without Evidence is a gap" || bad "gap not marked"
jq -e '.edges[] | select(.kind=="derived_from" and (.target | contains("#turn-4"))) | .source' \
    "$T/out" > /dev/null && ok "learning points at the verbatim turn" || bad "no derived_from edge"
jq -e '.nodes[] | select(.kind=="principle") | .id' "$T/out" > /dev/null \
    && ok "principle proposal is a node" || bad "principle missing"
jq -e '.nodes[] | select(.kind=="candidate") | .id' "$T/out" > /dev/null \
    && ok "inbox candidate is a node" || bad "candidate missing"
jq -e '.stats.gaps >= 1 and .stats.nodes >= 6 and .stats.edges >= 3' "$T/out" > /dev/null \
    && ok "stats count nodes, edges and gaps" || bad "bad stats: $(cat "$T/out")"
run graph > "$T/out" 2>&1
check_rc 0 $? "graph text output succeeds"
grep -q 'gap  learning  No evidence yet' "$T/out" && ok "text output names the gap" || bad "no gap line"

printf '\n== trace and curated threads ==\n'
setup
mkdir -p "$T/mem/principles"
cat > "$T/repo/docs/learnings/2026-12-09-gap-closed.md" <<'EOF'
# Gap closed by curation

## Symptom

A learning with no anchor, linked to a candidate that has one.
EOF
cat > "$T/repo/docs/learnings/2026-12-09-traced.md" <<'EOF'
# Traced learning

## Symptom

A learning with its own anchor.

## Evidence

- `session://pi/sess-trace#turn-7`
EOF
cat > "$T/repo/docs/learnings/2026-12-09-sibling.md" <<'EOF'
# Sibling learning

## Symptom

Another learning that shares the same session.

## Evidence

- `session://pi/sess-trace#turn-9`
EOF
printf -- '- [2026-12-09 10:00] note — candidate with evidence — session://omp/sess-trace#turn-2\n' \
    >> "$T/mem/inbox.md"
run trace "Traced learning" --json > "$T/out" 2>&1
check_rc 0 $? "trace --json succeeds"
jq -e '.target_id == "learning:2026-12-09-traced" and (.paths | length) >= 1' "$T/out" > /dev/null \
    && ok "trace resolves a title and returns a path" || bad "bad trace: $(cat "$T/out")"
run trace "Gap closed by curation" --json > "$T/out" 2>&1
jq -e '.nodes[] | select(.id == "learning:2026-12-09-gap-closed") | .is_gap == true' "$T/out" > /dev/null \
    && ok "trace carries the graph's honest gap state" || bad "gap missing from trace"
run trace "Traced learning" --json > "$T/out" 2>&1
jq -e '.nodes[] | select(.id == "learning:2026-12-09-sibling")' "$T/out" > /dev/null \
    && bad "trace crossed a shared session into an unrelated sibling" \
    || ok "trace does not cross a shared session into unrelated siblings"

run thread save "Gap closed by curation" --id close-the-gap \
    --title "Close the gap" --note "The candidate is the missing origin." --json > "$T/out" 2>&1
check_rc 0 $? "thread save succeeds"
jq -e '.id == "close-the-gap" and .root == "learning:2026-12-09-gap-closed"' "$T/out" > /dev/null \
    && ok "thread stores its root" || bad "bad thread: $(cat "$T/out")"
[ -f "$T/mem/threads/close-the-gap.md" ] && ok "thread is plain Markdown" || bad "no thread file"
grep -q '## Why' "$T/mem/threads/close-the-gap.md" && ok "thread records the note" || bad "no note section"

cand="$(run graph --json | jq -r '.nodes[] | select(.kind == "candidate") | .id' | head -1)"
run thread link close-the-gap "learning:2026-12-09-gap-closed" "$cand" \
    --kind derived_from --note "reviewed" --json > "$T/out" 2>&1
check_rc 0 $? "thread link succeeds"
run thread list --json > "$T/out" 2>&1
jq -e '.threads[] | select(.id == "close-the-gap") | .links[0].target == "'"$cand"'"' "$T/out" > /dev/null \
    && ok "thread list carries the curated link" || bad "link missing: $(cat "$T/out")"

run graph --json > "$T/out" 2>&1
jq -e '.nodes[] | select(.id == "learning:2026-12-09-gap-closed") | .is_gap == false' "$T/out" > /dev/null \
    && ok "a curated link closes the audit gap" || bad "gap not closed: $(cat "$T/out")"
jq -e '.edges[] | select(.source == "learning:2026-12-09-gap-closed" and .curated == true) | .evidence' "$T/out" > /dev/null \
    && ok "curated edge keeps its thread evidence" || bad "curated edge missing"

run trace "learning:2026-12-09-gap-closed" --json > "$T/out" 2>&1
check_rc 0 $? "trace accepts a node id"
jq -e '.paths[] | length >= 3' "$T/out" > /dev/null \
    && ok "trace follows the curated link to evidence" || bad "no curated path: $(cat "$T/out")"

run thread unlink close-the-gap "learning:2026-12-09-gap-closed" "$cand" --kind derived_from > "$T/out" 2>&1
check_rc 0 $? "thread unlink succeeds"
run graph --json > "$T/out" 2>&1
jq -e '.nodes[] | select(.id == "learning:2026-12-09-gap-closed") | .is_gap == true' "$T/out" > /dev/null \
    && ok "removing the link reopens the gap" || bad "gap did not reopen"
run thread remove close-the-gap > "$T/out" 2>&1
check_rc 0 $? "thread remove succeeds"
[ ! -f "$T/mem/threads/close-the-gap.md" ] && ok "thread file is gone" || bad "thread file remains"

printf '\n== threads: notes, ambiguity, and per-root isolation ==\n'
setup
mkdir -p "$T/repoB/docs/learnings"
for root in "$T/repo" "$T/repoB"; do
    printf '# Shared\n\n## Symptom\n\nNo anchor.\n' > "$root/docs/learnings/2026-12-09-shared.md"
    printf '# Anchored\n\n## Symptom\n\nHas an anchor.\n\n## Evidence\n\n- `session://pi/aaa#turn-1`\n'         > "$root/docs/learnings/2026-12-09-anchored.md"
done
printf '# Direct\n\n## Symptom\n\nDirect session evidence.\n\n## Evidence\n\n- `session://pi/aaa`\n' \
    > "$T/repo/docs/learnings/2026-12-09-direct.md"
printf -- '- [2026-12-09 10:00] note — one — session://pi/aaa#turn-1\n' >> "$T/mem/inbox.md"
printf -- '- [2026-12-09 11:00] note — two — session://pi/aaa#turn-2\n' >> "$T/mem/inbox.md"
run trace "inbox.md · 2026-12-09" --json > "$T/out" 2>&1
check_rc 1 $? "a shared exact anchor is ambiguous"
grep -q 'ambiguous' "$T/out" && ok "ambiguity names the target" || bad "no ambiguity message"

note=$'line one\n\n## Not a section\nline two'
run thread save "learning:2026-12-09-shared" --repo "$T/repo" --id isolated --title "Isolated" --note "$note" --json > "$T/out" 2>&1
check_rc 0 $? "thread with a heading in its note saves"
jq -r '.note' "$T/out" | grep -q 'Not a section' && ok "note heading survives the round trip" \
    || bad "note heading was truncated: $(jq -r '.note' "$T/out")"
run thread link isolated "learning:2026-12-09-shared" "session:pi/aaa" --repo "$T/repo" > "$T/out" 2>&1
check_rc 0 $? "thread link against repo A succeeds"
run thread link isolated "learning:2026-12-09-direct" "session:pi/aaa" --repo "$T/repo" > "$T/out" 2>&1
check_rc 0 $? "thread link can upgrade an automatic edge"
run graph --repo "$T/repo" --json > "$T/out" 2>&1
jq -e '.nodes[] | select(.id == "learning:2026-12-09-shared") | .is_gap == false' "$T/out" > /dev/null \
    && ok "repo A's curation closes repo A's gap" || bad "repo A gap stayed open"
jq -e '.edges[] | select(.source == "learning:2026-12-09-direct" and .target == "session:pi/aaa" and .kind == "derived_from") | .curated == true' "$T/out" > /dev/null \
    && ok "a curated duplicate is marked curated" || bad "curated duplicate lost its flag"
run graph --repo "$T/repoB" --json > "$T/out" 2>&1
jq -e '.nodes[] | select(.id == "learning:2026-12-09-shared") | .is_gap == true' "$T/out" > /dev/null \
    && ok "repo B's identical node is not certified by repo A's thread" \
    || bad "repo A's thread leaked into repo B"

printf '\n== learn: refuses outside a repo, accepts --repo ==\n'
setup
( cd /tmp && MEMORY_DIR="$T/mem" "$MEM" learn nope --title t --symptom s --cause c --fix f ) > "$T/out" 2>&1
check_rc 1 $? "refuses with no repo"
grep -q "not inside a git repository" "$T/out" && ok "says why, and what to do instead" \
    || bad "no guidance: $(cat "$T/out")"
grep -q "mem inbox add" "$T/out" && ok "points agent-behaviour lessons at the inbox" || bad "no inbox pointer"

printf '\n== learn: from $HOME falls back to the dotfiles edit checkout ==\n'
# The dotfiles repo has no .git in $HOME, so `rev-parse --show-toplevel` fails
# there; without a fallback this died even though the lesson had an obvious
# home. MEM_DOTFILES_WORKTREE keeps the write inside the fixture.
mkdir -p "$T/wt/docs/learnings"
printf '# Learnings\n\nDomain lessons.\n\n## Entries\n\n' > "$T/wt/docs/learnings/README.md"
(
    cd "$HOME" || exit 1
    MEMORY_DIR="$T/mem" MEM_DOTFILES_WORKTREE="$T/wt" \
        "$MEM" learn home-fallback --title "from home" --symptom s --cause c --fix f
) > "$T/out" 2>&1
check_rc 0 $? "learn from \$HOME succeeds"
f="$(ls "$T/wt"/docs/learnings/*-home-fallback.md 2> /dev/null)"
[ -n "$f" ] && ok "wrote into the edit checkout" || bad "no entry in the worktree: $(cat "$T/out")"
grep -qF 'home-fallback' "$T/wt/docs/learnings/README.md" && ok "indexed there" || bad "not indexed"
# The fallback must stay narrow: outside $HOME there is no reason to assume the
# caller means the dotfiles repo, so this has to keep failing.
(
    cd /tmp || exit 1
    MEMORY_DIR="$T/mem" MEM_DOTFILES_WORKTREE="$T/wt" \
        "$MEM" learn outside-home --title t --symptom s --cause c --fix f
) > /dev/null 2>&1
check_rc 1 $? "still refuses from outside \$HOME"

printf '\n== inbox: append, dedupe, header ==\n'
setup
run inbox add bash "rg -r is --replace" > /dev/null
check_rc 0 $? "appends"
grep -q '^# Learnings inbox' "$T/mem/inbox.md" && ok "creates the header" || bad "no header"
run inbox add bash "rg -r is --replace" > "$T/out" 2>&1
check_rc 1 $? "dedupes the same text"
grep -q 'already in the inbox' "$T/out" && ok "says it was already there" || bad "no dedupe message"
[ "$(grep -c '^- \[' "$T/mem/inbox.md")" -eq 1 ] && ok "one line, not two" || bad "duplicated"
run inbox add correction "no, use config push" --session abcd1234 > /dev/null
grep -q 'session abcd1234' "$T/mem/inbox.md" && ok "records the session" || bad "session missing"
# With a harness, the session becomes an anchor `mem why` and `mem show` can
# resolve; without one it stays the old, unresolvable form.
run inbox add bash "xcodebuild failed on the scheme" \
    --harness omp --session 01a247e7-0726-7660-8920-5bc0694e043d > /dev/null
grep -q 'session://omp/01a247e7-0726-7660-8920-5bc0694e043d' "$T/mem/inbox.md" \
    && ok "writes a resolvable anchor" || bad "no anchor: $(cat "$T/mem/inbox.md")"
run inbox add bash "xcodebuild failed on the scheme" \
    --harness pi --session 01a00000-dead-beef-0000-000000000000 > "$T/out" 2>&1
check_rc 1 $? "the same lesson from another session dedupes"
grep -q 'already in the inbox' "$T/out" && ok "signature ignores the anchor" \
    || bad "anchor leaked into the signature: $(cat "$T/out")"
# A capture hook writes its dedupe tag after the session, so the strip cannot be
# anchored to end-of-line — with `$` the same failure in two sessions was two
# candidates. Compared on the signature itself, because `distill` prints every
# line either way.
python3 - "$MEM" <<'PY' && ok "a tag after the anchor still dedupes" || bad "hook lines did not dedupe"
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("m", sys.argv[1])
spec = importlib.util.spec_from_loader("m", loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
a = "- [2026-12-05 10:00] bash — command not found: foo — ~/repo — session://pi/aaa-111 <!--k:deadbeef-->"
b = "- [2026-12-06 11:00] bash — command not found: foo — ~/repo — session://omp/bbb-222 <!--k:deadbeef-->"
sys.exit(0 if m.candidate_signature(a) == m.candidate_signature(b) else 1)
PY

printf '\n== distill: prints candidates and the ladder ==\n'
setup
run inbox add bash "one" > /dev/null
run inbox add correction "two" > /dev/null
run distill > "$T/out" 2>&1
check_rc 0 $? "distill runs"
grep -q '2 candidate(s)' "$T/out" && ok "counts candidates" || bad "wrong count"
grep -q 'Promotion ladder' "$T/out" && ok "prints the ladder" || bad "no ladder"
grep -q 'rung 3' "$T/out" && ok "carries the seen-twice rule" || bad "ladder incomplete"

printf '\n== distill: an empty inbox is not an error ==\n'
setup
run distill > "$T/out" 2>&1
check_rc 0 $? "distill on empty"
grep -q 'inbox is empty' "$T/out" && ok "says so" || bad "no message"

printf '\n== capture: refuses credentials, allows patterns ==\n'
setup
run inbox add bash "the token was ghp_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" > "$T/out" 2>&1
check_rc 1 $? "refuses a github token"
grep -q 'refused' "$T/out" && ok "says refused" || bad "no refusal: $(cat "$T/out")"
grep -q 'ghp_aaaa' "$T/out" && bad "echoed the secret back" || ok "does not echo the secret"
grep -q 'already in the inbox' "$T/out" && bad "wrote it anyway" || ok "wrote nothing"
[ -f "$T/mem/inbox.md" ] && bad "created the inbox" || ok "inbox untouched"
run inbox add bash "a ghp_ token is 36 characters" > /dev/null 2>&1
check_rc 0 $? "accepts a description of the shape"
run inbox add note "export GITHUB_TOKEN=abcdefghijklmnop1234 broke" > "$T/out" 2>&1
check_rc 1 $? "refuses an env-style assignment"
run inbox add note "export GITHUB_TOKEN=abcdefghijklmnop1234 broke" --allow-secret > /dev/null 2>&1
check_rc 0 $? "--allow-secret overrides"
run learn leaky --repo "$T/repo" --title t --symptom "curl -H 'Authorization: Bearer abcdefghijklmnop1234' 401" \
    --cause c --fix f > "$T/out" 2>&1
check_rc 1 $? "refuses a credential in --symptom"
[ -n "$(ls "$T/repo"/docs/learnings/*-leaky.md 2> /dev/null)" ] && bad "wrote the entry" || ok "wrote no entry"
run learn leaky --repo "$T/repo" --title t --symptom s --cause c --fix "the bearer header is 16+ chars" \
    > /dev/null 2>&1
check_rc 0 $? "a lesson about the header shape still lands"

printf '\n== distill: flags stale candidates ==\n'
setup
OLD=$(python3 -c 'import datetime;print((datetime.date.today()-datetime.timedelta(days=40)).isoformat())')
FRESH=$(python3 -c 'import datetime;print(datetime.date.today().isoformat())')
printf '%s\n' "- [$OLD 10:00] bash — an old unresolved line" "- [$FRESH 09:00] bash — a fresh one" \
    > "$T/mem/inbox.md"
run distill --no-check --json > "$T/out" 2>&1
check_rc 0 $? "distill --json runs"
python3 -c "import json;d=json.load(open('$T/out'));assert d['candidates'][0]['stale'] is True" \
    && ok "flags the 40d-old candidate" || bad "stale not flagged: $(cat "$T/out")"
python3 -c "import json;d=json.load(open('$T/out'));assert d['candidates'][1]['stale'] is False" \
    && ok "leaves the fresh one alone" || bad "fresh flagged stale"
run distill --no-check > "$T/out" 2>&1
grep -q 'STALE  40d' "$T/out" && ok "prints the age in text mode" || bad "no STALE line"
run distill --no-check --stale-days 100 > "$T/out" 2>&1
grep -q 'STALE' "$T/out" && bad "--stale-days ignored" || ok "--stale-days raises the bar"

printf '\n== distill: finds the rule a candidate would contradict ==\n'
setup
cat > "$T/rules.md" <<'RULES'
- Never force-push to a shared remote branch.
- Prefer rg (ripgrep) and fd over grep and find.
RULES
printf '%s\n' "- [$FRESH 10:00] correction — force-push to a shared remote branch is fine for feature work" \
    "- [$FRESH 10:01] bash — the oven timer beeps twice" > "$T/mem/inbox.md"
MEM_RULES="$T/rules.md" run distill --json > "$T/out" 2>&1
check_rc 0 $? "distill with a rules fixture runs"
python3 -c "import json;d=json.load(open('$T/out'));r=d['candidates'][0]['related'];assert r and r[0]['contradicts'] is True, r" \
    && ok "flags the polarity clash" || bad "clash missed: $(cat "$T/out")"
python3 -c "import json;d=json.load(open('$T/out'));assert d['candidates'][1]['related']==[]" \
    && ok "unrelated candidate stays clean" || bad "false positive on an unrelated line"
MEM_RULES="$T/rules.md" run distill > "$T/out" 2>&1
grep -q 'CONTRADICTS?' "$T/out" && ok "labels it in text mode" || bad "no CONTRADICTS? label"
grep -q 'may contradict a rule that already exists' "$T/out" && ok "summarises the clash count" \
    || bad "no summary line"
run distill --no-check > "$T/out" 2>&1
grep -q 'CONTRADICTS?' "$T/out" && bad "--no-check still scanned" || ok "--no-check skips the scan"

printf '\n== semantic: index, then query a vector space ==\n'
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-a" "$T/raw/messages/d1"
printf '{"i":0,"msg":"d1","role":"user","ts":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)" > "$T/raw/sessions/pi/2026/11/sess-a/turns.jsonl"
printf '{"role":"user","content":[{"type":"text","text":"the flock syscall lives in fcntl, and the append lock needs it to serialise writers"}]}' \
    > "$T/raw/messages/d1/d1.json"
run index --dry-run > "$T/out" 2>&1
check_rc 0 $? "index --dry-run needs no embedder"
grep -q '1 unit(s) in range, 1 to embed' "$T/out" && ok "counts the units" || bad "wrong count: $(cat "$T/out")"
[ -f "$T/index/semantic.db" ] && bad "dry run created a database" || ok "dry run writes nothing"
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index builds"
grep -q '1/1 embedded' "$T/out" && ok "embedded the turn" || bad "no progress: $(cat "$T/out")"
run_sem index > "$T/out" 2>&1
grep -q '0 to embed' "$T/out" && ok "re-indexing is incremental" || bad "re-embedded everything: $(cat "$T/out")"
run recall mutex --days 365 --source pi > "$T/out" 2>&1
grep -q 'nothing in the last' "$T/out" && ok "keyword search cannot find it" \
    || bad "keyword found it, so the fixture proves nothing"
run_sem recall mutex --days 365 --mode semantic --source pi > "$T/out" 2>&1
check_rc 0 $? "semantic recall runs"
grep -q 'fcntl' "$T/out" && ok "semantic recall finds the turn" || bad "semantic miss: $(cat "$T/out")"
run_sem recall mutex --days 365 --mode hybrid --source pi > "$T/out" 2>&1
check_rc 0 $? "hybrid recall runs"
grep -q 'fcntl' "$T/out" && ok "hybrid keeps the semantic hit" || bad "hybrid lost it: $(cat "$T/out")"
run recall mutex --days 365 --mode semantic --source pi > "$T/out" 2>&1
check_rc 0 $? "no embedder is not an error"
grep -q 'semantic search unavailable' "$T/out" && ok "says why, and falls back" || bad "no fallback message"
MEM_EMBED_MODEL=other/model run_sem recall mutex --mode semantic > "$T/out" 2>&1
check_rc 0 $? "a model mismatch is not fatal"
grep -q 'built with BAAI/bge-m3, not other/model' "$T/out" && ok "refuses to compare two models" \
    || bad "no model-mismatch message: $(cat "$T/out")"
MEM_EMBED_MODEL=other/model run_sem index > "$T/out" 2>&1
check_rc 1 $? "index refuses to mix models"
MEM_EMBED_CMD=false run index --rebuild > "$T/out" 2>&1
check_rc 1 $? "a failing embedder is an error"
grep -q 'no embedder' "$T/out" && ok "names the way out" || bad "no guidance: $(cat "$T/out")"

printf '\n== embeddings: the retry schedule outlasts a resolver outage ==\n'
# The night of 2026-12-06 lost its vector stage to 14 s of EAI_NONAME. The
# schedule is the protection, so count the attempts a 500 actually draws; the
# env override is what keeps the test from sleeping through 185 s.
setup
mkdir -p "$T/raw/messages/r1" "$T/raw/sessions/pi/2026/11/sess-r"
printf '{"role":"user","content":[{"type":"text","text":"retry schedule fixture, padded past the index floor with filler words"}]}' \
    > "$T/raw/messages/r1/r1.json"
printf '{"i":0,"msg":"r1","role":"user","ts":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)" \
    > "$T/raw/sessions/pi/2026/11/sess-r/turns.jsonl"
python3 - "$T" <<'PY' &
import http.server, sys, time
seen = []
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length") or 0))
        seen.append(1)
        self.send_response(500)
        self.end_headers()
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
srv.timeout = 20
open(sys.argv[1] + "/port", "w").write(str(srv.server_address[1]))
deadline = time.time() + 20
while len(seen) < 4 and time.time() < deadline:
    srv.handle_request()
open(sys.argv[1] + "/attempts", "w").write(str(len(seen)))
PY
server=$!
for _ in $(seq 200); do [ -s "$T/port" ] && break; sleep 0.05; done
port=$(cat "$T/port")
MEM_EMBED_URL="http://127.0.0.1:$port/v1/embeddings" MEM_EMBED_KEY=x \
MEM_EMBED_BACKOFF=0.01,0.01,0.01 run index > "$T/out" 2>&1
check_rc 1 $? "a 500 still exits 1 after the schedule"
grep -q 'embeddings unavailable' "$T/out" && ok "and reports the last error" \
    || bad "silent: $(cat "$T/out")"
wait "$server" 2>/dev/null
[ "$(cat "$T/attempts" 2>/dev/null)" = 4 ] && ok "one initial try plus three retries" \
    || bad "attempts: $(cat "$T/attempts" 2>/dev/null)"

printf '\n== semantic: the similarity floor ==\n'
setup
mkdir -p "$T/raw/messages"
# Cosine against the query axis is dialled by how many words sit on each axis:
# 3 flock / 4 push -> 0.60, 2/3 -> 0.555, 1/2 -> 0.447, 0 -> 0. The trailing
# words are unmapped padding that clears the 60-character index floor. One
# session per passage: recall caps a session at two hits, so four passages in
# one session would test the cap instead of the floor.
PAD="and this sentence is only padding, written to clear the index floor"
i=0
for text in "flock flock flock push push push push" \
    "flock flock push push push" "flock push push" "push remote"; do
    mkdir -p "$T/raw/messages/m$i" "$T/raw/sessions/pi/2026/11/sess-b$i"
    printf '{"role":"user","content":[{"type":"text","text":"%s %s"}]}' "$text" "$PAD" \
        > "$T/raw/messages/m$i/m$i.json"
    printf '{"i":0,"msg":"m%d","role":"user","ts":"%s"}\n' "$i" \
        "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)" > "$T/raw/sessions/pi/2026/11/sess-b$i/turns.jsonl"
    i=$((i + 1))
done
json_len() { python3 -c "import json;print(len(json.load(open('$T/out'))))" 2> /dev/null || echo ERR; }
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index builds the fixture"
grep -q '4 to embed' "$T/out" && ok "four passages indexed" || bad "wrong count: $(cat "$T/out")"
run_sem recall mutex --days 365 --mode semantic --source pi --json > "$T/out" 2>&1
[ "$(json_len)" = 2 ] && ok "the floor keeps the two close passages" || bad "expected 2: $(cat "$T/out")"
run_sem recall mutex --days 365 --mode semantic --source pi --min-score 0.58 --json > "$T/out" 2>&1
[ "$(json_len)" = 1 ] && ok "--min-score raises the floor" || bad "expected 1: $(cat "$T/out")"
run_sem recall mutex --days 365 --mode semantic --source pi --min-score 0 --json > "$T/out" 2>&1
[ "$(json_len)" = 4 ] && ok "--min-score 0 keeps everything" || bad "expected 4: $(cat "$T/out")"

printf '\n== semantic: a one-word query keeps its own best hit ==\n'
setup
mkdir -p "$T/raw/messages/w1" "$T/raw/sessions/pi/2026/11/sess-w"
# One passage on all three axes: cos with the one-word query "mutex" is 0.5,
# under the 0.55 absolute floor. The floor is calibrated for a phrase (a good
# multi-word query tops out at 0.62-0.66); a bare term has no direction to
# give, so judging it by that floor answered "nothing" for a term the index
# holds. `mem recall flock --mode semantic` did exactly that on the real index.
printf '{"role":"user","content":[{"type":"text","text":"mutex push remote other and this sentence is only padding, written to clear the index floor"}]}' \
    > "$T/raw/messages/w1/w1.json"
printf '{"i":0,"msg":"w1","role":"user","ts":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)" \
    > "$T/raw/sessions/pi/2026/11/sess-w/turns.jsonl"
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index builds the diluted passage"
run_sem recall mutex --days 365 --mode semantic --json > "$T/out" 2>&1
[ "$(json_len)" = 1 ] && ok "one word keeps the 0.5 hit the floor would drop" || bad "expected 1: $(cat "$T/out")"
run_sem recall mutex --days 365 --mode semantic --min-score 0.58 --json > "$T/out" 2>&1
[ "$(json_len)" = 0 ] && ok "an explicit --min-score is still obeyed" || bad "expected 0: $(cat "$T/out")"

printf '\n== recall: a long turn is searchable past its first 1,400 chars ==\n'
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-l" "$T/raw/messages/11" "$T/raw/messages/22"
# Turn 0 is 6 KB: the marker sits in the head and again in the tail, so a hit
# from either window must resolve to the same turn. Turn 1 mentions it too.
python3 - "$T/raw/messages/11/11.json" <<'PY'
import json, sys
head = "the quokkawindow flag starts here\n"
mid = "".join(f"build step {n}: compiling target part {n} ok\n" for n in range(140))
tail = "linker failed: quokkawindow at the end of the log\n"
body = head + mid + tail
assert len(body) > 4000, len(body)
json.dump({"role": "tool", "content": [{"type": "text", "text": body}]}, open(sys.argv[1], "w"))
PY
printf '{"role":"user","content":[{"type":"text","text":"quokkawindow also appears in a short turn"}]}' \
    > "$T/raw/messages/22/22.json"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-l","started":"%s","ended":"%s","cwd":"/tmp","turns":2}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-l/session.json"
printf '{"i":0,"msg":"11","role":"tool","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-l/turns.jsonl"
printf '{"i":1,"msg":"22","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-l/turns.jsonl"
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index builds the long turn"
[ "$(run query "select count(*) c from scent where session='sess-l' and kind='turn'" | tail -1)" -ge 3 ] \
    && ok "the body is indexed in several windows" \
    || bad "windows: $(run query "select count(*) from scent where session='sess-l'")"
[ "$(run query "select count(*) c from turns where session='sess-l' and i=0 and length(text)=1400" | tail -1)" = 1 ] \
    && ok "turns.text stays the documented head" || bad "preview width changed"
# The marker's last occurrence is past the old 1,400-char cut: 2 windows of
# turn 0 plus turn 1, so three scent rows must match.
[ "$(run query "select count(*) c from scent where scent match '\"quokkawindow\"'" | tail -1)" = 3 ] \
    && ok "the tail is in the index, not just the head" \
    || bad "scent rows: $(run query "select count(*) from scent where scent match '\"quokkawindow\"'")"
run recall quokkawindow --days 365 --source archive --json > "$T/out" 2>&1
check_rc 0 $? "recall runs over the long turn"
python3 - "$T/out" <<'PY' && ok "two turns, one hit each, and the tail window is the snippet" || bad "chunked hits: $(cat "$T/out")"
import json, sys
hits = json.load(open(sys.argv[1]))
assert len(hits) == 2, [h["anchor"] for h in hits]
assert {h["anchor"] for h in hits} == {"session://pi/sess-l#turn-0", "session://pi/sess-l#turn-1"}, hits
long = [h for h in hits if h["anchor"].endswith("turn-0")][0]
assert "at the end" in long["text"], long["text"]
PY

printf '\n== archive: an index from an older schema is refused, not answered ==\n'
setup
mkdir -p "$T/index"
python3 - "$T/index/archive.db" <<'DB'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("create table meta (k text primary key, v text)")
con.execute("insert into meta values ('schema', '1')")
con.commit()
DB
run query "select 1" > "$T/out" 2>&1
check_rc 2 $? "a stale archive.db is an error"
grep -q 'predates this schema' "$T/out" && ok "and it names the fix" \
    || bad "message: $(cat "$T/out")"
# The ranked path must degrade to the rg fallback rather than query columns
# that are not there.
run recall anything --days 365 --source archive --json > "$T/out" 2>&1
check_rc 0 $? "recall still runs on a stale index"

printf '\n== hot: questions asked twice are materialised from the edges ==\n'
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-h1" "$T/raw/sessions/pi/2026/11/sess-h2" \
    "$T/raw/messages/aa" "$T/raw/messages/bb"
printf '{"role":"user","content":[{"type":"text","text":"flock across processes is the syscall"}]}' \
    > "$T/raw/messages/aa/aa.json"
printf '{"role":"user","content":[{"type":"text","text":"flock across processes: fcntl holds the lock"}]}' \
    > "$T/raw/messages/bb/bb.json"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-h1","started":"%s","ended":"%s","cwd":"/tmp","turns":1}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-h1/session.json"
printf '{"harness":"pi","id":"sess-h2","started":"%s","ended":"%s","cwd":"/tmp","turns":1}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-h2/session.json"
printf '{"i":0,"msg":"aa","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-h1/turns.jsonl"
printf '{"i":0,"msg":"bb","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-h2/turns.jsonl"
# Two sessions asked the same question (one through a shell wrapper); a third
# command asked a one-off, and a fourth looped over a shell variable, which is
# not a question yet.
printf '{"turn":0,"ts":"%s","kind":"command","dst":"mem recall \\"flock across processes\\" --days 90"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h1/edges.jsonl"
printf '{"turn":0,"ts":"%s","kind":"command","dst":"cd ~; ~/bin/mem recall \\"flock across processes\\" | head -3"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
printf '{"turn":0,"ts":"%s","kind":"command","dst":"mem recall \\"one-off question\\" --days 5"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
printf '{"turn":0,"ts":"%s","kind":"command","dst":"for q in a b; do mem recall \\"$q\\"; done"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
# A second repeated question that nothing in the curated layer claims.
printf '{"turn":1,"ts":"%s","kind":"command","dst":"mem recall \\"photo backup silently\\" --days 30"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h1/edges.jsonl"
printf '{"turn":1,"ts":"%s","kind":"command","dst":"mem recall \\"photo backup silently\\" --mode hybrid"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
# A bare `mem query 2>&1` asks nothing: the token after the verb is an fd
# redirection, not the question "2>&1".
printf '{"turn":2,"ts":"%s","kind":"command","dst":"mem query 2>&1 | head -5"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
printf '{"turn":3,"ts":"%s","kind":"command","dst":"cd ~ && mem query 2>&1"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
printf '{"turn":4,"ts":"%s","kind":"command","dst":"mem query 2>&1 | sed -n 1,10p"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
# Repeats inside one session are not hot: the first answer is still in that
# session's context, and a benchmark query such as "xyzzy plugh" is not work.
printf '{"turn":5,"ts":"%s","kind":"command","dst":"mem recall \\"xyzzy plugh\\" --days 365"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
printf '{"turn":6,"ts":"%s","kind":"command","dst":"mem recall \\"xyzzy plugh\\" --mode semantic"}\n' \
    "$NOW" >> "$T/raw/sessions/pi/2026/11/sess-h2/edges.jsonl"
# One learning claims the flock question in its slug and heading; nothing
# claims the photo one.
cat > "$T/repo/docs/learnings/2026-01-01-flock-across-processes.md" <<'MD'
# flock across processes

## Symptom

flock is not on macOS, and launchd's minimal PATH hides whatever the shell
found, so a lock that works interactively silently does nothing under a job.

## Cause

The tool is Linux-only; the PATH is the second half of the trap.

## Fix

Lock with `mkdir` instead: it is atomic on every filesystem and needs no PATH.
MD
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index builds and materialises"
grep -q 'mem: hot 2 question(s) from 7 command(s)' "$T/out" \
    && ok "only the repeated questions are hot" || bad "hot line: $(grep 'mem: hot' "$T/out")"
run hot > "$T/out" 2>&1
check_rc 0 $? "hot runs"
grep -Eq 'xyzzy|2>&1' "$T/out" \
    && bad "a redirection or a single-session repeat became hot" \
    || ok "redirections and single-session repeats stay out"
grep -q '2x  (2 session(s))  mem recall "flock across processes"' "$T/out" \
    && ok "it names the count and the question" || bad "hot view: $(cat "$T/out")"
grep -q 'session://pi/sess-h1#turn-0' "$T/out" && ok "and carries the archive anchor" \
    || bad "no anchor: $(cat "$T/out")"
grep -q 'curated: .*2026-01-01-flock-across-processes.md' "$T/out" \
    && ok "a claimed question names the doc that claims it" || bad "no claim: $(cat "$T/out")"
grep -A5 'mem recall "photo backup silently"' "$T/out" | grep -q 'curated: none' \
    && ok "an unclaimed question says so" || bad "not flagged: $(cat "$T/out")"
grep -Eq 'one-off|\$q' "$T/out" && bad "a one-off or a shell variable became hot" \
    || ok "one-offs and shell variables stay out"
run hot --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["stale"] is False, d
rows = {r["query"]: r for r in d["rows"]}
assert set(rows) == {"flock across processes", "photo backup silently"}, rows
flock, photo = rows["flock across processes"], rows["photo backup silently"]
assert flock["n"] == 2 and flock["sessions"] == 2, flock
assert {a["anchor"] for a in flock["answers"]} == {
    "session://pi/sess-h1#turn-0", "session://pi/sess-h2#turn-0"}, flock["answers"]
assert flock["curated"]["doc"].endswith("2026-01-01-flock-across-processes.md"), flock
assert photo["curated"] is None, photo
PY
[ $? -eq 0 ] && ok "--json carries the view and the claim" || bad "json: $(head -5 "$T/out")"
run distill --summary > "$T/out" 2>&1
grep -q "1 repeated question(s) with no curated answer (top: 'photo backup silently', 2x)" \
    "$T/out" && ok "distill names the uncurated repeat" || bad "distill: $(cat "$T/out")"
run distill > "$T/out" 2>&1
grep -q '"photo backup silently"  (2 session(s))' "$T/out" \
    && ok "the detailed list carries it" || bad "detail: $(cat "$T/out")"
grep -q 'flock across processes' "$T/out" && bad "a claimed question was flagged" \
    || ok "a claimed question stays out of the list"
# A new event bumps the archive's revision; the view must say so instead of
# presenting yesterday's anchors as today's.
python3 - "$T/index/archive.db" <<'DB'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("update meta set v = cast(v as integer) + 1 where k = 'rev'")
con.commit()
DB
run hot > "$T/out" 2>&1
grep -q 'stale: the archive changed' "$T/out" && ok "a new event marks the view stale" \
    || bad "not marked stale: $(cat "$T/out")"
run hot --refresh > "$T/out" 2>&1
grep -q 'stale:' "$T/out" && bad "refresh left it stale" \
    || ok "--refresh makes it current again"

printf '\n== recall: the archive requires every word when there is no index ==\n'
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-c" "$T/raw/messages/aa" \
    "$T/raw/messages/bb" "$T/raw/messages/cc"
# message_path() shards on the first two characters of the digest, so the files
# have to live at messages/<aa>/<aa>.json — a flat messages/a.json is invisible.
printf '{"role":"user","content":[{"type":"text","text":"the flock syscall lives in fcntl"}]}' \
    > "$T/raw/messages/aa/aa.json"
printf '{"role":"user","content":[{"type":"text","text":"flock is missing on darwin"}]}' \
    > "$T/raw/messages/bb/bb.json"
printf '{"role":"user","content":[{"type":"text","text":"fcntl has a lockf equivalent"}]}' \
    > "$T/raw/messages/cc/cc.json"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"i":0,"msg":"aa","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-c/turns.jsonl"
printf '{"i":1,"msg":"bb","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-c/turns.jsonl"
printf '{"i":2,"msg":"cc","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-c/turns.jsonl"
run recall "flock fcntl" --days 365 --source archive --json > "$T/out" 2>&1
check_rc 0 $? "archive recall runs without an index"
[ "$(json_len)" = 1 ] && ok "the rg fallback still requires every word" \
    || bad "expected 1: $(cat "$T/out")"
grep -q 'lives in fcntl' "$T/out" && ok "and it is the right message" || bad "wrong hit"

printf '\n== recall: with the index, a partial match ranks ==\n'
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-c" "$T/raw/messages/aa" \
    "$T/raw/messages/bb" "$T/raw/messages/cc"
printf '{"role":"user","content":[{"type":"text","text":"the flock syscall lives in fcntl"}]}' \
    > "$T/raw/messages/aa/aa.json"
printf '{"role":"user","content":[{"type":"text","text":"flock is missing on darwin"}]}' \
    > "$T/raw/messages/bb/bb.json"
printf '{"role":"user","content":[{"type":"text","text":"fcntl has a lockf equivalent"}]}' \
    > "$T/raw/messages/cc/cc.json"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-c","started":"%s","ended":"%s","cwd":"/tmp","turns":3}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-c/session.json"
printf '{"i":0,"msg":"aa","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-c/turns.jsonl"
printf '{"i":1,"msg":"bb","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-c/turns.jsonl"
printf '{"i":2,"msg":"cc","role":"user","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-c/turns.jsonl"
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index builds the archive view"
grep -q 'archive.db 1 session(s), 3 turn(s)' "$T/out" && ok "reports what it indexed" \
    || bad "wrong summary: $(cat "$T/out")"
[ -f "$T/index/archive.db" ] && ok "archive.db exists next to the vectors" || bad "no archive.db"
run recall "flock fcntl" --days 365 --source archive --json > "$T/out" 2>&1
check_rc 0 $? "ranked archive recall runs"
# Two, not three: recall caps a session at two hits, and this fixture is one
# session. What matters is that the partial matches came back at all.
[ "$(json_len)" = 2 ] && ok "a partial match still comes back" || bad "expected 2: $(cat "$T/out")"
python3 - "$T/out" <<'PY' && ok "BM25 ranks the message with both words first" || bad "wrong order: $(cat "$T/out")"
import json, sys
hits = json.load(open(sys.argv[1]))
sys.exit(0 if "syscall" in hits[0]["text"] else 1)
PY
python3 - "$T/out" <<'PY' && ok "every hit carries its anchor" || bad "no anchor: $(cat "$T/out")"
import json, sys
hits = json.load(open(sys.argv[1]))
sys.exit(0 if all(h["anchor"].startswith("session://pi/sess-c#turn-") for h in hits) else 1)
PY
run recall fcntl --days 365 --source archive > "$T/out" 2>&1
grep -q 'session://pi/sess-c#turn-0' "$T/out" && ok "the display prints the anchor" || bad "no anchor: $(cat "$T/out")"
# A summary is an index entry, not an answer: it must lead its own session even
# though 61k short turns outrank 1k long summaries on BM25.
mkdir -p "$T/mem/summaries/pi"
printf -- '---\nharness: pi\nsession: sess-c\nsource_digest: abc\ndeclined: false\n---\n\nThe episode: flock was missing, so the fix was fcntl.\n' \
    > "$T/mem/summaries/pi/sess-c.md"
run_sem index > "$T/out" 2>&1
grep -q '1 summary(ies)' "$T/out" && ok "the summary is indexed" || bad "summary not indexed: $(cat "$T/out")"
run recall flock --days 365 --source archive --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "the summary leads the hits" || bad "summary not first: $(cat "$T/out")"
import json, sys
hits = json.load(open(sys.argv[1]))
sys.exit(0 if hits and hits[0]["role"] == "summary" else 1)
PY

printf '\n== prior: the failure trigger ==\n'
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-e" "$T/raw/messages/ee"
cat > "$T/repo/docs/learnings/2026-11-05-terminal-prompts-disabled.md" <<'MD'
# credential prompts are disabled

## Symptom

`git push` over https fails with `fatal: could not read Username for https://github.com: terminal prompts disabled`.

## Cause

git has no tty to prompt on.

## Fix

Use the ssh remote, or set `credential.helper=osxkeychain`.
MD
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-e","started":"%s","ended":"%s","cwd":"/tmp/repo","turns":1}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-e/session.json"
printf '{"role":"assistant","content":[{"type":"tool_call","name":"bash","arguments":{"command":"git push"},"status":"error","output":"fatal: could not read Username for https://github.com: terminal prompts disabled"}]}' \
    > "$T/raw/messages/ee/ee.json"
printf '{"i":0,"msg":"ee","role":"assistant","ts":"%s"}\n' "$NOW" \
    > "$T/raw/sessions/pi/2026/11/sess-e/turns.jsonl"
# The index reads the edges the ingest path derived, so a hand-built session
# carries its own: this is the `error` edge the hint cites.
printf '{"turn":0,"ts":"%s","kind":"error","dst":"fatal: could not read Username for https://github.com: terminal prompts disabled"}\n' \
    "$NOW" > "$T/raw/sessions/pi/2026/11/sess-e/edges.jsonl"
run_sem index > "$T/out" 2>&1
run prior "fatal: could not read Username for https://github.com: terminal prompts disabled" --json > "$T/out" 2>&1
check_rc 0 $? "prior runs"
python3 - "$T/out" <<'PY' && ok "names the curated fix" || bad "no fix: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d["fixes"] and "credential.helper" in (d["fixes"][0].get("fix") or "") else 1)
PY
python3 - "$T/out" <<'PY' && ok "cites the prior session" || bad "no prior session: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d["seen"] and d["seen"][0]["anchor"] == "session://pi/sess-e" else 1)
PY
run prior "fatal: could not read Username for https://github.com: terminal prompts disabled" \
    --session sess-e --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "never cites the session that is asking" || bad "cited itself: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if not d["seen"] else 1)
PY
# Every Python crash carries the same banner, so the banner is not the class:
# two unrelated crashes would otherwise claim "you hit this before".
run prior 'Traceback (most recent call last):
  File "/tmp/x.py", line 3, in <module>
    int("x")
ValueError: invalid literal for int() with base 10: "x"' --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "a traceback is classed by its exception" || bad "wrong class: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d["class"].startswith("ValueError: invalid literal") else 1)
PY
# Rich/IPython colorize the traceback, so the exception line starts with an
# escape rather than its own name.
run prior $'Traceback (most recent call last):\n  \x1b[35mFile\x1b[0m "/tmp/x.py", line 3, in <module>\n\x1b[31mValueError\x1b[0m: colored failure' \
    --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "an ANSI-colored traceback is classed too" || bad "wrong class: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d["class"].startswith("ValueError: colored failure") else 1)
PY
# A class line with no specific word must not borrow a lesson: `permission
# denied` appears in a dozen unrelated entries, and a confidently wrong fix is
# worse than no hint.
run prior "cp: /nix/store/abc: Permission denied" > "$T/out" 2>/dev/null
check_rc 0 $? "a miss is not an error"
[ -s "$T/out" ] && bad "invented a fix for a generic error: $(cat "$T/out")" \
    || ok "prints nothing on a generic failure"
run prior "totally unrelated words here" > "$T/out" 2>/dev/null
[ -s "$T/out" ] && bad "printed on a miss: $(cat "$T/out")" || ok "prints nothing on a miss"
python3 - "$T/state/queries.jsonl" <<'PY' && ok "every lookup is recorded, hit or miss" || bad "no query log: $(cat "$T/state/queries.jsonl" 2>/dev/null)"
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
assert any(r["cmd"] == "prior" and r["hit"] for r in rows), rows
assert any(r["cmd"] == "prior" and not r["hit"] for r in rows), rows
PY

printf '\n== prior: a summary answers when no lesson does ==\n'
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-f" "$T/mem/summaries/pi"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-f","started":"%s","ended":"%s","cwd":"/tmp","turns":1}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-f/session.json"
printf '{"i":0,"msg":"ff","role":"assistant","ts":"%s"}\n' "$NOW" \
    > "$T/raw/sessions/pi/2026/11/sess-f/turns.jsonl"
# No learnings entry names this failure, so the only answer is the session that
# hit it — cited with the section it came from, never dressed as a fix.
cat > "$T/mem/summaries/pi/sess-f.md" <<'MD'
---
source_digest: fixture1
---
## Goal
Build the swig wrapper.

## What failed

- `swig: unrecognized option --no-python` stopped the build until the flag was dropped [turn-4].

## What worked

- `swig -python` alone builds the wrapper.
MD
run_sem index > "$T/out" 2>&1
run prior "swig: unrecognized option --no-python" --json > "$T/out" 2>&1
check_rc 0 $? "prior with a summary runs"
python3 - "$T/out" <<'PY' && ok "cites the session summary" || bad "no summary cited: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
hits = d.get("summaries") or []
sys.exit(0 if hits and hits[0]["anchor"] == "session://pi/sess-f"
         and "unrecognized option --no-python" in hits[0]["text"] else 1)
PY
python3 - "$T/out" <<'PY' && ok "names the section it came from" || bad "wrong section: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if (d.get("summaries") or [{}])[0].get("heading") == "What failed" else 1)
PY
run prior "swig: unrecognized option --no-python" > "$T/out" 2>/dev/null
grep -q "session: What failed" "$T/out" && ok "prints it as a session account" \
    || bad "not a session account: $(cat "$T/out")"
grep -q "^  fix:" "$T/out" && bad "dressed a summary as a fix: $(cat "$T/out")" \
    || ok "never dresses a summary as a fix"
run prior "swig: unrecognized option --no-python" --session sess-f --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "never cites the session that is asking" || bad "cited itself: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if not d.get("summaries") else 1)
PY
# The same line under `What worked` is a technique the session found, not this
# failure: a match outside the failure sections is not a hit.
cat > "$T/mem/summaries/pi/sess-f.md" <<'MD'
---
source_digest: fixture2
---
## What worked

- Dropped `--no-python`: swig builds the wrapper once `swig: unrecognized option` is gone.
MD
run_sem index > "$T/out" 2>&1
run prior "swig: unrecognized option --no-python" --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "ignores a match outside the failure sections" || bad "cited What worked: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if not d.get("summaries") else 1)
PY
# A settled fix wins the slot: the summary is not offered alongside it.
cat > "$T/repo/docs/learnings/2026-11-06-swig-flag.md" <<'MD'
# swig rejects --no-python

## Symptom

`swig: unrecognized option --no-python` stops the build.

## Cause

The flag was removed upstream.

## Fix

Drop `--no-python`; `swig -python` is enough.
MD
run_sem index > "$T/out" 2>&1
run prior "swig: unrecognized option --no-python" --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "a curated fix wins over the summary" || bad "offered both: $(cat "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d.get("fixes") and not d.get("summaries") else 1)
PY

printf '\n== docs: FTS ranks sections, and learn indexes at write time ==\n'
setup
# The query section below reads this session, so keep one in the fixture: every
# section in this file is self-sufficient, and this one is no exception.
mkdir -p "$T/raw/sessions/pi/2026/11/sess-c" "$T/raw/messages/aa" \
    "$T/raw/messages/bb" "$T/raw/messages/cc"
printf '{"role":"user","content":[{"type":"text","text":"the flock syscall lives in fcntl"}]}' \
    > "$T/raw/messages/aa/aa.json"
printf '{"role":"user","content":[{"type":"text","text":"flock is missing on darwin"}]}' \
    > "$T/raw/messages/bb/bb.json"
printf '{"role":"user","content":[{"type":"text","text":"fcntl has a lockf equivalent"}]}' \
    > "$T/raw/messages/cc/cc.json"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-c","started":"%s","ended":"%s","cwd":"/tmp","turns":3}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-c/session.json"
for i in 0 1 2; do
    case $i in 0) m=aa ;; 1) m=bb ;; 2) m=cc ;; esac
    printf '{"i":%d,"msg":"%s","role":"user","ts":"%s"}\n' "$i" "$m" "$NOW" \
        >> "$T/raw/sessions/pi/2026/11/sess-c/turns.jsonl"
done
cat > "$T/repo/docs/learnings/2026-11-01-flock-holds.md" <<'MD'
# flock holds a file across processes

## Symptom

`flock` is missing on darwin, so a script that holds a file across processes
fails to start.

## Fix

Use `fcntl.lockf` from python instead of the `flock` binary.
MD
cat > "$T/repo/docs/learnings/2026-11-02-process-churn.md" <<'MD'
# process churn

## Symptom

A process, another process, and a third process: this file says process a lot,
and never once the lock.
MD
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index builds the docs view"
grep -q 'docs 2 doc(s)' "$T/out" && ok "reports the docs it indexed" \
    || bad "wrong summary: $(cat "$T/out")"
grep -q 'docs/learnings/README.md' <(run query "select id from docs" 2>&1) \
    && bad "README indexed as a lesson" || ok "skips the README index"
run recall "flock holds file across processes" --days 365 --source docs --json > "$T/out" 2>&1
check_rc 0 $? "ranked docs recall runs"
python3 - "$T/out" <<'PY' && ok "the doc with every word ranks first" || bad "wrong first hit: $(cat "$T/out")"
import json, sys
hits = json.load(open(sys.argv[1]))
sys.exit(0 if hits and hits[0]["session"] == "2026-11-01-flock-holds" else 1)
PY
python3 - "$T/out" <<'PY' && ok "the hit names its section and the matched passage" || bad "no section: $(cat "$T/out")"
import json, sys
hit = json.load(open(sys.argv[1]))[0]
sys.exit(0 if hit["text"].split(":")[0] in ("Symptom", "Fix") and "«" in hit["text"] else 1)
PY
python3 - "$T/out" <<'PY' && ok "and carries the file to open" || bad "no locator: $(cat "$T/out")"
import json, sys
hit = json.load(open(sys.argv[1]))[0]
sys.exit(0 if hit["doc"].endswith("2026-11-01-flock-holds.md") else 1)
PY
run recall "flock holds file across processes" --days 365 --source docs > "$T/out" 2>&1
grep -q '2026-11-01-flock-holds.md' "$T/out" && ok "the display prints the path" \
    || bad "no path: $(cat "$T/out")"
# The capture path and the indexer must agree on the id, or one lesson becomes
# two rows at the next nightly.
run learn fresh-lesson --repo "$T/repo" --title "fresh lesson about widgets" \
    --symptom "the widget crashed" --cause "no guard" --fix "add the guard" > /dev/null
run recall "widget crashed" --source docs --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "learn indexes the entry it just wrote" || bad "not findable: $(cat "$T/out")"
import json, sys
hits = json.load(open(sys.argv[1]))
sys.exit(0 if hits and hits[0]["session"].endswith("-fresh-lesson") else 1)
PY
run_sem index > "$T/out" 2>&1
grep -q '0 doc(s), 0 section(s), 3 unchanged' "$T/out" \
    && ok "the next index finds nothing new" || bad "id mismatch: $(cat "$T/out")"
run query "select count(*) from docs" > "$T/out" 2>&1
grep -qx '3' "$T/out" && ok "one row per lesson" || bad "wrong count: $(cat "$T/out")"
# Doctor: a doc on disk that the index has not seen is a silent miss.
printf '# unindexed\n\n## Symptom\n\nnobody has indexed this one yet\n' \
    > "$T/repo/docs/learnings/2026-11-03-unindexed.md"
run doctor > "$T/out" 2>&1
grep -q 'docs index behind: 3 of 4' "$T/out" && ok "doctor reports docs behind the disk" \
    || bad "no warning: $(grep docs "$T/out")"
# A section longer than one FTS row is split, not truncated: a naive cap lost 12%
# of this corpus, and always the tail of the long plan sections.
python3 - "$T/repo/docs/learnings/2026-11-04-long-tail.md" <<'PY'
import sys
body = "\n\n".join(f"paragraph {i}: " + "filler words that carry no signal. " * 12
                   for i in range(30))
open(sys.argv[1], "w").write(
    f"# long section\n\n## Notes\n\n{body}\n\nlast words: zanzibartail.\n")
PY
run_sem index > "$T/out" 2>&1
run recall "zanzibartail" --days 365 --source docs --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "the tail of a long section is indexed" || bad "tail lost: $(cat "$T/out")"
import json, sys
hits = json.load(open(sys.argv[1]))
sys.exit(0 if hits and hits[0]["session"] == "2026-11-04-long-tail" else 1)
PY
MEMORY_RAW="$T/raw" MEM_INDEX_DIR="$T/index2" MEM_DOCS="$T/repo/docs/learnings" \
    MEM_EMBED_KEY_FILE="$T/absent-secret" "$MEM" recall "flock holds" --days 365 --source docs --json \
    > "$T/out" 2>&1
check_rc 0 $? "docs recall without an index still runs"
grep -q 'flock-holds' "$T/out" && ok "the rg fallback still answers" || bad "fallback lost it: $(cat "$T/out")"

printf '\n== index: one doc id across the applied copy and the edit checkout ==\n'
mkdir -p "$T/built/docs/learnings" "$T/edit/docs/learnings"
printf '# Alpha\n\n## Body\n\nbuilt copy one, padded past the minimum unit length so the indexer keeps it.\n' > "$T/built/docs/learnings/x.md"
printf '# Alpha\n\n## Body\n\nedit copy two, padded past the minimum unit length so the indexer keeps it.\n' > "$T/edit/docs/learnings/x.md"
touch -t 202601010000 "$T/built/docs/learnings/x.md"
touch -t 202601020000 "$T/edit/docs/learnings/x.md"
MEM_INDEX_DIR="$T/index-docs" python3 - "$MEM" "$T" <<'PY' && ok "one row per doc id, newer copy wins" \
    || bad "two-copy index resolution broken"
import importlib.machinery, importlib.util, pathlib, sys
loader = importlib.machinery.SourceFileLoader("mem", sys.argv[1])
spec = importlib.util.spec_from_loader("mem", loader)
mem = importlib.util.module_from_spec(spec); loader.exec_module(mem)
t = pathlib.Path(sys.argv[2])
roots = [("learnings", t / "built" / "docs" / "learnings"),
         ("learnings", t / "edit" / "docs" / "learnings")]
con = mem.open_archive(create=True)
mem.index_docs(con, roots=roots)
rows = con.execute("select id, rel from docs").fetchall()
text = con.execute("select text from doc_sections where doc = 'learnings/x.md'").fetchall()
units = {u["key"]: u["text"] for u in mem.index_units(roots=roots) if u["kind"] == "doc"}
ok = (len(rows) == 1 and "edit" in rows[0][1]
      and any("edit copy two" in r[0] for r in text)
      and "edit copy two" in units.get("doc:learnings/x.md", ""))
sys.exit(0 if ok else 1)
PY
MEM_INDEX_DIR="$T/index-docs" python3 - "$MEM" "$T" <<'PY' && ok "a checkout-only doc survives the sweep" \
    || bad "the sweep deleted the edit checkout's doc"
import importlib.machinery, importlib.util, pathlib, sys
loader = importlib.machinery.SourceFileLoader("mem", sys.argv[1])
spec = importlib.util.spec_from_loader("mem", loader)
mem = importlib.util.module_from_spec(spec); loader.exec_module(mem)
t = pathlib.Path(sys.argv[2])
con = mem.open_archive(create=True)
mem.index_docs(con, roots=[("learnings", t / "edit" / "docs" / "learnings")])
con.execute("insert into docs (id, label, name, slug, dated, rel, digest, sections) "
            "values ('learnings/gone.md', 'learnings', 'gone.md', 'gone', '2026-01-01', "
            "'x', 'd', 0)")
mem.index_docs(con, roots=[("learnings", t / "built" / "docs" / "learnings"),
                           ("learnings", t / "edit" / "docs" / "learnings")])
ids = {r[0] for r in con.execute("select id from docs")}
sys.exit(0 if "learnings/x.md" in ids and "learnings/gone.md" not in ids else 1)
PY

printf '\n== index: a doc vector follows the docs sweep ==\n'
orphan="$T/repo/docs/learnings/2026-11-05-orphan-vector.md"
printf '# Orphan\n\n## Body\n\n%s\n' "$(printf 'orphan vector body %.0s' 1 2 3 4)" > "$orphan"
run_sem index > "$T/out" 2>&1
python3 - "$T/index/semantic.db" <<'PY' && ok "the doc vector is written" || bad "doc vector missing"
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
sys.exit(0 if c.execute("select count(*) from vec where key like 'doc:%orphan-vector%'").fetchone()[0] == 1 else 1)
PY
rm -f "$orphan"
run_sem index > "$T/out" 2>&1
python3 - "$T/index/semantic.db" <<'PY' && ok "and swept with the doc" || bad "orphan vector survived"
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
sys.exit(0 if c.execute("select count(*) from vec where key like 'doc:%orphan-vector%'").fetchone()[0] == 0 else 1)
PY

printf '\n== query: read-only SQL over the archive index ==\n'
run query "select count(*) as n from turns" > "$T/out" 2>&1
check_rc 0 $? "query runs"
grep -qx '3' "$T/out" && ok "returns the row count" || bad "wrong count: $(cat "$T/out")"
run query "select text from turns where i = 2" > "$T/out" 2>&1
grep -q 'lockf' "$T/out" && ok "selects a turn's text" || bad "no text: $(cat "$T/out")"
run query "select 1" --json > "$T/out" 2>&1
grep -q '"1": 1' "$T/out" && ok "--json emits records" || bad "not json: $(cat "$T/out")"
run query "delete from turns" > "$T/out" 2>&1
check_rc 2 $? "refuses a write"
run query "select 1; select 2" > "$T/out" 2>&1
check_rc 2 $? "refuses two statements"
run query "select 'delete' as word" > "$T/out" 2>&1
check_rc 0 $? "a keyword inside a literal is not a write"
run query "select 1" --limit 0 > "$T/out" 2>&1
check_rc 0 $? "--limit 0 runs"
run query > "$T/out" 2>&1
check_rc 0 $? "no SQL prints the schema"
grep -q 'edges(harness' "$T/out" && ok "the schema names the tables" || bad "no schema: $(cat "$T/out")"
MEMORY_RAW="$T/nothing" MEM_INDEX_DIR="$T/index2" "$MEM" query "select 1" > "$T/out" 2>&1
check_rc 2 $? "a missing index is an error, not a crash"
grep -q 'mem index' "$T/out" && ok "and it says how to build one" || bad "no hint: $(cat "$T/out")"

printf '\n== query: tool and status columns ==\n'
# The verdict lives on the tool result, not the call: pi and omp record
# is_error there, opencode records a part status. A "which tool failed" query
# needs both facts as columns, or it is a text guess.
setup
mkdir -p "$T/raw/messages/t1" "$T/raw/messages/t2" "$T/raw/messages/t3" \
    "$T/raw/sessions/pi/2026/11/sess-t"
printf '{"role":"tool","tool_name":"bash","is_error":true,"content":[{"type":"text","text":"make failed: linker command failed"}]}' \
    > "$T/raw/messages/t1/t1.json"
printf '{"role":"tool","tool_name":"read","content":[{"type":"text","text":"file body"}]}' \
    > "$T/raw/messages/t2/t2.json"
printf '{"role":"assistant","content":[{"type":"tool_call","name":"bash","status":"completed","arguments":{"command":"ls"}},{"type":"tool_call","name":"edit","arguments":{"path":"/tmp/x"}}]}' \
    > "$T/raw/messages/t3/t3.json"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-t","started":"%s","ended":"%s","cwd":"/tmp","turns":3}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-t/session.json"
printf '{"i":0,"msg":"t1","role":"tool","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-t/turns.jsonl"
printf '{"i":1,"msg":"t2","role":"tool","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-t/turns.jsonl"
printf '{"i":2,"msg":"t3","role":"assistant","model":"m1","ts":"%s"}\n' "$NOW" \
    >> "$T/raw/sessions/pi/2026/11/sess-t/turns.jsonl"
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index builds the tool turns"
run query "select tool || ':' || status from turns where session='sess-t' order by i" \
    > "$T/out" 2>&1
grep -qx 'bash:error' "$T/out" && ok "a failed result is tool=+status=error" \
    || bad "no error row: $(cat "$T/out")"
grep -qx 'read:ok' "$T/out" && ok "a clean result is status=ok" || bad "no ok row: $(cat "$T/out")"
grep -qx 'bash,edit:' "$T/out" && ok "an assistant row names the calls it made" \
    || bad "no call row: $(cat "$T/out")"
[ "$(run query "select count(*) c from turns where tool='bash' and status='error'" | tail -1)" = 1 ] \
    && ok "the failing-tool query is one row" \
    || bad "wrong count: $(run query "select count(*) from turns where tool='bash' and status='error'")"
[ "$(run query "select model from turns where session='sess-t' and i=2" | tail -1)" = m1 ] \
    && ok "and the model is a column" || bad "no model: $(cat "$T/out")"

printf '\n== edges: re-extraction classes a traceback ==\n'
# Edges are derived from the messages, so a better extractor must be able to
# repair the log without re-ingesting it — and the archive must follow even
# though not one turn changed.
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-x" "$T/raw/messages/e1"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-x","started":"%s","ended":"%s","cwd":"/tmp","turns":1}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/pi/2026/11/sess-x/session.json"
printf '{"i":0,"msg":"e1","role":"tool","ts":"%s"}\n' "$NOW" \
    > "$T/raw/sessions/pi/2026/11/sess-x/turns.jsonl"
cat > "$T/raw/messages/e1/e1.json" <<'JSON'
{"role":"tool","content":[{"type":"text","text":"Traceback (most recent call last):\n  File \"/tmp/x.py\", line 3, in <module>\n    int(\"x\")\nValueError: invalid literal for int() with base 10: 'x'"}]}
JSON
# What the old extractor wrote: the banner every traceback carries.
printf '{"dst":"Traceback (most recent call last):","kind":"error","ts":"%s","turn":0}\n' \
    "$NOW" > "$T/raw/sessions/pi/2026/11/sess-x/edges.jsonl"
run_sem index > "$T/out" 2>&1
run query "select dst from edges where kind='error'" > "$T/out" 2>&1
grep -q 'Traceback (most recent call last):' "$T/out" && ok "the archive starts from the old edge" \
    || bad "fixture not indexed: $(cat "$T/out")"
run reextract-edges --dry-run > "$T/out" 2>&1
check_rc 0 $? "reextract-edges --dry-run runs"
grep -q '1 session(s), 1 rewritten' "$T/out" && ok "reports the rewrite" || bad "wrong dry run: $(cat "$T/out")"
grep -q 'Traceback' "$T/raw/sessions/pi/2026/11/sess-x/edges.jsonl" && ok "dry run writes nothing" \
    || bad "dry run rewrote the file"
run reextract-edges > "$T/out" 2>&1
check_rc 0 $? "reextract-edges runs"
python3 - "$T/raw/sessions/pi/2026/11/sess-x/edges.jsonl" <<'PY' && ok "the banner becomes the exception" \
    || bad "wrong edge: $(cat "$T/raw/sessions/pi/2026/11/sess-x/edges.jsonl")"
import json, sys
edges = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
sys.exit(0 if any(e["dst"].startswith("ValueError: invalid literal") for e in edges) else 1)
PY
run query "select dst from edges where kind='error'" > "$T/out" 2>&1
grep -q 'ValueError: invalid literal' "$T/out" && ok "the archive follows, though no turn changed" \
    || bad "stale archive: $(cat "$T/out")"
run reextract-edges > "$T/out" 2>&1
grep -q '0 rewritten' "$T/out" && ok "a second pass rewrites nothing" || bad "not idempotent: $(cat "$T/out")"

printf '\n== recheck: is the archive being used? ==\n'
# The monthly reading is one row per harness, a total, and the change since the
# previous snapshot — the only evidence that the brief's archive line works.
# A hand-built archive.db keeps every number exact.
recheck_fixture() {
    rm -f "$T/index/archive.db"
    python3 - "$T/index/archive.db" <<'DB'
import pathlib, sqlite3, sys
p = pathlib.Path(sys.argv[1])
p.parent.mkdir(parents=True, exist_ok=True)
con = sqlite3.connect(p)
con.execute("create table sessions (harness text, session text, started text)")
con.execute("create table edges (harness text, session text, i int, kind text, dst text)")
con.executemany("insert into sessions values (?, ?, '2026-12-01')",
                [("pi", "s1"), ("pi", "s2"), ("omp", "s3")])
con.execute("insert into edges values ('pi', 's1', 0, 'command', 'mem query \"select 1\"')")
con.commit()
DB
}
recheck_fixture
run recheck --no-save > "$T/out" 2>&1
check_rc 0 $? "recheck runs"
grep -Eq '^pi +2 +1$' "$T/out" && ok "one row per harness, sessions and used" \
    || bad "wrong row: $(cat "$T/out")"
grep -Eq '^total +3 +1 +33\.3%$' "$T/out" && ok "the total carries the ratio" \
    || bad "wrong total: $(grep total "$T/out")"
grep -q '^searches (last 7d): ' "$T/out" && ok "reports the searches the archive cannot show" \
    || bad "no searches line: $(cat "$T/out")"
grep -q '^baseline recorded ' "$T/out" && ok "a first reading says it is the baseline" \
    || bad "no baseline line: $(tail -1 "$T/out")"
[ ! -f "$T/state/recheck.jsonl" ] && ok "--no-save records nothing" \
    || bad "an ad-hoc look became the baseline"
run recheck > "$T/out" 2>&1
[ "$(wc -l < "$T/state/recheck.jsonl" | tr -d ' ')" = 1 ] && ok "a real run stores one snapshot" \
    || bad "history: $(cat "$T/state/recheck.jsonl")"
run recheck --no-save > "$T/out" 2>&1
grep -q 'since 2026-.*: +0 sessions, +0 used' "$T/out" && ok "the next reading prints the delta" \
    || bad "no delta: $(tail -1 "$T/out")"
python3 - "$T/index/archive.db" <<'DB'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("insert into sessions values ('omp', 's4', '2026-12-02')")
con.execute("insert into edges values ('omp', 's4', 0, 'command', 'mem recall flock')")
con.commit()
DB
run recheck --json --no-save > "$T/out" 2>&1
python3 - "$T/out" <<'PY' && ok "--json compares this reading with the stored one" || bad "json shape: $(head -5 "$T/out")"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["now"]["sessions"] == 4 and d["now"]["used"] == 2, d["now"]
assert d["previous"]["sessions"] == 3 and d["previous"]["used"] == 1, d["previous"]
assert d["now"]["pct"] == 50.0, d["now"]["pct"]
PY
run recheck > "$T/out" 2>&1
grep -q 'since 2026-.*: +1 sessions, +1 used' "$T/out" && ok "a session that used it moves the delta" \
    || bad "wrong delta: $(tail -1 "$T/out")"
MEMORY_RAW="$T/nothing" MEM_INDEX_DIR="$T/nothing" "$MEM" recheck > "$T/out" 2>&1
check_rc 2 $? "a missing index is an error, not a crash"
grep -q 'mem index' "$T/out" && ok "and it says how to build one" || bad "no hint: $(cat "$T/out")"

printf '\n== show: a whole-session anchor is bounded ==\n'
setup
mkdir -p "$T/raw/sessions/pi/2026/11/sess-d" "$T/raw/messages/aa"
printf '{"role":"user","content":[{"type":"text","text":"a turn of the episode"}]}' \
    > "$T/raw/messages/aa/aa.json"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"pi","id":"sess-d","started":"%s","turns":25}\n' "$NOW" \
    > "$T/raw/sessions/pi/2026/11/sess-d/session.json"
for i in $(seq 0 24); do
    printf '{"i":%d,"msg":"aa","role":"user","ts":"%s"}\n' "$i" "$NOW" \
        >> "$T/raw/sessions/pi/2026/11/sess-d/turns.jsonl"
done
# A summary's anchor names the session, not a turn, and sessions run to 500+
# turns — one hop must not be hundreds of KB of context.
run show "session://pi/sess-d" > "$T/out" 2>&1
check_rc 0 $? "show resolves a session anchor"
grep -q '… 5 more turn(s)' "$T/out" && ok "stops at the cap and counts the rest" \
    || bad "no cap: $(tail -2 "$T/out")"
run show "session://pi/sess-d" --all > "$T/out" 2>&1
[ "$(grep -c '^\[' "$T/out")" = 25 ] && ok "--all prints every turn" \
    || bad "wrong count: $(grep -c '^\[' "$T/out")"
run show "session://pi/sess-d#turn-7" > "$T/out" 2>&1
grep -q '^\[7\]' "$T/out" && ok "a turn anchor is exact" || bad "turn not found: $(cat "$T/out")"

printf '\n== recall: pi sessions, filters, and misses ==\n'
setup
mkdir -p "$T/pi/proj"
cat > "$T/pi/proj/sess1.jsonl" <<'JSONL'
{"type":"message","id":"s1","timestamp":"2026-10-23T10:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"the flock syscall lives in fcntl"}]}}
{"type":"message","id":"s1","timestamp":"2026-10-23T10:01:00.000Z","message":{"role":"user","content":"unrelated chatter"}}
JSONL
run recall flock --days 30 > "$T/out" 2>&1
check_rc 0 $? "recall runs"
grep -q 'pi' "$T/out" && grep -qi 'fcntl' "$T/out" && ok "finds the pi hit" || bad "pi hit missing: $(cat "$T/out")"
run recall "flock nonsense-word" --days 30 > "$T/out" 2>&1
grep -q 'nothing in the last' "$T/out" && ok "requires every word (no false hit)" || bad "matched a partial query"
run recall flock --days 0 > "$T/out" 2>&1
grep -q 'nothing in the last' "$T/out" && ok "respects --days" || bad "--days ignored"

printf '\n== recall: the store fallback skips a session the scent index covers ==\n'
setup
mkdir -p "$T/raw/sessions/omp/2026/12/sess-covered" "$T/raw/messages/cc" "$T/omp"
printf '{"role":"user","content":[{"type":"text","text":"the archive copy says something else"}]}' \
    > "$T/raw/messages/cc/cc.json"
NOW="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
printf '{"harness":"omp","id":"sess-covered","started":"%s","ended":"%s","cwd":"/tmp","turns":1}\n' \
    "$NOW" "$NOW" > "$T/raw/sessions/omp/2026/12/sess-covered/session.json"
printf '{"i":0,"msg":"cc","role":"user","ts":"%s"}\n' "$NOW" \
    > "$T/raw/sessions/omp/2026/12/sess-covered/turns.jsonl"
# The same session as the live store sees it, with a word the archive does not
# have. If the fallback re-reads an ingested session, this is the hit it finds.
printf '{"type":"session","id":"sess-covered","timestamp":"%s"}\n' "$NOW" > "$T/omp/2026-12-06T10-00-00_sess-covered.jsonl"
printf '{"type":"message","id":"m1","timestamp":"%s","message":{"role":"user","content":"zanzibarcover only in the live file"}}\n' \
    "$NOW" >> "$T/omp/2026-12-06T10-00-00_sess-covered.jsonl"
run_sem index > "$T/out" 2>&1
check_rc 0 $? "index covers the session"
run recall zanzibarcover --days 365 > "$T/out" 2>&1
grep -q 'nothing in the last' "$T/out" && ok "an ingested session is not re-read" \
    || bad "the fallback read it: $(cat "$T/out")"
printf '{"type":"session","id":"sess-fresh","timestamp":"%s"}\n' "$NOW" > "$T/omp/2026-12-06T11-00-00_sess-fresh.jsonl"
printf '{"type":"message","id":"m2","timestamp":"%s","message":{"role":"user","content":"zanzibarcover lives in a fresh session"}}\n' \
    "$NOW" >> "$T/omp/2026-12-06T11-00-00_sess-fresh.jsonl"
run recall zanzibarcover --days 365 > "$T/out" 2>&1
grep -q 'zanzibarcover' "$T/out" && ok "a session newer than the ingest is still found" \
    || bad "fresh session missed: $(cat "$T/out")"

printf '\n== recall: the output budget is enforced ==\n'
setup
# One hit per session (a session may contribute at most two), so the budget is
# what limits the output here, not the per-session cap.
for n in 1 2 3 4; do
    mkdir -p "$T/pi/p$n"
    printf '{"type":"message","id":"b%d","timestamp":"2026-10-23T10:0%d:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"the budget lesson number %d with enough padding to cost a few tokens"}]}}\n' \
        "$n" "$n" "$n" > "$T/pi/p$n/budget.jsonl"
done
run recall budget --days 30 --tokens 0 --source pi > "$T/out" 2>&1
check_rc 0 $? "recall --tokens 0 runs"
[ "$(grep -c 'budget lesson' "$T/out")" -eq 4 ] && ok "--tokens 0 shows every hit" \
    || bad "expected 4 hits, got $(grep -c 'budget lesson' "$T/out")"
run recall budget --days 30 --tokens 1 --source pi > "$T/out" 2>&1
check_rc 0 $? "recall --tokens 1 runs"
grep -q 'over the 1-token budget' "$T/out" && ok "says what the budget dropped" \
    || bad "no truncation note: $(cat "$T/out")"
[ "$(grep -c 'budget lesson' "$T/out")" -lt 4 ] && ok "drops hits over budget" || bad "budget ignored"

printf '\n== recall: opencode and hermes SQLite fixtures ==\n'
setup
python3 - "$T" <<'PY'
import sqlite3, sys, pathlib
t = pathlib.Path(sys.argv[1])
oc = sqlite3.connect(t / "oc.db")
oc.executescript("""
CREATE TABLE session (id text primary key, title text);
CREATE TABLE part (id text primary key, message_id text, session_id text, time_created integer, data text);
""")
oc.execute("insert into session values ('ses1','Upgrading opencode v2')")
oc.execute("insert into part values ('p1','m1','ses1',?,?)",
           (int(__import__('time').time() * 1000), '{"type":"text","text":"pinned the V2 CLI from npm"}'))
oc.commit()
he = sqlite3.connect(t / "he.db")
he.executescript("""
CREATE TABLE sessions (id text primary key, title text);
CREATE TABLE messages (session_id text, timestamp real, role text, content text);
""")
he.execute("insert into sessions values ('h1','Hermes deep infra work')")
he.execute("insert into messages values ('h1',?, 'tool', 'exit code 1 from nix build')",
           (__import__('time').time(),))
he.commit()
PY
MEMORY_DIR="$T/mem" MEM_PI_SESSIONS="$T/pi" MEM_OPENCODE_DB="$T/oc.db" MEM_HERMES_DB="$T/he.db" \
    "$MEM" recall "npm" --days 30 --source opencode > "$T/out" 2>&1
grep -q 'opencode' "$T/out" && grep -q 'V2 CLI from npm' "$T/out" && ok "finds the opencode hit" \
    || bad "opencode hit missing: $(cat "$T/out")"
MEMORY_DIR="$T/mem" MEM_PI_SESSIONS="$T/pi" MEM_OPENCODE_DB="$T/oc.db" MEM_HERMES_DB="$T/he.db" \
    "$MEM" recall "exit code" --days 30 --source hermes > "$T/out" 2>&1
grep -q 'hermes' "$T/out" && grep -q 'Hermes deep infra work' "$T/out" && ok "finds the hermes hit with its session title" \
    || bad "hermes hit missing: $(cat "$T/out")"

printf '\n== recall: a missing database is not an error ==\n'
setup
run recall anything --days 30 --source hermes > "$T/out" 2>&1
check_rc 0 $? "degrades quietly"
grep -q 'nothing in the last' "$T/out" && ok "reports no hits" || bad "wrong output: $(cat "$T/out")"

printf '\n== concurrency: parallel appends do not corrupt the inbox ==\n'
setup
for i in $(seq 1 12); do
    run inbox add bash "parallel line $i" > /dev/null 2>&1 &
done
wait
n="$(grep -c '^- \[' "$T/mem/inbox.md" 2> /dev/null || echo 0)"
[ "$n" -eq 12 ] && ok "all 12 lines landed" || bad "expected 12 lines, got $n"
# Every candidate line must be whole and carry its own text: a torn write shows
# up as a line that starts like a candidate but is missing its tail, or as a
# fragment that starts mid-line. Only candidate lines are checked — the header
# is prose.
torn="$(grep '^- \[' "$T/mem/inbox.md" | grep -cvE '^- \[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}\] bash — parallel line [0-9]+$' || true)"
[ "$torn" -eq 0 ] && ok "no torn candidate lines" || bad "$torn torn candidate line(s)"
for i in $(seq 1 12); do
    c="$(grep -c "parallel line $i\$" "$T/mem/inbox.md" 2> /dev/null || true)"
    c="${c:-0}"
    [ "$c" -eq 1 ] || { bad "line $i appears $c time(s)"; break; }
done
[ "$(grep -c 'parallel line' "$T/mem/inbox.md")" -eq 12 ] && ok "each of the 12 texts appears exactly once" \
    || bad "duplicate or missing texts"

printf '\n== learn --evidence, why, backfill-evidence: provenance ==\n'
setup
# A one-message archive: the digest is a filename stem, and the turns file is what
# resolves an anchor back to a turn number. Built after every setup(), which wipes
# the throwaway tree.
digest="ab$(printf 'c%.0s' $(seq 1 62))"
raw_fixture() {
    mkdir -p "$T/raw/messages/${digest:0:2}" "$T/raw/sessions/opencode/2026/10/ses_test"
    printf '{"content": [{"type": "text", "text": "flock: command not found"}], "role": "tool", "v": 1}\n' \
        > "$T/raw/messages/${digest:0:2}/$digest.json"
    printf '{"i": 4, "msg": "%s", "role": "tool", "ts": "%s", "hash": "h", "prev": "", "seq": 1}\n' \
        "$digest" "$(date +%Y-%m-%dT%H:%M:%S)" \
        > "$T/raw/sessions/opencode/2026/10/ses_test/turns.jsonl"
    printf '{"id": "ses_test", "harness": "opencode", "started": "%s"}\n' \
        "$(date +%Y-%m-%dT%H:%M:%S)" \
        > "$T/raw/sessions/opencode/2026/10/ses_test/session.json"
}
raw_fixture
runp() {
    MEMORY_DIR="$T/mem" MEMORY_RAW="$T/raw" MEM_DOCS="$T/repo/docs/learnings" \
        MEM_PI_SESSIONS="$T/pi" MEM_OPENCODE_DB="$T/absent.db" MEM_HERMES_DB="$T/absent.db" \
        "$MEM" "$@"
}
runp learn flock-gap --repo "$T/repo" --title "flock is not on macOS" \
    --symptom 'command -v flock exits 1' --cause "BSD has no flock(1)" \
    --fix "use fcntl.flock" --evidence "session://opencode/ses_test#turn-4" > "$T/out" 2>&1
check_rc 0 $? "learn accepts --evidence"
f="$(ls "$T/repo"/docs/learnings/*-flock-gap.md 2> /dev/null)"
grep -q '^## Evidence' "$f" 2> /dev/null && ok "writes an Evidence section" || bad "no Evidence section"
grep -qF 'session://opencode/ses_test#turn-4' "$f" 2> /dev/null \
    && ok "the anchor survives intact" || bad "anchor missing or mangled"

runp why flock-gap > "$T/out" 2>&1
check_rc 0 $? "why <slug> succeeds"
grep -q 'flock is not on macOS' "$T/out" && ok "why prints the entry" || bad "entry not printed"
grep -q '^  evidence:' "$T/out" && ok "why lists the anchors" || bad "no evidence list"
grep -q 'command not found' "$T/out" && ok "why previews the cited turn" || bad "no preview"
runp why session://opencode/ses_test#turn-4 > "$T/out" 2>&1
check_rc 0 $? "why <anchor> succeeds"
grep -q 'flock: command not found' "$T/out" && ok "resolves the anchor to its turn" || bad "turn not shown"
grep -q 'cited by:' "$T/out" && ok "says who cites it" || bad "no citation line"
grep -qF 'docs/learnings/' "$T/out" && ok "names the citing file" || bad "citing file not named"
runp why no-such-entry > "$T/out" 2>&1
check_rc 1 $? "why refuses an unknown slug"
grep -q 'no learning matching' "$T/out" && ok "says what it looked for" || bad "unhelpful failure"

# Backfill runs against an entry written without evidence, so the positive case
# is the command's own path rather than the write-time one.
setup
raw_fixture
runp learn flock-gap2 --repo "$T/repo" --title "flock is not on macOS" \
    --symptom "$(printf 'Running a lock:\n\n```\nflock: command not found\n```')" \
    --cause c --fix f > /dev/null 2>&1
f="$(ls "$T/repo"/docs/learnings/*-flock-gap2.md 2> /dev/null)"
runp backfill-evidence --dry-run > "$T/out" 2>&1
check_rc 0 $? "backfill --dry-run succeeds"
grep -q 'would write evidence for 1' "$T/out" && ok "counts the entry it would fix" || bad "wrong count: $(cat "$T/out")"
grep -q '^## Evidence' "$f" && bad "dry run wrote to the file" || ok "dry run leaves the file alone"
runp backfill-evidence > "$T/out" 2>&1
grep -q '^## Evidence' "$f" && ok "backfill writes the section" || bad "no Evidence section"
grep -qF 'session://opencode/ses_test#turn-4' "$f" && ok "cites the turn holding the phrase" || bad "wrong anchor"
grep -q 'flock: command not found' "$f" && ok "quotes the matching line" || bad "no quote"
runp backfill-evidence > "$T/out" 2>&1
grep -q 'already had it' "$T/out" && ok "re-running does not duplicate the section" || bad "no skip count"

printf '\n== doctor freshness: a no-op ingest is not a stale archive ==\n'
# The archive's own `updated` stamp only moves when a session CHANGES, so a
# harness nobody used for a few days looked stale while the nightly job was
# healthy (2026-11-20: opencode "4d" against "522 unchanged" every night).
# Freshness must follow the run stamp, which lives outside the archive repo.
mkdir -p "$T/raw/state" "$T/state" "$T/wired"
printf '{"v":1,"updated":"2020-01-01T00:00:00","sessions":{}}\n' > "$T/raw/state/opencode.json"
printf '{"opencode":{"ran":"%s","processed":0,"skipped":522}}\n' \
    "$(date +%Y-%m-%dT%H:%M:%S)" > "$T/state/ingest-runs.json"
MEMORY_RAW="$T/raw" MEM_DOCTOR_AGENTS="$T/absent.md" MEM_DOCTOR_SKILLS="$T/skills" \
    MEM_DOCTOR_WIRED="$T/wired" "$MEM" doctor > "$T/out" 2>&1
check_rc 0 $? "clean fixture passes (a fresh run is not a failure)"
grep -qE '^  ok +opencode: last run' "$T/out" \
    && ok "a recent run is fresh even with an old archive stamp" \
    || bad "run stamp ignored: $(grep opencode "$T/out")"
grep -q 'last change 2020-01-01' "$T/out" \
    && ok "still reports when the archive last changed" \
    || bad "change stamp lost: $(grep opencode "$T/out")"
# And the reverse: a stale run must still warn, so a broken importer is visible.
printf '{"opencode":{"ran":"2020-01-01T00:00:00","processed":0,"skipped":0}}\n' \
    > "$T/state/ingest-runs.json"
MEMORY_RAW="$T/raw" MEM_DOCTOR_AGENTS="$T/absent.md" MEM_DOCTOR_SKILLS="$T/skills" \
    MEM_DOCTOR_WIRED="$T/wired" "$MEM" doctor > "$T/out" 2>&1
grep -qE '^  warn +opencode: last run' "$T/out" \
    && ok "a stale run still warns" \
    || bad "stale run not flagged: $(grep opencode "$T/out")"

# The brief is injected into every session, so its size belongs in the budget
# audit — reported, not counted, because it depends on the repo you are in.
grep -q 'session brief' "$T/out" && ok "doctor reports the brief size" \
    || bad "brief missing from the budget audit"

printf '\n== distill: the nightly audit and the one-line summary ==\n'
setup
NOW_D="$(date +%Y-%m-%d)"
OLD_D="$(python3 -c 'import datetime;print((datetime.date.today()-datetime.timedelta(days=45)).isoformat())')"
printf -- '- [%s 10:00] bash — never run the rebuild yourself; it needs touchid — ~/x — s1\n' "$NOW_D" > "$T/mem/inbox.md"
printf -- '- [%s 10:00] bash — always run the rebuild yourself, it is safe — ~/x — s2\n' "$OLD_D" >> "$T/mem/inbox.md"
printf '# Rules\n\n- Never run the rebuild yourself; it needs touchid.\n' > "$T/rules.md"

MEM_RULES="$T/rules.md" run distill --summary > "$T/out" 2>&1
check_rc 0 $? "distill --summary runs"
grep -q '2 candidate(s), oldest 45d' "$T/out" \
    && ok "summary counts the candidates and their age" || bad "summary: $(cat "$T/out")"
grep -q '1 stale' "$T/out" && ok "and flags the stale one" || bad "no stale count: $(cat "$T/out")"
grep -q '1 contradicting' "$T/out" && ok "and the contradiction" || bad "no clash count: $(cat "$T/out")"
[ "$(wc -l < "$T/out")" -eq 1 ] && ok "one line, not a report" || bad "summary is $(wc -l < "$T/out") lines"

# The brief carries the same counts, so a session sees what to read first.
MEM_RULES="$T/rules.md" run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q '2 candidate(s), oldest 45d; 1 contradicting' "$T/out" \
    && ok "the brief carries the audit" || bad "brief inbox line: $(grep inbox "$T/out")"
MEM_RULES="$T/rules.md" run brief --cwd "$T/repo" --json > "$T/out" 2>&1
python3 - "$T/out" <<'JSON'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["distill"]["count"] == 2, d["distill"]
assert d["distill"]["contradicting"] == 1, d["distill"]
assert d["distill"]["stale"] == 1, d["distill"]
JSON
[ $? -eq 0 ] && ok "--json exposes the counts for the badge" || bad "json distill: $(head -3 "$T/out")"

# An empty inbox is a zero, not a crash: the nightly report always has a line.
: > "$T/mem/inbox.md"
run distill --summary > "$T/out" 2>&1
grep -q '0 candidate(s)' "$T/out" && ok "an empty inbox summarises as zero" || bad "empty: $(cat "$T/out")"

# The night job audits and reports; it never promotes anything itself.
printf -- '- [%s 10:00] input — "no, use config push" — ~/x — s3\n' "$NOW_D" > "$T/mem/inbox.md"
run nightly --dry-run --no-ingest --no-index --no-summarize > "$T/out" 2>&1
grep -q '^## distill — ok' "$T/out" && ok "nightly runs the audit" || bad "no distill stage: $(head -20 "$T/out")"
grep -q '1 candidate(s)' "$T/out" && ok "and reports its counts" || bad "counts missing from the report"
[ "$(grep -c '^- \[' "$T/mem/inbox.md")" -eq 1 ] \
    && ok "and leaves the inbox alone" || bad "nightly edited the inbox"
run nightly --dry-run --no-ingest --no-index --no-summarize --no-distill > "$T/out" 2>&1
grep -q '^## distill' "$T/out" && bad "--no-distill still ran it" || ok "--no-distill skips the audit"

printf '\n== summarize: a transient 429 is retried, not fatal ==\n'
# Deep Infra rate-limits a burst of summary requests with a 429 that succeeds
# seconds later. Before the retry, one of those ended the whole stage: the
# 2026-11-26 night job recorded `summarize — exit 1` while the calls that came
# after it in the batch never ran. The fixture serves two 429s then a summary,
# so a run that gives up on the first is caught here.
setup
SRV="$T/srv.py"
cat > "$SRV" <<'SRV'
import http.server, json, pathlib, sys
fails = int(sys.argv[2])
hits = {"n": 0}
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length") or 0))
        hits["n"] += 1
        if hits["n"] <= fails:
            self.send_response(429)
            self.send_header("retry-after", "0")
            self.send_header("content-length", "0")
            self.end_headers()
            return
        body = json.dumps({"choices": [{"message": {"content": "## Goal\n[turn-0] fixture"}}],
                           "usage": {"prompt_tokens": 10, "completion_tokens": 5}}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
pathlib.Path(sys.argv[1]).write_text(str(srv.server_address[1]))
srv.serve_forever()
SRV
serve() { # serve <failures> — start the fake endpoint; sets $URL, stops with stop_server
    rm -f "$T/port" "$T/srv.pid"
    # Both redirections matter: a backgrounded server that inherits stdout keeps
    # the caller's `$(...)` open forever, and the pid must outlive a subshell.
    python3 "$SRV" "$T/port" "$1" > "$T/srv.log" 2>&1 &
    echo $! > "$T/srv.pid"
    # 10s, not 2s: HTTPServer.server_bind does a reverse lookup that can stall
    # on a cold CI runner, and a slow start must not look like a refused port.
    for _ in $(seq 100); do [ -s "$T/port" ] && break; sleep 0.1; done
    if [ ! -s "$T/port" ]; then
        printf 'serve: fixture server did not start: %s\n' "$(cat "$T/srv.log" 2>/dev/null)" >&2
        URL="http://127.0.0.1:1/v1/chat/completions"
        return
    fi
    URL="http://127.0.0.1:$(cat "$T/port")/v1/chat/completions"
}
stop_server() {
    kill "$(cat "$T/srv.pid")" 2> /dev/null
    wait "$(cat "$T/srv.pid")" 2> /dev/null
}
fixture_session() { # one 2-turn session, old enough that min-age-hours lets it through
    d="$T/raw/sessions/pi/2026/11/s1"
    mkdir -p "$d" "$T/raw/messages"
    printf '{"harness":"pi","id":"s1","turns":2}\n' > "$d/session.json"
    : > "$d/turns.jsonl"
    for pair in "0:user" "1:assistant"; do
        i="${pair%%:*}"; role="${pair##*:}"
        digest="$(printf '%s' "$i" | python3 -c 'import sys,hashlib;print(hashlib.sha256(sys.stdin.read().encode()).hexdigest())')"
        mkdir -p "$T/raw/messages/${digest:0:2}"
        printf '{"content":[{"type":"text","text":"turn %s of a fixture session"}]}\n' "$i" \
            > "$T/raw/messages/${digest:0:2}/$digest.json"
        printf '{"i":%s,"role":"%s","msg":"%s"}\n' "$i" "$role" "$digest" >> "$d/turns.jsonl"
    done
    touch -t 202001010000 "$d/turns.jsonl"
}
printf 'DEEPINFRA_API_KEY=test-key-not-a-secret\n' > "$T/sumkey"
summarize_against() { # summarize_against <url> [extra args]
    url="$1"; shift
    MEM_SUMMARY_URL="$url" MEM_SUMMARY_BACKOFF=0,0,0,0 MEM_DEEPINFRA_KEY_FILE="$T/sumkey" \
        run summarize --jobs 1 "$@"
}

fixture_session
serve 2
summarize_against "$URL" > "$T/out" 2>&1
check_rc 0 $? "a retried 429 still exits 0"
grep -q 'summary request 429, retry 1/' "$T/out" && ok "it says it is retrying" \
    || bad "no retry line: $(cat "$T/out")"
grep -q 'summarized 1 session' "$T/out" && ok "and the session lands" \
    || bad "not summarized: $(cat "$T/out")"
[ -f "$T/mem/summaries/pi/s1.md" ] && ok "wrote the summary file" || bad "no summary file"
stop_server

# A failure that outlives the retries must fail the stage — and still not
# swallow the sessions behind it in the batch. Only the fixtures are reset:
# setup() would take the fake server's own script with it.
rm -rf "$T/raw" "$T/mem/summaries"
fixture_session
serve 99
summarize_against "$URL" > "$T/out" 2>&1
check_rc 1 $? "a persistent 429 fails the stage"
grep -q 'summary request failed' "$T/out" && ok "and says why" || bad "no reason: $(cat "$T/out")"
grep -q '1 failed' "$T/out" && ok "the failure is counted in the summary line" \
    || bad "not counted: $(cat "$T/out")"
[ -f "$T/mem/summaries/pi/s1.md" ] && bad "wrote a summary it never got" || ok "wrote nothing"
stop_server

# A resolver or connection failure is the same class of transient as a 429 and
# used to be fatal on the first attempt: no retry line, no second chance.
printf '\n== summarize: a connection failure is retried like a 429 ==\n'
rm -rf "$T/raw" "$T/mem/summaries"
fixture_session
summarize_against "http://127.0.0.1:1/v1/chat/completions" > "$T/out" 2>&1
check_rc 1 $? "an unreachable endpoint still fails the stage"
grep -q 'retry 1/4' "$T/out" && ok "but only after the schedule" \
    || bad "no retry: $(cat "$T/out")"
grep -q 'Connection refused' "$T/out" && ok "and names the cause" || bad "no cause: $(cat "$T/out")"

printf '\n== nightly health: a report nobody reads still has to be read ==\n'
# `mem nightly` exits 0 when only doctor fails, so the report's stage headings
# are the only record that the loop is running but broken. Twenty nights of
# "exit 1" sat in those files unread (2026-11-01 .. 2026-11-20).
setup
TODAY="$(date +%Y-%m-%d)"
OLD_R="$(python3 -c 'import datetime;print((datetime.date.today()-datetime.timedelta(days=5)).isoformat())')"
mkdir -p "$T/mem/reports"
printf '# Nightly — %s\n\n## ingest pi — ok\n\n```\nfine\n```\n\n## doctor — ok\n' "$TODAY" > "$T/mem/reports/$TODAY.md"
run brief --cwd "$T/repo" --json > "$T/out" 2>&1
python3 - "$T/out" <<'JSON'
import json, sys
d = json.load(open(sys.argv[1]))["nightly"]
assert d["report_ok"] is True, d
assert d["report_failed"] == [], d
assert d["alarm"] is None, d
JSON
[ $? -eq 0 ] && ok "a healthy report is not an alarm" || bad "healthy report flagged: $(cat "$T/out")"

printf '# Nightly — %s\n\n## ingest pi — ok\n\n## summarize (budget $0.25) — exit 1\n\n```\nboom\n```\n' "$TODAY" > "$T/mem/reports/$TODAY.md"
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q 'nightly: FAILED summarize (budget $0.25) .* run `mem catchup`' "$T/out" \
    && ok "a failed stage is named, with the command that repairs it" \
    || bad "no alarm: $(grep nightly "$T/out")"
run brief --cwd "$T/repo" --json > "$T/out" 2>&1
grep -q '"alarm": "fail"' "$T/out" && ok "and --json exposes the short form for a footer" \
    || bad "alarm missing: $(cat "$T/out")"

rm -f "$T/mem/reports/$TODAY.md"
printf '# Nightly — %s\n\n## ingest pi — ok\n' "$OLD_R" > "$T/mem/reports/$OLD_R.md"
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q 'nightly: 5d stale' "$T/out" && ok "a report that stopped arriving is stale" \
    || bad "staleness not reported: $(grep nightly "$T/out")"
run brief --cwd "$T/repo" --json > "$T/out" 2>&1
grep -q '"alarm": "5d"' "$T/out" && ok "and the footer gets the age" || bad "no age alarm"

# A dead agent is a failure, not a note: that is what turns `nr` and the
# pre-push hook red instead of relying on someone reading a report.
run doctor > "$T/out" 2>&1
grep -qE '^  fail +last nightly report .*5d old' "$T/out" \
    && ok "doctor fails on a stale report" || bad "doctor: $(grep nightly "$T/out")"

rm -f "$T/mem/reports/$OLD_R.md"
printf '# Nightly — %s\n\n## doctor — exit 1\n' "$TODAY" > "$T/mem/reports/$TODAY.md"
run doctor > "$T/out" 2>&1
grep -qE '^  warn +that report has failed stage' "$T/out" \
    && ok "a failing stage inside a fresh report only warns" \
    || bad "stage failure not surfaced: $(grep -i stage "$T/out")"
grep -qE '^  ok +last nightly report' "$T/out" \
    && ok "a report written today is not stale" || bad "fresh report called stale"

printf '\n== catchup: the repair a session may run, without spending ==\n'
setup
run catchup --no-index --harness pi > "$T/out" 2>&1
check_rc 0 $? "catchup runs"
grep -q 'ingest pi .* ok' "$T/out" && ok "it ingests" || bad "no ingest stage: $(cat "$T/out")"
grep -qE '^  doctor +(ok|exit [0-9]+)' "$T/out" && ok "and audits" || bad "no doctor stage"
grep -q 'summarize' "$T/out" && bad "catchup spent money on summaries" || ok "it never summarizes"
grep -q 'distill' "$T/out" && bad "catchup distilled" || ok "and never distills"
[ -d "$T/mem/reports" ] && [ -n "$(ls -A "$T/mem/reports" 2>/dev/null)" ] \
    && bad "catchup wrote a report" || ok "a repair is not a nightly report"
run catchup --no-index --harness pi > "$T/out" 2>&1
grep -q 'ingest pi' "$T/out" && ok "--harness runs one importer" || bad "harness ignored"
grep -q 'ingest opencode' "$T/out" && bad "--harness ran them all" || ok "and only that one"

# A stage that genuinely failed is a non-zero exit, so a caller can tell a
# repair from a no-op: the fixture has no opencode database.
run catchup --no-index --harness opencode > "$T/out" 2>&1
check_rc 1 $? "a failing importer fails catchup"
grep -q 'ingest opencode .* exit 1' "$T/out" && ok "and says which stage" || bad "stage not marked"

printf '\n== brief: the session-start block a harness injects ==\n'
setup
# Three entries, deliberately added out of order: the brief sorts newest first.
{
    printf -- '- [2026-01-02 — the older one](2026-01-02-older.md)\n'
    printf -- '- [2026-03-04 — the newest one](2026-03-04-newest.md)\n'
    printf -- '- [2026-02-03 — the middle one](2026-02-03-middle.md)\n'
} >> "$T/repo/docs/learnings/README.md"
THREE_AGO="$(python3 -c 'import datetime;print((datetime.date.today()-datetime.timedelta(days=3)).isoformat())')"
TODAY="$(date +%Y-%m-%d)"
printf -- '- [%s 10:00] bash — command not found — ~/x — session abc\n' "$THREE_AGO" > "$T/mem/inbox.md"
printf -- '- [%s 11:00] input — "no, use config push" — ~/x — session abc\n' "$TODAY" >> "$T/mem/inbox.md"
run brief --cwd "$T/repo" > "$T/out" 2>&1
check_rc 0 $? "brief runs"
grep -q '^repo: repo (' "$T/out" && ok "names the repository" || bad "no repo line: $(cat "$T/out")"
grep -q 'docs/learnings: 3 entries' "$T/out" && ok "counts the entries" || bad "wrong count: $(head -2 "$T/out")"
python3 - "$T/out" <<'ORDER'
import sys
lines = [l for l in open(sys.argv[1]) if l.startswith("- 2026")]
want = ["newest", "middle", "older"]
assert [w for w in want if w in lines[0]] == ["newest"], lines
assert [w for w in want if w in lines[1]] == ["middle"], lines
assert [w for w in want if w in lines[2]] == ["older"], lines
ORDER
[ $? -eq 0 ] && ok "newest first, not file order" || bad "wrong order: $(grep '^- 2026' "$T/out")"
grep -q 'inbox: 2 candidate(s), oldest 3d' "$T/out" \
    && ok "reports the inbox backlog and its age" || bad "inbox line: $(grep inbox "$T/out")"

run brief --cwd "$T/repo" --json > "$T/out" 2>&1
python3 - "$T/out" <<'JSON'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["repo"] == "repo", d["repo"]
assert d["learning_count"] == 3, d["learning_count"]
assert d["inbox"] == {"count": 2, "oldest_days": 3}, d["inbox"]
assert d["learnings"][0]["title"] == "the newest one", d["learnings"][0]
assert d["text"].startswith("repo: repo"), d["text"][:40]
JSON
[ $? -eq 0 ] && ok "--json carries the same facts" || bad "json shape: $(head -5 "$T/out")"

# The archive is the one store a session cannot see into without a verb, so the
# brief carries its size, its tables and one working query. Without an index it
# says nothing rather than naming tables that are not there.
python3 - "$T/index/archive.db" <<'DB'
import pathlib, sqlite3, sys
p = pathlib.Path(sys.argv[1])
p.parent.mkdir(parents=True, exist_ok=True)
con = sqlite3.connect(p)
con.execute("create table sessions (harness text, session text, started text)")
con.execute("create table turns (harness text, session text, i int)")
con.execute("insert into sessions values ('pi', 's1', '2026-01-01')")
con.executemany("insert into turns values ('pi', 's1', ?)", [(i,) for i in range(7)])
con.commit()
DB
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q '^archive: 1 sessions / 7 turns — `mem query' "$T/out" \
    && ok "the brief points at the archive and its shape" \
    || bad "archive line: $(grep '^archive' "$T/out")"
grep -q 'mem show <anchor>' "$T/out" && ok "and at the verbatim-turn hop" \
    || bad "no show hint: $(grep '^archive' "$T/out")"
run brief --cwd "$T/repo" --json > "$T/out" 2>&1
python3 - "$T/out" <<'JSON'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["archive"] == {"sessions": 1, "turns": 7}, d["archive"]
assert "archive: 1 sessions / 7 turns" in d["text"], d["text"][:80]
JSON
[ $? -eq 0 ] && ok "--json carries the archive size" || bad "json archive: $(head -3 "$T/out")"
# The monthly reading is a launchd run and a notification, and a notification
# can be missed; its age is in the brief because that is the one line every
# session reads. Fresh: nothing to say. Overdue: say it.
grep -q '^recheck:' "$T/out" && bad "no reading yet, yet it complains" \
    || ok "no recheck snapshot, no line"
mkdir -p "$T/state"
python3 - "$T/state/recheck.jsonl" <<'PY'
import datetime as dt, json, sys
now = dt.datetime.now(dt.timezone.utc)
with open(sys.argv[1], "w") as fh:
    fh.write(json.dumps({"ts": now.isoformat(timespec="seconds"), "sessions": 3, "used": 1}) + "\n")
PY
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q '^recheck:' "$T/out" && bad "a fresh reading was called overdue" \
    || ok "a fresh reading says nothing"
python3 - "$T/state/recheck.jsonl" <<'PY'
import datetime as dt, json, sys
old = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=40)
with open(sys.argv[1], "w") as fh:
    fh.write(json.dumps({"ts": old.isoformat(timespec="seconds"), "sessions": 3, "used": 1}) + "\n")
PY
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q '^recheck: last archive-use reading 40d ago — `mem recheck`$' "$T/out" \
    && ok "an overdue reading is named, with the command" \
    || bad "no overdue line: $(grep recheck "$T/out")"
run brief --cwd "$T/repo" --json > "$T/out" 2>&1
python3 - "$T/out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["nightly"]["recheck_days"] == 40, d["nightly"]
PY
[ $? -eq 0 ] && ok "--json carries the age" || bad "json age: $(head -3 "$T/out")"
rm -f "$T/state/recheck.jsonl"
rm -rf "$T/index"
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q '^archive:' "$T/out" && bad "claimed an archive that is not indexed" \
    || ok "no index, no archive line"

# The budget is what stops a big repo from filling the prompt: only the newest
# eight are listed, and the rest are summarised as a count.
setup
i=0
while [ "$i" -lt 12 ]; do
    printf -- '- [2026-04-%02d — entry %d](2026-04-%02d-e%d.md)\n' \
        "$((i + 1))" "$i" "$((i + 1))" "$i" >> "$T/repo/docs/learnings/README.md"
    i=$((i + 1))
done
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q '12 entries, 4 older' "$T/out" && ok "summarises the overflow" || bad "count line: $(grep docs/learnings "$T/out")"
[ "$(grep -c '^- 2026' "$T/out")" = 8 ] && ok "lists at most eight" || bad "listed $(grep -c '^- 2026' "$T/out")"

# Outside a repo there is nothing to say about learnings, and inventing some
# from the dotfiles checkout would be wrong — only $HOME maps there.
run brief --cwd "$T" > "$T/out" 2>&1
grep -q 'no git repository' "$T/out" && ok "no repo, no learnings" || bad "claimed a repo: $(cat "$T/out")"
grep -q '^repo:' "$T/out" && bad "borrowed a repo it is not in" || ok "and does not borrow dotfiles"

# A repo that has never recorded anything gets the nudge instead of a blank.
setup
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q 'none yet' "$T/out" && ok "an empty repo is told how to start" || bad "no nudge: $(cat "$T/out")"

printf '\n== inbox: the same lesson a week later is the same candidate ==\n'
# The stamp and the session id are metadata. Comparing whole lines (which is
# what append_locked does) can only ever match a byte-identical repeat, so a
# failure captured by another harness or on another day landed twice.
setup
run inbox add bash "jq: null cannot be matched" --session aaaa > /dev/null
run inbox add bash "jq: null cannot be matched" --session bbbb > "$T/out" 2>&1
check_rc 1 $? "dedupes across stamps and sessions"
grep -q 'same lesson' "$T/out" && ok "says why" || bad "no reason: $(cat "$T/out")"
[ "$(grep -c '^- \[' "$T/mem/inbox.md")" -eq 1 ] && ok "one line, not two" || bad "duplicated"
run inbox add bash "flock is missing on macOS" --session cccc > /dev/null
check_rc 0 $? "a different lesson still lands"

printf '\n== inbox: a lesson the repo already recorded is not a candidate ==\n'
setup
run learn jq-null --repo "$T/repo" --title "jq gsub on null kills the pipeline" \
    --symptom "jq: null cannot be matched" --cause "gsub on null is an error" \
    --fix "guard with select" > /dev/null
run inbox add bash "jq: null (null) cannot be matched, as it is not a string" > "$T/out" 2>&1
check_rc 1 $? "refuses a duplicate of a learnings entry"
grep -q 'already learned' "$T/out" && ok "says it is already learned" || bad "no pointer: $(cat "$T/out")"
grep -q 'jq-null' "$T/out" && ok "names the entry" || bad "slug missing: $(cat "$T/out")"
[ -f "$T/mem/inbox.md" ] && bad "wrote it anyway" || ok "inbox untouched"
run inbox add bash "jq: null (null) cannot be matched, as it is not a string" --allow-dup > /dev/null
check_rc 0 $? "--allow-dup overrides"
# The check must not be a blanket "shares a word with the corpus": every entry
# and every candidate talks about files, errors and commands.
run inbox add bash "the printer queues a second copy on resume" > /dev/null
check_rc 0 $? "an unrelated lesson is not swallowed"

printf '\n== store: the curated store commits itself ==\n'
setup
GIT="git -c user.email=t@example.invalid -c user.name=test"
( cd "$T/mem" && git init -q . && $GIT add -A && $GIT commit -qm init ) > /dev/null 2>&1
printf 'a candidate\n' > "$T/mem/inbox.md"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run store-commit > "$T/out" 2>&1
check_rc 0 $? "store-commit runs"
grep -q 'committed' "$T/out" && ok "commits" || bad "no commit: $(cat "$T/out")"
[ -z "$(cd "$T/mem" && git status --porcelain)" ] && ok "clean afterwards" || bad "still dirty"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run store-commit > "$T/out" 2>&1
check_rc 0 $? "a clean store is not an error"
grep -q 'store clean' "$T/out" && ok "says it is clean" || bad "no message: $(cat "$T/out")"
printf 'more\n' >> "$T/mem/inbox.md"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run nightly --no-ingest --no-summarize --no-index --no-distill > "$T/out" 2>&1
check_rc 0 $? "nightly runs"
grep -q 'store-commit' "$T/out" && ok "the night job commits the store" || bad "no commit stage: $(cat "$T/out")"
[ -z "$(cd "$T/mem" && git status --porcelain)" ] && ok "including the report it just wrote" || bad "report left uncommitted"
run nightly --no-ingest --no-summarize --no-index --no-distill --no-commit > /dev/null 2>&1
printf 'x\n' >> "$T/mem/inbox.md"
run nightly --no-ingest --no-summarize --no-index --no-distill --no-commit > /dev/null 2>&1
[ -n "$(cd "$T/mem" && git status --porcelain)" ] && ok "--no-commit leaves it alone" || bad "committed anyway"
# The archive is the only copy of sessions the harnesses rotate away, so the
# night job commits it too — locally, like the store: the push needs TouchID.
( mkdir -p "$T/raw" && cd "$T/raw" && git init -q . && $GIT commit -qm init --allow-empty ) > /dev/null 2>&1
mkdir -p "$T/raw/sessions/pi/2026/12/sess-n"
printf '{"harness":"pi","id":"sess-n","turns":0}\n' \
    > "$T/raw/sessions/pi/2026/12/sess-n/session.json"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run nightly --no-ingest --no-summarize --no-index --no-distill > "$T/out" 2>&1
check_rc 0 $? "nightly runs with an archive"
grep -q 'archive-commit' "$T/out" && ok "the night job commits the archive" \
    || bad "no archive stage: $(cat "$T/out")"
[ -z "$(cd "$T/raw" && git status --porcelain)" ] && ok "archive clean afterwards" || bad "archive still dirty"
(cd "$T/raw" && git log -1 --format=%s) | grep -q '^ingest: ' \
    && ok "the archive commit reads as an ingest" || bad "wrong message: $(cd "$T/raw" && git log -1 --format=%s)"
printf '{}\n' > "$T/raw/sessions/pi/2026/12/sess-n/extra.json"
run nightly --no-ingest --no-summarize --no-index --no-distill --no-commit > /dev/null 2>&1
[ -n "$(cd "$T/raw" && git status --porcelain)" ] && ok "--no-commit leaves the archive alone" \
    || bad "committed anyway"
# An uncommitted archive is a backup that does not exist, and a commit that
# never reached the remote is still one machine: doctor must say both.
archive_finding() { # archive_finding <field>: print the archive finding matching it
    python3 - "$T/out" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for f in d["findings"]:
    if f["section"] == "archive" and sys.argv[2] in f["text"]:
        print(f["level"], f["text"])
PY
}
run doctor --json > "$T/out" 2>&1
[ -n "$(archive_finding uncommitted)" ] && ok "doctor flags a dirty archive" \
    || bad "no archive drift: $(cat "$T/out")"
grep -q '^warn' <<<"$(archive_finding uncommitted)" && ok "as a warning" || bad "not a warning"
( cd "$T/raw" && $GIT add -A && $GIT commit -qm clean ) > /dev/null 2>&1
run doctor --json > "$T/out" 2>&1
grep -q '^ok clean' <<<"$(archive_finding clean)" && ok "a committed archive is clean" \
    || bad "archive not clean: $(cat "$T/out")"
grep -q '^info no upstream' <<<"$(archive_finding no upstream)" && ok "and says when it was never pushed" \
    || bad "no upstream note: $(cat "$T/out")"
git init -q --bare "$T/raw-remote.git"
( cd "$T/raw" && git remote add sophrosyne "$T/raw-remote.git" && $GIT push -qu sophrosyne HEAD ) > /dev/null 2>&1
printf '{}\n' > "$T/raw/sessions/pi/2026/12/sess-n/extra2.json"
( cd "$T/raw" && $GIT add -A && $GIT commit -qm ahead ) > /dev/null 2>&1
run doctor --json > "$T/out" 2>&1
grep -q '^warn 1 commit(s) not pushed' <<<"$(archive_finding not pushed)" \
    && ok "doctor flags an unpushed archive" || bad "no unpushed: $(cat "$T/out")"
( cd "$T/raw" && $GIT push -q sophrosyne HEAD ) > /dev/null 2>&1
run doctor --json > "$T/out" 2>&1
grep -q '^ok clean' <<<"$(archive_finding clean)" && ok "in step after the push" \
    || bad "still behind: $(cat "$T/out")"
grep -q 'not pushed' <<<"$(archive_finding not pushed)" && bad "stale warning" || ok "and no warning"
# The night job publishes it too, in ssh BatchMode: a key in the agent pushes,
# a key that is not fails in a second instead of prompting at 04:10.
printf '{}\n' > "$T/raw/sessions/pi/2026/12/sess-n/extra3.json"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run nightly --no-ingest --no-summarize --no-index --no-distill > "$T/out" 2>&1
grep -q 'archive-commit.*pushed' "$T/out" && ok "the night job pushes the archive" \
    || bad "no archive push: $(grep archive-commit "$T/out")"
branch=$(cd "$T/raw" && git rev-parse --abbrev-ref HEAD)
[ "$(git -C "$T/raw-remote.git" rev-parse "$branch" 2>/dev/null)" = "$(cd "$T/raw" && git rev-parse HEAD)" ] \
    && ok "the remote has it" || bad "remote is behind"
# A failed push is a hand-off, not a failed night: it is reported, and doctor
# carries the unpushed count to the next morning.
( cd "$T/raw" && git remote set-url sophrosyne "$T/no-such-remote" ) > /dev/null 2>&1
printf '{}\n' > "$T/raw/sessions/pi/2026/12/sess-n/extra4.json"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run nightly --no-ingest --no-summarize --no-index --no-distill > "$T/out" 2>&1
check_rc 0 $? "a failed archive push does not fail the night"
grep -q 'push failed' "$T/out" && ok "and says so" || bad "silent: $(grep archive-commit "$T/out")"
# A clean tree is not the interesting case for --push: the one that matters is a
# commit made earlier and never published, which is how the store sat 40 days
# behind while every command reported success.
git init -q --bare "$T/remote.git"
( cd "$T/mem" && git remote add sophrosyne "$T/remote.git" )
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run store-commit > /dev/null 2>&1
[ -z "$(cd "$T/mem" && git status --porcelain)" ] && ok "tree clean before the push test" || bad "still dirty"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run store-commit --push > "$T/out" 2>&1
check_rc 0 $? "store-commit --push runs on a clean tree"
grep -q 'pushed to sophrosyne' "$T/out" && ok "pushes a commit it did not just make" || bad "no push: $(cat "$T/out")"
branch=$(cd "$T/mem" && git rev-parse --abbrev-ref HEAD)
[ "$(git -C "$T/remote.git" rev-parse "$branch" 2>/dev/null)" = "$(git -C "$T/mem" rev-parse HEAD)" ] \
    && ok "the remote has it" || bad "remote is behind"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run store-commit --push > "$T/out" 2>&1
check_rc 0 $? "nothing to push is not an error"
grep -q 'store clean' "$T/out" && ok "says it is clean" || bad "no message: $(cat "$T/out")"
# And the night job publishes the store, with the same hand-off semantics.
printf 'more\n' >> "$T/mem/inbox.md"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    run nightly --no-ingest --no-summarize --no-index --no-distill > "$T/out" 2>&1
grep -q 'store-commit.*pushed to sophrosyne' "$T/out" && ok "the night job pushes the store" \
    || bad "no store push: $(grep store-commit "$T/out")"
branch=$(cd "$T/mem" && git rev-parse --abbrev-ref HEAD)
[ "$(git -C "$T/remote.git" rev-parse "$branch" 2>/dev/null)" = "$(cd "$T/mem" && git rev-parse HEAD)" ] \
    && ok "the remote has it" || bad "remote is behind"

printf '\n== principles: a proposal can be closed out ==\n'
setup
mkdir -p "$T/mem/principles"
cat > "$T/mem/principles/proposed-2026-10-26.md" <<'PROP'
# Proposed principles

## Signal: error:x

### verify-the-generation
**Statement**: Check the generation advanced.
**Suggested rung**: agents-md

### run-in-a-tty
**Statement**: Use a tty.
**Suggested rung**: skill
PROP
run principles --mark verify-the-generation --status promoted:AGENTS.md > "$T/out" 2>&1
check_rc 0 $? "marks a proposal"
grep -q 'promoted:AGENTS.md' "$T/mem/principles/proposed-2026-10-26.md" \
    && ok "status recorded" || bad "no status line"
[ "$(grep -c '^### ' "$T/mem/principles/proposed-2026-10-26.md")" -eq 2 ] \
    && ok "leaves the other proposals alone" || bad "rewrote the file"
run principles --mark verify-the-generation --status rejected:already-covered > /dev/null 2>&1
[ "$(grep -c '^\*\*Status\*\*' "$T/mem/principles/proposed-2026-10-26.md")" -eq 1 ] \
    && ok "re-marking replaces, never duplicates" || bad "two status lines"
run doctor > "$T/out" 2>&1
grep -q '1 of 2 proposal(s) unreviewed' "$T/out" && ok "doctor counts what is waiting" \
    || bad "doctor: $(grep -i 'propos' "$T/out")"
run brief --cwd "$T/repo" > "$T/out" 2>&1
grep -q 'principles: 1 unreviewed' "$T/out" && ok "the brief carries the count" || bad "brief: $(cat "$T/out")"
run principles --mark nope --status promoted:x > "$T/out" 2>&1
check_rc 1 $? "an unknown slug is refused"
# Reading must not spend: a bare `principles` used to regenerate, which cost a
# model call and replaced the worklist someone had just reviewed.
run principles > "$T/out" 2>&1
check_rc 0 $? "bare principles reads without a model call"
grep -q 'proposed-2026-10-26.md' "$T/out" && ok "names the file it read" || bad "no file: $(cat "$T/out")"
grep -q '1 proposed, 0 promoted, 1 rejected' "$T/out" && ok "reports the split" || bad "no split: $(cat "$T/out")"
[ "$(grep -c '^### ' "$T/mem/principles/proposed-2026-10-26.md")" -eq 2 ] \
    && ok "left the file untouched" || bad "rewrote it"
# The guard keys on today's file, which is the one a regeneration would rewrite.
printf '### t\n**Status**: promoted:x\n' > "$T/mem/principles/proposed-$(date +%F).md"
run principles --generate > "$T/out" 2>&1
check_rc 1 $? "refuses to regenerate over decisions"
grep -q 'recorded decision' "$T/out" && ok "says why" || bad "no reason: $(cat "$T/out")"
[ "$(grep -c '^### ' "$T/mem/principles/proposed-$(date +%F).md")" -eq 1 ] \
    && ok "and left the decisions in place" || bad "clobbered it anyway"

# Completion is generated from the parser, so the tracked scripts are an
# artifact: when a flag is added and they are not regenerated, TAB silently
# stops offering it. Diffing is the whole check.
for shell in fish bash; do
    case "$shell" in
    fish) script="$HERE/../.config/fish/completions/mem.fish" ;;
    bash) script="$HERE/../.config/bash/completions/mem.bash" ;;
    esac
    if "$MEM" completions "$shell" > "$T/completion.$shell" 2>/dev/null \
        && diff -q "$T/completion.$shell" "$script" > /dev/null; then
        ok "$shell completion matches the parser"
    else
        bad "$shell completion is stale: mem completions $shell > $script"
    fi
done
[ "$("$MEM" __complete status | tr '\n' ' ')" = "promoted: rejected: " ] \
    && ok "__complete lists a slot's candidates" || bad "__complete status is wrong"

printf '\n== summarized: %d passed, %d failed ==\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
