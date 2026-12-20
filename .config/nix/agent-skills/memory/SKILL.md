---
name: memory
description: "The shared memory system for every agent harness (pi, omp, opencode, hermes, osaurus): one inbox at ~/.local/share/agents/memory/inbox.md, `mem recall`/`mem query` over every past session, ~/DECISIONS.md for settled choices, and <repo>/docs/learnings/ for domain facts. Use before re-deriving something you may have done before, when something surprised you, a tool failed, the user corrected you or stated a rule, when asked to distill the inbox, or when deciding where a lesson belongs."
---

One store, five readers. The files are harness-neutral on purpose — pi, omp,
opencode, hermes and osaurus all read and write the same ones — and `mem` is the neutral
interface so no harness needs its own copy of the logic.

| Store | What goes there | Write it with |
|---|---|---|
| `~/.local/share/agents/memory/inbox.md` | agent conduct: a tool failed, the user corrected you, a rule was stated | `mem inbox add <kind> "…"` (hooks do it for you) |
| `<repo>/docs/learnings/` | domain facts: a platform quirk, an API lifetime rule | `mem learn <slug> --title … --symptom … --cause … --fix …` |
| `~/DECISIONS.md` | settled choices and their rejected alternatives | edit `.config/nix/pkgs/pi/decisions.md`, then `nr` |
| `agent-skills/*/SKILL.md` | promoted rules, loaded on demand | edit the repo, then `nr` |

```bash
mem inbox add bash "rg -r is --replace, not recursive"   # a candidate
mem inbox show · mem distill                            # read / promote
mem learn nix-flock --title … --symptom … --cause … --fix …
mem recall "flock" --days 30 --source pi                # past sessions, all harnesses
mem recall "holds a file across processes" --mode hybrid  # vectors + keywords
mem query "select session, ts from edges where kind='error' and dst like '%xcodebuild%'"
mem graph --json                                        # provenance nodes, evidence edges, audit gaps
mem show session://pi/01a247e7-…#turn-12                 # the verbatim turn behind a hit
mem index                                               # rebuild archive.db + vectors (nightly too)
mem store-commit [--push]                               # commit the curated store
mem principles --mark <slug> promoted:<path>            # close out a proposal
mem decisions                                           # ~/DECISIONS.md
```

`mem recall` searches pi's and OMP's JSONL sessions, opencode's SQLite and
hermes' SQLite in one query — use it before re-deriving something you may have already worked
out. `--source pi|omp|opencode|hermes|all`, `--days`, `--limit`, `--tokens`.
Every archive hit prints its anchor (`session://<harness>/<id>#turn-N`), which
`mem show` resolves to the verbatim turn — a snippet is a pointer, not evidence.

## Three guards on the write and read paths

- **Capture refuses credentials.** `inbox add` and `learn` run the same patterns
the archive redactor uses and exit 1 instead of storing a key. The store is plain
markdown in a public repo, so a lesson about a token describes the shape ("a
`ghp_` token"), not the token. `--allow-secret` is for patterns, never for keys.
- **Capture refuses duplicates, in both directions.** A candidate is compared on
its *signature* — the stamp and session id stripped, because whole-line identity
can only ever match a byte-identical repeat, and the same failure captured a
week later or by another harness carries a different minute and session. It is
also scanned against `docs/learnings/`: a candidate the repo has already written
down is not an unresolved lesson, and shared *rare* vocabulary is the test (a
summed inverse-document-frequency score, so "file", "error" and "command" prove
nothing). `--allow-dup` overrides both.
- **`distill` flags what has been sitting there.** A candidate older than
`--stale-days` (default 30) prints `STALE`, and each one is scanned against
`AGENTS.md`, `DECISIONS.md` and the skills: `CONTRADICTS?` when the pair's
negation polarity differs, `COVERED?` when a rule already says it. Both are
prompts for a human, never a decision; `--no-check` skips the scan and `--json`
emits records.
- **`recall` has an output budget** (2000 tokens, `--tokens 0` to disable): the
answer lands in a model's context, so it reports how many hits it dropped rather
than silently printing 30k tokens of transcript.

## The archive index (L1 over the log)

`raw/` is the system of record and it is lossless; `~/.local/share/agents/index/archive.db`
is the derived view `mem recall` ranks from and `mem query` reads. Both are
rebuildable, and both are outside the archive's git repo because they are derived.

| Table | Holds |
|---|---|
| `sessions` | harness, session, started/ended, cwd, turns, models, summary |
| `turns` | one row per turn: `i`, `ts`, `role`, `digest`, `tool`, `status`, `model`, text capped at 1.4 KB |
| `edges` | the file/command/error entities ingest already derives, per turn |
| `scent` | FTS5 over turn text **and** session summaries, BM25-ranked |
| `docs` | the curated markdown: label, name, slug, date, locator, digest |
| `doc_sections` | one row per `#`/`##`/`###` section of each doc |
| `docs_fts` | FTS5 over those sections, heading weighted 5× the body |

`recall --source docs` reads `docs_fts`, so a lesson ranks by how well a *section*
answers the query instead of by how many query words the file happens to contain
anywhere. AND first, OR to fill: the strict answer when there is one, partial
scent when there is not. The hit prints the section heading and the matched
passage, plus the doc's path — the file itself is the hop, `read` opens it.
`mem learn` indexes the entry it just wrote, so a lesson is findable in the next
session rather than at 3am. Keyed by `label/name`, not by path: the same lesson
exists twice on this machine (the repo copy and the home-manager copy in
`~/docs`), and two rows for one lesson would answer the same question twice.
`rg` is still the fallback when `archive.db` is missing.

`mem query` is the closed loop the index exists for — one read-only SELECT or
WITH, no ATTACH/PRAGMA/DML, a row cap and a token budget:

```bash
mem query "select session, ts, dst from edges where kind='error' and dst like '%codesign%' order by ts desc"
mem query "select harness, session, i, ts from turns where tool='bash' and status='error' order by ts desc limit 20"
mem query "select cwd, count(*) n from sessions where started > date('now','-30 day') group by cwd order by n desc"
mem query          # prints the schema and examples
```

**Is it being used? `mem recheck`, monthly.** The index earns its keep only if
sessions reach for it. On 2026-12-05 the archive held 1,279 sessions and 9
(0.7%) ran a `mem query`/`recall`/`prior`/`show` — the closed loop existed and
nothing in context said it did, which is why the brief now names the archive.
The launchd agent `org.nixos.mem-recheck` runs `mem recheck --notify` on the 1st
at 09:05: the per-harness table, the change since the previous snapshot
(`~/.local/share/agents/state/recheck.jsonl`), and a notification, because a
number nobody looks at cannot tell "the brief is working" from "the brief is
read and ignored". By hand: `mem recheck` (add `--no-save` to look without
recording; `--json` to diff two snapshots). The SQL it runs, for any other
window:

```bash
mem query "select s.harness, count(distinct s.session) sessions, count(distinct e.session) used from sessions s left join edges e on e.session=s.session and e.kind='command' and (e.dst like '%mem query%' or e.dst like '%mem recall%' or e.dst like '%mem prior%' or e.dst like '%mem show%') group by 1 order by 2 desc"
```

A harness near zero is either not being briefed (hermes had no injection at
all until the `pre_llm_call` hook) or never asking a past-tense question. A
ratio that stays flat while `sessions` grows means the brief's line is not
landing there: read `mem brief` inside that harness before adding anything.
One session that used the archive proves nothing; the ratio moving across
hundreds is the evidence.

`recall --source archive` now goes through `scent` (FTS5, BM25): a **partial**
match ranks, which is the difference between scent and a gate. The old path
required every word and had no ranking, so a query a person would type returned
nothing while a near-miss returned plausible neighbours with no way to tell the
two apart. `rg` is still the fallback when `archive.db` is missing, and it keeps
the old every-word contract.

**One `scent` row per 1,400-char window, not per turn.** The index used to hold
only a turn's first 1,400 characters, which left 62% of this corpus (63.9M of
102.9M characters, 29% of turns) unsearchable — and the part cut off was the
tail of tool output, where a failure says what went wrong. So search reaches the
end of a build log now, `turns.text` is still the head (a preview, not the
turn), and `scent.chunk` says which window matched. Bump `SCHEMA_VERSION` when
the shape changes: a stale `archive.db` is refused by `mem query` and skipped by
`recall` (which falls back to `rg`) until the next `mem index` drops and rebuilds
it from `raw/`.

Rebuild cost is per session, not per turn: `index_archive` stores a digest of
`turns.jsonl` plus the summary, so only sessions that changed are re-read. The
nightly `index` stage builds it before embedding, and needs no embedder to do so.

**Repeated questions are materialised: `mem hot`.** The command edges are the
query log, so `mem hot` lists every question asked in more than one session (a
`$var`, a pasted blob, or a `2>&1` redirection is not a question) with up to
three archive anchors each, one per session. A repeat inside one session stays
out: the first answer is still in that session's context, while only a new
session has to search again — and the single-session repeats were the test and
benchmark fixtures (`xyzzy plugh`) that used to fill the list. The nightly
`index` refreshes it, and it is invalidated by the archive's `rev` counter —
any session that changes bumps it, and a view built before that bump prints
`stale: the archive changed` instead of passing old anchors off as current.
Measured 2026-12-06 after the cross-session rule: 63 memory commands, 2 hot
questions (`flock`, the Photos-permission one), both already curated.

**A repeated question with no curated answer is the one cache miss worth filling.**
Each row says whether the curated layer claims it: `curated: <doc>` when two of
the question's words appear in one doc's slug or headings (one word for a
one-word question), `curated: none` otherwise. Body mentions do not count —
`DECISIONS.md` says `flock` once in a paragraph about agents, and counting that
would hide the gap. `mem distill` lists the `none` rows, and the nightly report
carries the count, so a question asked twice that no learning answers shows up
as work rather than as a curiosity. After the cross-session rule both hot rows
are curated, so the list is empty; `flock`, asked across two sessions and then
written up in `2026-12-06-flock-missing-under-launchd.md`, is the shape of one
that would have appeared.

**A summary is an index entry, not an answer.** `mem summarize` spends a model
call per session, and the archive indexes the result as the episode's scent
(`kind='summary'` in `scent`, anchored to the session). That is the whole job it
was given: the raw turn is still one hop away with `mem show`, and a summary that
contradicts its log is corrected by the log. Do not treat a summary as evidence.

**Capture writes an anchor, not a truncated id.** Every hook puts
`session://<harness>/<full-id>` in the inbox line (`mem inbox add --harness H
--session S`), so `mem why` opens the session a candidate came from instead of
re-searching for its words. The old line kept eight characters, which named
nothing in the archive — a pointer that cannot resolve is worse than no pointer,
because it looks checkable.

## Semantic recall

`--mode keyword|semantic|hybrid` (default keyword). `semantic` embeds the query
and scans vectors; `hybrid` fuses both rankings (reciprocal rank fusion), which
is what to use when you have the vocabulary wrong — "the thing that holds a file
across processes" finds the `flock` session that never says "lock". Keyword
search over the **stores** (a harness's live session files) still requires every
word; over the **archive** it is FTS5 and a partial match ranks.

`--min-score` (default 0.55) is the cosine floor, and nothing more than 0.06
below the best hit of its class survives it either, capped at 0.64 — bge-m3
compresses similarity into 0.5-0.7, so a good query tops out near 0.65 and its
junk tail sits at 0.55-0.58, while a near-verbatim match can score 0.8 and must
not drag the floor past the 0.65 band. `--min-score 0` keeps everything.

**Per class, not globally.** A transcript turn that quotes the query verbatim
scores ~0.68; judging docs against that best hit deleted the 0.60 doc that was
the actual answer, which is how one of the eval cases went from rank 1 to a miss
with no code change. Docs and turns are floored, then budgeted, separately.

**Docs and transcripts are budgeted separately.** They share a score scale but
not a distribution: a 3 KB learnings entry is a long, diffuse vector, so its best
match sits several points below a short turn's. Taking one global top-N meant
zero curated documents came back for 22 of 22 realistic questions — the
distilled answer was in the index and never in the result — so `semantic_hits`
now keeps `docs[:limit]` and `turns[:limit*4]` apart and emits docs first.

That number exists now: `bin/tests/recall-test.sh` asks 8 known-item questions
the way a person would (not the way the title reads) and grades each one at
rank 1–3 over the real corpus. Measured after the docs FTS: **8/8 at rank 1**
(the keyword path before it: 6/8 — `pipe masks exit code` at rank 5,
`showuntrackedfiles hides untracked` at rank 3). It runs unscoped
(`--source all`), so it also proves the curated answer still outranks the
transcript that produced it. Run `mem index` first: an unindexed doc is
indistinguishable from a retrieval bug, and that is how a previous run of the
same kind of suite read 13/22 when 11 documents were on disk and not in the
index. Then run it after touching the splitter, the ranker or `mem index` — and
add a case whenever a lesson turns out to be one a future session will ask
about. A failing case is the measurement, not a prompt to reword the question.

`mem index` builds both views: `archive.db` (above, local, no key needed) and the
vector index — one row per archived turn plus one per curated doc, in
`~/.local/share/agents/index/semantic.db` — outside the archive's git repo,
because it is derived data and can always be rebuilt. Incremental (unchanged
text is skipped) and run by `mem nightly` after ingest (`--no-index` opts out).
It covers `--days` 90 by default (recall's own default is 30), skips messages
shorter than 60 characters because they embed close to every query, and keeps
vectors as int8: 22k units is 44 MB, a cold build is ~3 minutes at 4 jobs.
`mem doctor` warns when `archive.db` is missing, behind the archive, or behind
the docs on disk, because a recall that ranks from a stale index answers
yesterday's question today — and an unindexed lesson simply does not appear.

Embeddings: Deep Infra `BAAI/bge-m3` at $0.01/M tokens with the key pi already
uses, ~$0.07 for a cold build. Overrides —
`MEM_EMBED_CMD` (a command taking a JSON array of texts on stdin, for a local
model or the tests), `MEM_EMBED_MODEL`, `MEM_EMBED_URL`, `MEM_EMBED_KEY`,
`MEM_EMBED_KEY_FILE`, `MEM_INDEX_DIR`. With no embedder at all, `recall` falls
back to keyword and says so; the index is never required.

## The session brief

`mem brief [--cwd DIR] [--json]` prints what a session should know before its
first token: the repo's `docs/learnings` titles (newest eight, `N older` for the
rest), the inbox backlog with the age of its oldest candidate, and the freshness
of the nightly report and the index. `pi`'s `memory-brief.ts` runs it at
`session_start` and injects the text as a `<memory>` prompt section, so every
session starts knowing what this repo already learned and what is waiting to be
distilled.

Four properties make it safe to inject unconditionally, and each is a
constraint, not an accident:

- **Local and deterministic** — it reads four files and the index's `meta`
table, plus the distill rule scan. No network, no archive scan, no judgment.
Measured at ~120 ms, which is why it can run on every session start while a
semantic recall (1.3 s, and a network round-trip) cannot.
- **Budgeted** — capped at 1400 characters (254 tokens for this repo) and eight
entries. `mem doctor` prints its size in the budget section, and it is *not*
counted in the always-loaded total because it is repo-scoped.
- **A snapshot** — taken at session start and not refreshed mid-session, so a
capture during the session does not rewrite the system prompt.
- **Fail-open** — a missing `mem`, a non-zero exit, or a timeout means no
section, never a broken run. Outside a repo it says so instead of inventing
learnings; from `$HOME` it describes the dotfiles edit checkout, because the
bare repo has no `.git` there.

## Recall on demand, and the nudge

Four more `pi` extensions use `mem` at the moments a lesson is either useful or
being made, and two put a lesson in front of the situation that needs it. All
are gated, because recall costs a network round-trip and a nudge costs attention:

- **`failure-hint.ts`** is the one closed loop: everything else waits to be
  asked, and at the moment a command fails the model is reading an error, not
  deciding to search. So on a failed tool call it runs `mem prior` — one local
  subprocess, 130 ms, no network — and injects the prior fix before the next
  request (OMP's `additionalContext`; pi's `turn_end` message). One lookup per
  failure class per session, at most three per session, and a search that found
  nothing (`rg`/`grep`/`fd` exit 1, `| head` exit 141) never asks at all. A miss
  injects nothing: the hint must never cost a turn.

- **`memory-recall.ts`** fires only for prompts that ask about the past ("how
  did we", "last time", "have we seen"). It starts `mem recall --mode semantic`
  at `input` and waits at most 1.6 s at `before_agent_start`, so the work
  overlaps prompt expansion; a miss injects nothing and the `recall` tool is
  still there. Hits arrive as an invisible custom message with `display: false`,
  the footer shows `recall N`, and the text says where each hit came from so it
  can be checked. `--mode semantic` rather than `hybrid`: hybrid adds the
  archive's keyword pass (2 s) for little gain when the phrasing is vague.
- **`learning-nudge.ts`** watches for the shape of a domain lesson: a tool call
  fails, then the *same tool* succeeds with *different* arguments within six
  calls, inside a git repository, with no `learning` call yet this session. It
  appends one invisible line at `turn_end` — never `continue: true`, so a nudge
  cannot cost a request — and never fires twice. A failure that fails again is
  not a pair: that false positive ("then succeeded" over a retry that also
  failed) was caught by a model before any test did, which is why the logic now
  has one.

- **`learnings-by-path.ts`** is the other half of the brief. The brief lists the
newest eight titles, which is a good advertisement and a bad index — an entry
from October is never in view for the session editing the script it describes.
So when a file is read or edited inside a repo, this one looks for entries whose
text already names that path (or a distinctive basename, six characters or more)
and emits up to three per turn, once per entry per session, invisibly. The corpus
is read once, only when a matching path appears; `MEM_LEARNINGS_DIR` points it at
a fixture in the tests, and reading a learnings entry never hints at itself.

`bun ~/.config/nix/pkgs/pi/extensions/tests/extensions-test.ts` covers all four
against a fake `pi` (80 cases): the gating, the invisibility, the once-per-
session rule, the failure cap, and the shapes that must stay silent. The other
two harnesses get the same gates, tested against a fake `mem`:
`bun ~/bin/tests/hint-test.mjs` and `python3 ~/bin/tests/hermes-plugin-test.py`.

`mem prior <failure text>` is the CLI behind the hook, and it is worth running by
hand when a command fails for the second time:

```
mem prior "fatal: unrecognized argument: --showuntrackedfiles"
  fix: Always pass `-uall` before trusting "clean" in this repo …
       (docs/learnings/2026-10-19-showuntrackedfiles-hides-worktree-files.md)
  seen 2x, last 2026-11-22 — session://pi/01a1fed9-…
```

It answers from two places, and precision is the whole design: a docs hit needs
either three words of the failure line still sitting together *with one specific
word among them*, or an identifier (`--showuntrackedfiles`, a path, a long
compound) that names at most six docs and appears in the entry's Symptom/Cause.
Overlap alone is not enough — `fatal: not a git repository` shares four words
with the TouchID lesson and is not about it. When nothing passes, it prints
nothing and exits 0, because a confidently wrong fix is worse than silence.

When no entry fits, the answer is a prior session's own summary: `mem prior`
searches the summaries (they are `scent` rows, `kind='summary'`) and quotes the
statement that carries the failure, with the section it came from and the
session anchor. Only the sections that describe a failure count — `What failed`,
`Gotchas`, `Dead ends`, and `What was tried` as the fallback — because a match
under `What worked` is a technique the session found, not this break. It prints
as `session:`, never `fix:`, and never alongside one: a summary is one session's
account, a lesson is a settled answer, and the hint must not blur the two.

## Two kinds of lesson, two homes

| Lesson | Home | Trigger |
|---|---|---|
| Agent conduct ("never force-push", "doas needs full paths") | inbox → distill | a tool failed, or the user corrected you |
| Domain knowledge ("`openFile` also delivers argv") | `<repo>/docs/learnings/` | the world surprised you while working |

Getting this wrong is the common failure: a platform quirk filed in the inbox
gets promoted to a rule nobody needs in context, and a conduct rule filed in
`docs/learnings/` is never read again. When in doubt ask: *would a future
session need this in order to behave, or in order to know a fact?*

**An empty result is not proof.** Empty `rg`/`grep`/`sqlite3` output means
the tool found nothing it could *see*: confirm it can read the file, and read a
store's source before designing around its schema. A missing `NIX_PATH`, a stale
`archive.db` and a redaction pattern all look like "no matches".

## The ladder

Capture is cheap and unconditional; promotion is where the work is. A candidate
is resolved only when it moves **up** a rung:

1. **`~/AGENTS.md` line** — always in context, costs tokens on every request.
   Only for what cannot be enforced. This file must not grow: moving a
   paragraph into a skill is part of the same edit.
2. **Skill** — guidance loaded only when its description routes to it. Anything
   longer than two sentences belongs here, not in AGENTS.md.
3. **Hook / extension** — deterministic, does not depend on the agent
   remembering: `.config/nix/pkgs/pi/extensions/*.ts` for pi, the opencode
   plugin, a hermes shell hook.
4. **Automation** — a nix module, a pre-commit hook, a step in `nr`.

Two rules of thumb: **seen twice → rung 3** (a repeating signature is a policy,
not a fact), and **AGENTS.md must not grow** (net-zero or smaller).

## Distilling

`mem distill` prints the inbox and the ladder. The procedure: read the inbox,
read `~/AGENTS.md`, `~/DECISIONS.md` and the skill descriptions so you do not
re-add what exists, cluster by *cause* rather than wording, pick a rung for each
cluster, present the plan as a table (signature → rung → file → change), apply
what was approved, then delete the processed lines (keep the header). Noise — a
transient network error, a typo fixed on the next call — is deleted with a note;
the inbox is a set of unresolved lessons, not a log.

The audit runs on a cadence, and decides nothing: `mem nightly` adds a
`distill --summary` stage (`--no-distill` opts out) so the report always says how
many candidates are waiting, how many are stale, and how many look like they
contradict an existing rule. The same counts ride in the session brief and in
the pi footer badge (`inbox 28 · 5 clash`), so a growing backlog is visible
without anyone remembering to ask. Promotion stays a human step — the night job
reports, it never edits `AGENTS.md` or deletes a candidate.

After changing `~/AGENTS.md`, a skill description or `~/DECISIONS.md`, run
`~/.config/nix/pkgs/pi/evals/run.sh`: a failure means the wording got worse.

## Watching the loop itself

`mem nightly` runs from launchd at 04:10 (`modules/darwin-agents.nix`) and writes
one file per night under `~/.local/share/agents/memory/reports/`, named for the
date (`2026-11-21.md`). Its stages run ingest → summarize → index → distill →
doctor: summarize before index, so the night's new summaries are `scent` rows
the failure trigger can quote the same night rather than the next. It exits 0 when only
`doctor` fails, on purpose — so the report's stage headings, not the exit code,
are the record. That is the failure mode this loop actually had: doctor failed
**20 of 26 nights** (always-loaded over budget, a skill out of step, a learnings
entry missing from the index) and nothing said so, because the report is a file
nobody reads. When a stage dies on 429/5xx, read the run log and probe the
endpoint before touching flags: retry/backoff belongs in the code, so a sweep
that aborts on the first error is a defect, not a concurrency setting.

Three readers now parse it:

- **The session brief** names a broken night job and the command that fixes it:
  `nightly: FAILED doctor (2026-11-21) — run `mem catchup``, or
  `nightly: 5d stale (...)`. A healthy report keeps the old, quiet line.
- **The footer badge** carries the short form from `mem brief --json`
  (`nightly.alarm` = `fail` or `5d`), decided in `bin/mem` so the threshold and
  its wording have one home. Healthy and empty inbox = no badge line at all.
  It is re-checked on `turn_end` while it is showing something (throttled to
  30 s), so an inbox drained by `mem distill` clears mid-session — the injected
  `<memory>` text still stays the session-start snapshot, because that is what
  the snapshot rule protects.
- **`mem doctor` fails** when the newest report is older than `NIGHTLY_STALE_DAYS`
  (2), which turns a dead agent red in `nr` and the pre-push hook within three
  days. A failing stage inside a fresh report only warns: today's run has not
  happened yet, so failing on it would cascade one bad night into a red week.

`mem catchup [--harness X] [--no-index]` is the repair a session may run:
ingest + index + doctor, never `summarize` (money) and never `distill` (a human
decision). It writes no report — a repair is not a record. Nothing runs it
automatically: a session-start job would race the 04:10 launchd run, spend
minutes, and make the brief, which must stay read-only at ~120 ms, a writer.

## The store's own history

The store is a git repo with a `sophrosyne` remote, and for five weeks nothing
committed it: on 2026-12-05 it held 241 uncommitted paths, 39 untracked nightly
reports, and a remote 40 days behind — so "one store, four readers" was true on
one machine only. `mem nightly` and `mem catchup` now commit it after writing the
report (`--no-commit` opts out), and `mem store-commit [--push]` does it by hand.

**The night job never pushes.** The remote is reached over ssh, so a push waits
on TouchID, and a launchd job that blocks on a human is worse than a stale
remote. `mem doctor` reports what is local-only — uncommitted paths and commits
ahead of the remote-tracking ref — and `mem store-commit --push` is the explicit
step, taken when someone is there to approve it.

## Principles have a status

`mem principles --generate` clustered 24 proposals on 2026-10-26 and then nothing
could record that one had been promoted, so the file could only be read whole or
regenerated whole — and neither happened. Each proposal now carries
`**Status**: proposed | promoted:<path> | rejected:<why>`:

```bash
mem principles --mark run-in-a-tty promoted:agent-skills/nix-updates/SKILL.md
mem principles --mark diagnose-urls rejected:covered-by-nix-updates
```

A regenerated file carries decided statuses forward by slug, and the count of
unreviewed proposals rides in the brief and in `mem doctor`, so the file is a
worklist with a size rather than a wall of text.

**Reading is the default.** A bare `mem principles` prints the newest file and
its split; `--generate` is the one that spends a model call (~$0.02) and
rewrites today's file. It refuses to do that when today's file already holds a
decision, because the model re-clusters the whole archive and renames every
cluster — `verify-effect-not-exit-code` comes back as
`verify-effects-not-exit-codes-remotely` — so slug-keyed carry matches nothing
and a reviewed worklist silently becomes a fresh one. Measured: statement
similarity cannot stand in for the slug (best-match lexical score across a
regenerated file runs 0.29-0.85 with no gap between paraphrase and coincidence),
so the guard is the fix and a regeneration is honestly a fresh pass.

## Per-harness wiring

| Harness | Reads | Captures | Answers a failure |
|---|---|---|---|
| pi | AGENTS.md + skills | `learnings-capture.ts`, `corrections-capture.ts` (both write the shared inbox) | `failure-hint.ts` at `turn_end` |
| omp | AGENTS.md + skills (same files as pi) | the same capture extensions, linked into `~/.config/omp/agent/extensions` by `omp.nix` (OMP's config root is `PI_CONFIG_DIR=.config/omp`, not `~/.omp`); `mem brief` is injected and its sessions are ingested as source `omp` | `failure-hint.ts` as `additionalContext`, before the next request |
| opencode | AGENTS.md from the working directory upward, `instructions:` in `opencode.jsonc`, skills, and `mem brief` via `~/.config/opencode/plugins/memory-brief/index.ts` (a per-session system-prompt snapshot, unchanged for the session's life) | `~/.config/opencode/plugins/memory-capture.js` | `~/.config/opencode/plugins/failure-hint.js`: `tool.execute.after` sees the failure, `session.hook("context")` appends the hint as a final user message (end of the cached prefix, not the system prompt) |
| hermes | skills (`~/.hermes/skills/dotfiles/`); it does **not** read AGENTS.md — `SOUL.md` and `~/.hermes/memories/` are its own | shell hook in `~/.hermes/config.yaml` (`post_tool_call`) | the `memory-hint` plugin (`transform_tool_result`), linked in by `modules/home/hermes.nix` and enabled by `services.hermes-agent.settings.plugins.enabled` in `hosts/accismus/configuration.nix` |
| osaurus | `~/AGENTS.md` | no hooks; a custom agent can run `mem` in its sandbox | no hook; a custom agent can run `mem prior` |

Two of those answer through a different mechanism than pi and omp, and the
mechanism is the whole reason the code differs:

- **opencode** has no hook that rewrites a tool result. It has two that together
  are the same thing: `tool.execute.after` (a shell command that exits non-zero
  *completes* in V2, with the code in `result.metadata.exit`) and
  `session.hook("context")`, which appends a user message at the end of
  `event.messages`. Append to `messages`, never to `system`: the system prompt
  is the cached prefix, and changing it re-bills the whole context as uncached
  input on the next request (measured 2026-12-19: one hint at 158k context
  cost $0.0157; the same one-shot flip Pi's `turn_end` custom message avoids).
  The hint is computed in the first and attached in the second, once.
- **hermes** has exactly one: `transform_tool_result` runs after
  `post_tool_call` and before the result enters context, and a plugin may
  replace the result string. A shell hook cannot use it — `post_tool_call`'s
  stdout JSON is parsed and then dropped, and `transform_tool_result` takes only
  a `str` return. So the plugin (`pkgs/hermes/plugins/memory-hint`, symlinked
  into `~/.hermes/plugins/` by `modules/home/hermes.nix`) appends the hint to
  the result itself. Enablement is nix-owned: activation deep-merges
  `services.hermes-agent.settings` into `~/.hermes/config.yaml` and a list
  **replaces** the list on disk, so `settings.plugins.enabled` in
  `hosts/accismus/configuration.nix` is the only place to add a plugin — a
  hand-edited entry is dropped at the next switch (and `hermes plugins enable`
  refuses outright: the install carries the `.managed` marker). Discovery runs
  once per process and the dashboard backend is long-lived, so the module also
  kickstarts it from `home.activation.hermesPluginRestart` — every switch
  restarts the backend, which is how a new plugin reaches desktop sessions.

The hermes hook lives in hermes' own (untracked) config, so it is machine-local
and has to be re-added elsewhere:

```yaml
# ~/.hermes/config.yaml
hooks:
  post_tool_call:
    - command: ~/bin/hermes-memory-hook   # reads the payload on stdin, exits 0 always
      timeout: 5
```

It must be approved once (`~/.hermes/shell-hooks-allowlist.json`, or the TTY
prompt, or `--accept-hooks`); `hermes hooks list` shows `✓ allowed`, and
`hermes hooks test post_tool_call --payload-file <json>` fires it by hand.

Skills are written in this repo, never through hermes' `skill_manage` tool: it
refuses a description over **60 characters** (`SKILL_PROMPT_DESC_LIMIT`, in
`agent/skill_utils.py`) and truncates longer ones in its index, which destroys
the routing signal our descriptions exist for — and it only sees
profile-scoped skills, so a shared one is "not found in active profile".

**A capture hook must key on the structured failure signal, never on the result
text.** hermes sends `status` (it already ran its own detector) plus
`error_message`; pi sends `isError`. Scanning the *output* for words like "exit
code" or "no such file" files successes as failures — our own docs are full of
those phrases, so a `read_file` of an AGENTS.md became a candidate. That is how
one session filed 26 lines, 11 of them successes. The hook may fall back to the
text scan only for a payload with no structured status at all
(`docs/learnings/2026-12-03-hermes-post-tool-call-status-is-authoritative.md`).

Concurrency: the inbox is one file with several writers, so `mem` takes an
exclusive `flock` around every append. Write it through `mem`, not with `>>`.
Tests: `bash ~/bin/tests/mem-test.sh` (fixtures under /tmp; never touches the
real inbox), and `bash ~/bin/tests/capture-test.sh` for the capture
heuristics — which lines are worth recording, which messages count as a
correction, and which hermes payloads are failures at all
(`hermes-hook-test.py`).
