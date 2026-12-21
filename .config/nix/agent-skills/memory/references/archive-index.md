# The archive index (L1 over the log)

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
