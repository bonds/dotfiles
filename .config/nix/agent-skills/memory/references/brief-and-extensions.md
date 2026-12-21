# The session brief and recall on demand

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
