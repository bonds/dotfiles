"""Paths, constants, and small shared helpers for the mem package."""

from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys


# The executable wrapper (bin/mem); nightly/catchup re-invoke it per stage.
LAUNCHER = pathlib.Path(__file__).resolve().parents[2] / "mem"


HOME = pathlib.Path.home()


def _xdg_data_home() -> pathlib.Path:
    """`$XDG_DATA_HOME`, or the XDG default `~/.local/share` when unset."""
    configured = os.environ.get("XDG_DATA_HOME")
    return pathlib.Path(configured) if configured else HOME / ".local" / "share"


# The store is agent-neutral data, not config and not cache, so it lives under
# XDG_DATA_HOME. MEMORY_DIR/MEM_DIR still win, which is what the tests use.
MEMORY_DIR = pathlib.Path(
    os.environ.get("MEMORY_DIR")
    or os.environ.get("MEM_DIR")
    or _xdg_data_home() / "agents" / "memory"
)


INBOX = MEMORY_DIR / "inbox.md"


DECISIONS = HOME / "DECISIONS.md"


# Recall sources, overridable so the test suite can point at fixtures.
PI_SESSIONS = pathlib.Path(os.environ.get("MEM_PI_SESSIONS", _xdg_data_home() / "pi" / "sessions"))


OMP_SESSIONS = pathlib.Path(os.environ.get("MEM_OMP_SESSIONS", _xdg_data_home() / "omp" / "sessions"))


OPENCODE_DB = pathlib.Path(os.environ.get("MEM_OPENCODE_DB", HOME / ".local" / "share" / "opencode" / "opencode.db"))


HERMES_DB = pathlib.Path(os.environ.get("MEM_HERMES_DB", HOME / ".hermes" / "state.db"))


OSAURUS_DB = pathlib.Path(os.environ.get("MEM_OSAURUS_DB", HOME / ".osaurus" / "activity" / "activity.sqlite"))


# pi and omp both write one `<ISO timestamp>_<uuid>.jsonl` per session, and OMP
# also drops a `changes.jsonl` inside each session's sidecar directory. Only the
# timestamped file is a session transcript; without this filter every OMP run
# would also archive a zero-turn session named `changes`.
SESSION_FILE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T.*\.jsonl$")


INBOX_HEADER = """# Learnings inbox

Candidates appended by every agent harness — pi and omp (`learnings-capture`
and `corrections-capture`), opencode and hermes hooks, or `mem inbox add` — when a
tool call failed, or when the user corrected the agent or stated a rule.

Run `mem distill` (or `/distill` in any harness) to cluster these and promote
each one up the ladder: AGENTS.md line -> skill -> hook/extension -> automation.
Then empty this file. Do not edit by hand: delete lines instead.
"""


LADDER = """\
Promotion ladder — a candidate is only resolved when it moves UP a rung:

  1. AGENTS.md line      a rule worth always having in context
  2. skill               a rule needed on demand, or detail AGENTS.md must not hold
  3. hook / extension    a rule that should not depend on the agent remembering
  4. automation          a script, so it cannot be forgotten at all

Seen twice -> rung 3. AGENTS.md must not grow: moving a paragraph into a skill
is part of the same edit. A correction that is really a fact about a project
belongs in that repo's docs/learnings/ instead (mem learn), not here."""


def die(msg: str, code: int = 1) -> "NoReturn":  # type: ignore[name-defined]
    print(f"mem: {msg}", file=sys.stderr)
    raise SystemExit(code)


def today() -> str:
    return dt.date.today().isoformat()


def now_stamp() -> str:
    return dt.datetime.now().strftime("%Y-%m-%d %H:%M")


def _rg_files(pattern: str, target: pathlib.Path, *, fixed: bool = False,
              ignore_case: bool = False) -> list[str]:
    """Paths under target whose text matches pattern: ripgrep if present, else a walk.

    A clean CI runner has no ripgrep, and a search that dies with
    FileNotFoundError is worse than the slower Python walk. `MEM_NO_RG=1`
    forces the fallback so the suite can exercise it on a machine that has rg.
    """
    rg = shutil.which("rg")
    if rg and not os.environ.get("MEM_NO_RG"):
        argv = [rg, "-l"]
        if ignore_case:
            argv.append("-i")
        if fixed:
            argv.append("-F")
        argv += ["--no-messages", "--", pattern, str(target)]
        proc = subprocess.run(argv, capture_output=True, text=True)
        if proc.returncode in (0, 1):
            # Sorted: rg's parallel walk order varies between calls, and a
            # recall that returns tied hits in a different order each time is
            # not idempotent (MCP clients retry).
            return sorted(line for line in proc.stdout.splitlines() if line.strip())
    flags = re.IGNORECASE if ignore_case else 0
    try:
        rx = re.compile(re.escape(pattern) if fixed else pattern, flags)
    except re.error:
        rx = re.compile(re.escape(pattern), flags)
    if target.is_file():
        paths = [target]
    elif target.is_dir():
        paths = sorted(p for p in target.rglob("*") if p.is_file())
    else:
        return []
    found = []
    for path in paths:
        try:
            text = path.read_text(errors="ignore")
        except OSError:
            continue
        if rx.search(text):
            found.append(str(path))
    return found


def _schedule(name: str, default: str) -> tuple[float, ...]:
    """A retry schedule from the environment: "5,15,45,120" -> four waits."""
    return tuple(float(x) for x in os.environ.get(name, default).split(",") if x.strip())


#
# The traversal half of provenance. The data was always there — proposals carry
# turn anchors, summaries carry a source digest, learnings carry symptom and
# cause — but nothing walked between them, so "show me the evidence for this rule"
# was a research project. Two directions here: a slug down to its sessions, and
# an anchor up to whatever cites it.

LEARNINGS = HOME / "docs" / "learnings"


def git_toplevel(start: pathlib.Path | None = None) -> pathlib.Path | None:
    try:
        out = subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            cwd=str(start or pathlib.Path.cwd()),
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None
    return pathlib.Path(out) if out else None


# The dotfiles repo has no .git in $HOME: it is a bare repo with two checkouts
# ($HOME applies and builds, ~/.local/share/dotfiles/worktree is where edits
# belong). `git rev-parse --show-toplevel` therefore fails from anywhere under
# $HOME that is not its own repo, which used to make `mem learn` from `~` die
# with "not inside a git repository". Fall back to the EDIT checkout — never
# $HOME, which is the apply tree: writing a learning there makes `nr` refuse to
# apply over the local edit. Restricted to a cwd under $HOME so that running
# `mem learn` from /tmp or an unrelated tree still fails loudly instead of
# silently filing the lesson in the dotfiles repo.
def dotfiles_edit_tree() -> pathlib.Path | None:
    """The dotfiles EDIT checkout, when this machine has one.

    $HOME is the apply tree `nr` builds; a write there is a local edit the guard
    refuses to apply over. The edit checkout is the tree that gets committed, so
    every writer resolves here first and falls back to $HOME only where the
    layout has no worktree (a plain checkout, or a fixture).
    """
    worktree = pathlib.Path(
        os.environ.get("MEM_DOTFILES_WORKTREE")
        or HOME / ".local" / "share" / "dotfiles" / "worktree"
    ).expanduser()
    return worktree if (worktree / "docs" / "learnings").is_dir() else None


def dotfiles_edit_checkout() -> pathlib.Path | None:
    cwd = pathlib.Path.cwd()
    if cwd != HOME and HOME not in cwd.parents:
        return None
    return dotfiles_edit_tree()


def learnings_root() -> pathlib.Path:
    if _DOC_ENV:
        return pathlib.Path(_DOC_ENV)
    # backfill-evidence writes here; the apply tree is not the place to write.
    tree = dotfiles_edit_tree()
    return tree / "docs" / "learnings" if tree else LEARNINGS


def _learnings_roots() -> tuple:
    """The applied learnings copy, and the edit checkout when it differs.

    `mem learn` writes to the edit checkout, which `nr` has not applied yet, so a
    walk of the applied copy alone sweeps that row out of the index on the next
    full run. Both are walked and `index_docs` keeps one row per doc id: the
    newer file wins, so an uncommitted edit beats the applied copy and an
    applied commit beats a checkout that has not pulled it.
    """
    built = HOME / "docs" / "learnings"
    tree = dotfiles_edit_tree()
    edit = tree / "docs" / "learnings" if tree else None
    if edit and edit != built:
        return (("learnings", built), ("learnings", edit))
    return (("learnings", built),)


# MEM_DOCS points the curated search at a fixture, the same way MEMORY_RAW does.
_DOC_ENV = os.environ.get("MEM_DOCS")


DOC_ROOTS = (
    (("docs", pathlib.Path(_DOC_ENV)),) if _DOC_ENV else (
        *_learnings_roots(),
        ("plans", HOME / "docs" / "plans"),
        ("decisions", HOME / "DECISIONS.md"),
    )
)


def _words(q: str) -> list[str]:
    return [w.lower() for w in re.findall(r"[A-Za-z0-9_./:@+-]+", q)]


def _matches(text: str, words: list[str]) -> bool:
    low = text.lower()
    return all(w in low for w in words)


def _snippet(text: str, words: list[str], width: int = 150) -> str:
    flat = " ".join(text.split())
    low = flat.lower()
    pos = min((low.find(w) for w in words if w in low), default=0)
    start = max(0, pos - width // 3)
    out = flat[start : start + width]
    return ("…" if start else "") + out + ("…" if start + width < len(flat) else "")


#
# Capture is ingestion, not interception. Every harness already records what a
# proxy would have captured: the system prompt, the tool schemas, token counts,
# cost. So the archive is built by reading those stores, normalising each
# message into a content-addressed record, and keeping a derived per-session
# turn log that points at them.
#
# The archive is the system of record because the stores are not durable: pi's
# session files rotate, opencode and hermes compact in place, osaurus prunes
# activity rows. Copying out, with our own integrity story, is the whole point —
# hence the hash chain over each session's turns.

RAW_DIR = pathlib.Path(os.environ.get("MEMORY_RAW") or MEMORY_DIR.parent / "raw")


GENESIS = "mem-archive-v1"


# Where the importer records that it RAN, as opposed to what it changed. The
# archive is a git repo whose clean `git status` doubles as an idempotence check,
# so a no-op ingest deliberately leaves its state files untouched (see
# _finish_ingest) — which means a harness state's `updated` stamp only says when
# the archive last *changed*. A harness nobody has used for a few days therefore
# looks stale to `mem doctor` even though the nightly run succeeds (2026-11-20:
# opencode reported 3d old while every nightly reported "522 unchanged"). This
# file lives outside the archive, so writing it on every run is free.
RUN_STATE = RAW_DIR.parent / "state" / "ingest-runs.json"


#
# No index. Measured on the real archive: an `rg` sweep of 51,536 files takes
# ~1.1 s, and the digest -> location map builds in 0.32 s, so archive recall is
# ~1.4 s end to end. An FTS table would cut that to tens of milliseconds and add
# a rebuild step and a staleness class for a query an agent runs a few times a
# session. The scan is ~15 s at 2 GB — that is the point to revisit, and it is
# the same trigger as packing.

_MESSAGES = RAW_DIR / "messages"


#
# Keyword recall cannot answer "where did we work out the thing that holds a
# file across processes" when the session said "flock". Vectors can — and the
# corpus is small enough that a flat scan IS the index: ~1200 turns at 1024
# dims is 2.4 MB of float16, read in milliseconds. So no vector database, no
# daemon, no second store: one SQLite table beside the archive (outside its git
# repo) keyed by the same digests everything else already uses.
#
# Embeddings come from an OpenAI-compatible endpoint — Deep Infra's bge-m3 at
# $0.01/M tokens, using the key pi already has. Two escape hatches keep it
# honest: MEM_EMBED_CMD runs a local model (or the test stub) with the texts as
# a JSON array on stdin, and NO key at all degrades to keyword search with a
# message instead of an error. The index is derived data: it can always be
# rebuilt from the archive, which is the system of record.

INDEX_DIR = pathlib.Path(os.environ.get("MEM_INDEX_DIR") or RAW_DIR.parent / "index")


INDEX_DB = INDEX_DIR / "semantic.db"


# The structural half of the same derived layer: sessions, turns, edges and an
# FTS5 table over the turn text. Local and rebuildable, so it lives next to the
# vectors rather than inside the archive's git repo.
ARCHIVE_DB = INDEX_DIR / "archive.db"


EMBED_MODEL = os.environ.get("MEM_EMBED_MODEL", "BAAI/bge-m3")


EMBED_URL = os.environ.get("MEM_EMBED_URL", "https://api.deepinfra.com/v1/openai/embeddings")


EMBED_BATCH = 64


# A resolver can be down for minutes, not seconds: on 2026-12-06 four attempts
# inside 14 s all failed with EAI_NONAME and the night lost its vector stage
# while the same call two minutes later embedded fine. ~3 minutes of schedule,
# env-tunable so the test can prove the loop without sleeping through it.
EMBED_BACKOFF = _schedule("MEM_EMBED_BACKOFF", "5,15,45,120")


# A cold build is one request per batch and the endpoint's latency dominates:
# four at a time turns an hour into minutes. Insertion still happens in order.
EMBED_JOBS = 4


# ~300 tokens. A long turn is mostly tool output, and its tail dilutes the
# vector rather than describing the turn.
EMBED_CHARS = 1200


# What the index stores per hit: enough for a snippet, not the whole turn.
SNIPPET_CHARS = 240


# Short messages ("let me check", "done") embed to a vector that is close to
# every query, and they crowded the top of every ranking in testing. Recall
# wants passages, so the index keeps only passages.
MIN_UNIT_CHARS = 60


# Vectors are quantised to int8. At 53k turns that is 54 MB instead of 216 MB,
# and a cosine over normalised int8 loses ~1% — invisible at the top of a
# ranking, which is all recall reads.
VECTOR_CODEC = "i8"


# `recall --days` goes to a year, and a session the index never embedded cannot
# answer any of it: two July sessions sat behind a 90-day window while keyword
# search found them, so semantic answered "nothing" for a year-old question.
# One year matches the widest recall window instead of silently halving it.
INDEX_DAYS = 365


# bge-m3 compresses similarity into ~0.5-0.7, so the floor is calibrated, not
# guessed: known-good queries top out at 0.62-0.66 and their junk tail sits at
# 0.55-0.58. Keep an absolute floor and nothing far behind the best hit, so a
# weak query still answers with its own best passage instead of nothing.
SEMANTIC_MIN_SCORE = 0.55


SEMANTIC_MARGIN = 0.06


# ...but never above this, or a near-verbatim top match (0.81) would pull the
# relative floor past every other relevant passage (0.65).
SEMANTIC_FLOOR_CAP = 0.64


#
# The only command in `mem` that touches the network. Everything else is files.
#
# Design notes from the phase-4 spike (8 substantial sessions, 10 trivial ones):
#   - anchors work: every [turn-N] the model emitted resolved, across 8 sessions
#   - shortening the transcript is lossy, not free: a 4,121-turn session
#     summarized its first portion and never saw the rest, so long sessions are
#     chunked and then consolidated
#   - the model *does* decline: 4 of 10 trivial sessions came back
#     `NO DURABLE LESSONS`, so "no lesson inflation" is enforceable
#   - turn count is a weak triage signal, since 6 of those 10 short sessions held
#     something real. Send sessions; let the model decline.
#   - 900 output tokens truncated most summaries; 1500 is the floor.

SUMMARIES = MEMORY_DIR / "summaries"


MESSAGE_CHARS = 1_400


def stored_digest(path: pathlib.Path) -> str:
    if not path.exists():
        return ""
    for line in path.read_text().splitlines()[:12]:
        if line.startswith("source_digest:"):
            return line.split(":", 1)[1].strip()
        if line.startswith("---") and line != "---":
            continue
    return ""


#
# Phase 5's first half, deliberately the cheap half: cluster the summaries by
# signals that already exist in the archive (the edges), then let a model
# articulate principles only inside those clusters. Clustering 1,045 summaries
# in one call gives mush; clustering by what the sessions actually touched is
# deterministic, reproducible, and hands each candidate its evidence set.
#
# Nothing here writes to a skill or AGENTS.md. Output is a proposal document for
# review — the plan's highest hard rule.

PRINCIPLES = MEMORY_DIR / "principles"


_STOPWORDS = {
    "the", "and", "that", "with", "from", "this", "will", "when", "then", "than",
    "into", "must", "should", "never", "always", "before", "after", "which",
    "there", "their", "them", "they", "have", "been", "being", "does", "does",
    "your", "yours", "only", "also", "just", "like", "make", "makes", "made",
    "such", "some", "each", "over", "under", "more", "most", "very", "what",
    "where", "while", "without", "within", "would", "could", "about", "because",
}


#
# The archive is worth its nightly rebuild only if sessions reach for it, and
# until `brief` gained the archive line nothing in a session's context said it
# did. This measures that claim: the per-harness query the skill documents,
# stored per run so the next reading has something to compare against. Monthly
# from launchd (org.nixos.mem-recheck) with a notification, because a number
# nobody looks at cannot tell "the brief is working" from "the brief is read
# and ignored".

RECHECK_LOG = RAW_DIR.parent / "state" / "recheck.jsonl"


# Every search, whoever made it: an agent's `mem recall`, a hook's `mem prior`,
# a `mem query`. The archive can only show the first — a hook's subprocess never
# becomes a turn, and opencode's hint is pushed onto the request's system array,
# which is not stored — so this file is the only place a hook's firing is
# visible. `recheck` reads it.
QUERY_LOG = RAW_DIR.parent / "state" / "queries.jsonl"


# The agent runs on the 1st; a month plus a few days of slack before the brief
# starts saying the reading is overdue (a missed wake, a vacation).
RECHECK_STALE_DAYS = 35


def log_query(cmd: str, hit: bool, **fields) -> None:
    """One line per search. A failed write must never fail the search."""
    try:
        QUERY_LOG.parent.mkdir(parents=True, exist_ok=True)
        record = {"ts": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
                  "cmd": cmd, "hit": bool(hit), **fields}
        with open(QUERY_LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(record, sort_keys=True) + "\n")
    except OSError:
        pass


#
# The maintenance loop, so staleness is self-correcting rather than remembered.
# Every step is a subprocess of this same script: it isolates a failure to one
# stage instead of aborting the run, and it keeps `die()`'s SystemExit out of a
# pipeline that must always finish by writing a report.
#
# What it may write: the archive and the curated store. Never AGENTS.md, a skill
# or a hook — that rule does not change because the caller is a scheduler.

REPORTS = MEMORY_DIR / "reports"


NIGHTLY_HARNESSES = ("pi", "omp", "opencode", "hermes", "osaurus")


# A night job that stopped firing looks exactly like one with nothing to do, so
# the age of the newest report is the only evidence the loop still runs. One day
# is normal: the report is written after the check that reads it.
NIGHTLY_STALE_DAYS = 2


#
# The curated store is a git repo with a remote, and nothing ever committed it:
# on 2026-12-05 it held 241 uncommitted paths and its sophrosyne remote was 40
# days behind, so the "one store, four readers" invariant was true on one
# machine only. The night job is the one place that can close that loop without
# a session having to remember. It pushes with ssh in BatchMode: a key that is
# in the agent pushes, a key that is not fails in a second instead of popping a
# TouchID prompt into the night. A failed push is reported, not fatal, and
# `mem doctor` carries the unpushed count to the next morning.
STORE_REMOTE = os.environ.get("MEM_STORE_REMOTE", "sophrosyne")


STORE_DIRTY_WARN_DAYS = 3


BATCH_SSH = "ssh -o BatchMode=yes -o ConnectTimeout=10"


# A curated thread is a saved reading of the graph: a root, why it matters, and
# any missing links a human has verified. It lives as Markdown beside the inbox
# so it is inspectable with `cat`, not hidden in the app.
THREADS = MEMORY_DIR / "threads"


_ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
