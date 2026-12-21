# Nightly loop, store history, and principle status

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
