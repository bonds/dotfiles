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

## References

Loaded only when you need the detail; this file keeps the routing rules.

- [The archive index (L1 over the log)](references/archive-index.md) — `archive.db` tables, `mem query`/`mem recall`, scent windows, `mem hot`.
- [Semantic recall](references/semantic-recall.md) — embeddings, `--mode hybrid`, score floors and the docs/turns budget split.
- [The session brief and recall on demand](references/brief-and-extensions.md) — `mem brief`, the four pi extensions, `mem prior` and its precision rules.
- [Nightly loop, store history, and principle status](references/nightly-store-principles.md) — `mem nightly`, `mem catchup`, commits/pushes, `mem principles`.
- [Per-harness wiring](references/harness-wiring.md) — how pi, omp, opencode, hermes and osaurus each read/capture/answer.
