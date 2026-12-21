"""Inbox capture, dedupe signatures, and candidate listing."""

from __future__ import annotations

import fcntl
import os
import pathlib
import re
import sys

from .archive import refuse_secrets
from .core import (
    _DOC_ENV,
    _STOPWORDS,
    INBOX,
    INBOX_HEADER,
    MEMORY_DIR,
    die,
    dotfiles_edit_checkout,
    git_toplevel,
    learnings_root,
    now_stamp,
)


def append_locked(line: str) -> bool:
    """Append one line to the inbox under an exclusive lock.

    flock, not a read-then-write race: several harnesses write this file, and a
    half-written line would corrupt the one thing every agent reads. Returns
    False when the same text is already present (the inbox is a set of
    unresolved lessons, not a log).
    """
    MEMORY_DIR.mkdir(parents=True, exist_ok=True)
    body = line.rstrip("\n")
    with open(INBOX, "a+", encoding="utf-8") as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        try:
            fh.seek(0)
            existing = fh.read()
            # Whole-line identity, not a substring test: "parallel line 1" is a
            # substring of "parallel line 11", and a substring dedupe silently
            # swallowed the shorter lesson.
            if any(ln.rstrip() == body for ln in existing.splitlines()):
                return False
            # The header is written INSIDE the lock: two harnesses capturing
            # their first lesson at the same moment must not both create the
            # file, the second truncating the first one's line.
            if not existing.strip():
                fh.write(INBOX_HEADER + "\n")
            fh.write(body + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
    return True


_STAMP_RE = re.compile(r"^- \[\d{4}-\d{2}-\d{2} \d{2}:\d{2}\]\s*")


# Session metadata, in either shape: `— ~ — session <id>` (a harness that could
# not name itself) or the anchor `— session://<harness>/<id>`. Both are metadata,
# and both must go or the same lesson captured twice never dedupes. Not anchored
# to `$`: a capture hook appends its dedupe tag *after* the session, and the old
# `$` meant hook lines never deduped across sessions at all.
_SESSION_RE = re.compile(r"\s*—\s*(?:~\s*—\s*session\s+\S+|session://\S+|session\s+\S+)")


_KIND_RE = re.compile(r"^[a-z-]+(?:\s+x\d+)?\s+—\s*", re.IGNORECASE)


_WORD_RE = re.compile(r"[a-z0-9][a-z0-9.+-]*")


# Two captures of the same lesson are one candidate. The rarity sum is what makes
# that decidable: a candidate shares "file", "error" and "command" with half the
# corpus, but the words that actually name the trap appear in one entry.
LEARNINGS_MATCH_SCORE = 1.3


def candidate_signature(line: str) -> str:
    """What a candidate *says*, with the parts that always differ removed.

    The stamp and the session id are metadata. `append_locked` compares whole
    lines, so it can only ever match a byte-identical repeat: the same failure
    captured a week later, or by another harness, carries a different minute and
    a different session and lands as a second candidate. This is the key the
    inbox set was always meant to be compared on.
    """
    body = _SESSION_RE.sub("", _STAMP_RE.sub("", line.strip()))
    body = _KIND_RE.sub("", body).lower()
    return " ".join(_WORD_RE.findall(body))


def _signal_words(text: str) -> set:
    return {word for word in _WORD_RE.findall(text.lower())
            if len(word) >= 2 and word not in _STOPWORDS and not word.isdigit()}


def learning_corpus() -> list:
    """(slug, text) for every docs/learnings entry this capture can see.

    Three roots, because the tracked tree is materialised three times: the repo
    the session is in, the dotfiles edit checkout (where `learning` writes), and
    `learnings_root()`. An explicit MEM_DOCS wins outright — a fixture is a
    corpus, and mixing it with the real one would make the tests depend on what
    this machine happens to have learned.
    """
    if _DOC_ENV:
        roots = [pathlib.Path(_DOC_ENV)]
    else:
        roots = []
        for root in (git_toplevel(), dotfiles_edit_checkout()):
            if root is not None:
                roots.append(root / "docs" / "learnings")
        roots.append(learnings_root())
    seen = {}
    for root in roots:
        if not root.is_dir():
            continue
        for path in sorted(root.glob("*.md")):
            if path.name == "README.md" or path.stem in seen:
                continue
            try:
                seen[path.stem] = path.read_text(errors="replace")
            except OSError:
                continue
    return list(seen.items())


def learnings_already_say(text: str) -> str | None:
    """The slug of a learnings entry that already records this, or None.

    A capture arrives as a raw symptom ("jq: error … null cannot be matched"),
    so it will never share a title with the entry it duplicates. Shared rare
    vocabulary is the signal: score each entry by summed inverse document
    frequency of the words it has in common, and require at least two of them.
    """
    corpus = learning_corpus()
    if not corpus:
        return None
    wanted = _signal_words(text)
    if len(wanted) < 2:
        return None
    docs = {}
    df = {}
    for slug, body in corpus:
        words = _signal_words(body)
        docs[slug] = words
        for word in words:
            df[word] = df.get(word, 0) + 1
    best_score, best_slug = 0.0, None
    for slug, words in docs.items():
        shared = wanted & words
        if len(shared) < 2:
            continue
        score = sum(1.0 / df[word] for word in shared if word in df)
        if score > best_score:
            best_score, best_slug = score, slug
    return best_slug if best_score >= LEARNINGS_MATCH_SCORE else None


def cmd_inbox_add(args) -> int:
    text = " ".join(args.text).strip()
    if not text:
        die("inbox add needs some text", 2)
    refuse_secrets(text, getattr(args, "allow_secret", False), "this candidate")
    line = f"- [{now_stamp()}] {args.kind} — {text}"
    if args.session:
        harness = (getattr(args, "harness", None) or "").strip()
        if harness:
            # A resolvable pointer, not a dead end: `mem why session://…` opens
            # the session and `mem show` the turn. The old form truncated the id
            # to eight characters, which nothing could look up.
            line += f" — session://{harness}/{args.session}"
        else:
            line += f" — ~ — session {args.session}"
    if not getattr(args, "allow_dup", False):
        signature = candidate_signature(line)
        for existing in inbox_candidates():
            if candidate_signature(existing) == signature:
                print("mem: already in the inbox (same lesson, different stamp)",
                      file=sys.stderr)
                return 1
        # The other half of the boundary. A candidate that the repo has already
        # written down is not an unresolved lesson — this session filed the
        # jq-null trap as a candidate one minute after writing its entry, and
        # `distill` would have presented it as new.
        known = learnings_already_say(text)
        if known:
            print(f"mem: already learned — docs/learnings/{known} records this "
                  "(pass --allow-dup if it is a different lesson)", file=sys.stderr)
            return 1
    if append_locked(line):
        print(f"mem: captured ({args.kind})")
        return 0
    print("mem: already in the inbox", file=sys.stderr)
    return 1


def inbox_candidates() -> list[str]:
    if not INBOX.exists():
        return []
    return [ln for ln in INBOX.read_text(encoding="utf-8").splitlines() if ln.startswith("- [")]


def cmd_inbox_show(_args) -> int:
    if not INBOX.exists():
        print(f"mem: no inbox yet at {INBOX}")
        return 0
    sys.stdout.write(INBOX.read_text(encoding="utf-8"))
    return 0
