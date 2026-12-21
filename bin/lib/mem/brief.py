"""The session-start memory block."""

from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import re
import sqlite3

from .core import (
    ARCHIVE_DB,
    HOME,
    INBOX,
    INDEX_DB,
    NIGHTLY_STALE_DAYS,
    RECHECK_STALE_DAYS,
    REPORTS,
)
from .distill import distill_stats
from .nightly import report_status
from .principles import principles_summary
from .recheck import recheck_last


#
# Session-start context for a harness: what this repo already knows, and what
# is waiting to be distilled. The harness injects it into every session's
# system prompt, so it must be local, deterministic and fast — no network, no
# archive scan, no judgment. Everything here is a count or a title that already
# exists on disk; the value is that the model stops re-deriving them.

BRIEF_MAX_CHARS = 1400


BRIEF_MAX_LEARNINGS = 8


BRIEF_TITLE_CHARS = 96


_BRIEF_ENTRY = re.compile(r"^- \[(\d{4}-\d{2}-\d{2})\s*[—–-]\s*(.+?)\]\(([^)]+)\)")


_INBOX_LINE = re.compile(r"^- \[(\d{4}-\d{2}-\d{2}) ")


def brief_repo_root(start: pathlib.Path):
    """The repo a session works in: the nearest ancestor holding `.git`."""
    cur = start
    for _ in range(40):
        if (cur / ".git").exists():
            return cur
        if cur.parent == cur:
            return None
        cur = cur.parent
    return None


def brief_dotfiles_fallback(start: pathlib.Path):
    """`$HOME` has no `.git` (bare repo), but its docs live in the edit checkout."""
    worktree = pathlib.Path(
        os.environ.get("MEM_DOTFILES_WORKTREE") or HOME / ".local/share/dotfiles/worktree"
    )
    if start != HOME and HOME not in start.parents:
        return None
    return worktree if (worktree / "docs" / "learnings").is_dir() else None


def brief_learnings(root: pathlib.Path) -> list:
    """Index entries from `<repo>/docs/learnings/README.md`, newest first."""
    try:
        text = (root / "docs" / "learnings" / "README.md").read_text(errors="replace")
    except OSError:
        return []
    entries = []
    for line in text.splitlines():
        match = _BRIEF_ENTRY.match(line.strip())
        if not match:
            continue
        date, title, path = match.groups()
        entries.append({"date": date, "title": title.strip(), "file": path})
    entries.sort(key=lambda e: (e["date"], e["title"]), reverse=True)
    return entries


def brief_inbox() -> dict:
    try:
        lines = INBOX.read_text(errors="replace").splitlines()
    except OSError:
        return {"count": 0, "oldest_days": None}
    dates = [m.group(1) for m in (_INBOX_LINE.match(line) for line in lines) if m]
    if not dates:
        return {"count": 0, "oldest_days": None}
    try:
        oldest = dt.date.fromisoformat(min(dates))
    except ValueError:
        return {"count": len(dates), "oldest_days": None}
    return {"count": len(dates), "oldest_days": (dt.date.today() - oldest).days}


def brief_freshness() -> dict:
    """Last nightly report and index build, as ages in days."""
    out = {"last_report": None, "report_days": None, "report_ok": None,
           "report_failed": [], "alarm": None, "index_built": None, "index_days": None,
           "recheck_days": None}
    try:
        reports = sorted(p.stem for p in REPORTS.glob("*.md"))
    except OSError:
        reports = []
    if reports:
        out["last_report"] = reports[-1]
        try:
            out["report_days"] = (dt.date.today() - dt.date.fromisoformat(reports[-1])).days
        except ValueError:
            pass
        status = report_status(REPORTS / f"{reports[-1]}.md")
        out["report_ok"] = status["ok"]
        out["report_failed"] = status["failed"]
        # The short form a footer can afford, decided here so the threshold and
        # its wording have one home rather than one per harness.
        days = out["report_days"]
        if status["failed"]:
            out["alarm"] = "fail"
        elif days is not None and days > NIGHTLY_STALE_DAYS:
            out["alarm"] = f"{days}d"
    if INDEX_DB.exists():
        # Read-only on purpose: `open_index(create=False)` still creates its
        # tables, and drops them when the codec changed. A brief is injected
        # into every session and must never rebuild the index it is describing.
        try:
            con = sqlite3.connect(f"file:{INDEX_DB}?mode=ro", uri=True)
            try:
                meta = dict(con.execute("select k, v from meta"))
            finally:
                con.close()
        except (sqlite3.Error, OSError):
            meta = {}
        built = meta.get("built")
        if built:
            out["index_built"] = built[:10]
            try:
                out["index_days"] = (dt.date.today() - dt.date.fromisoformat(built[:10])).days
            except ValueError:
                pass
    # The monthly reading is a launchd run and a notification, and a
    # notification can be missed. Its age belongs in the one place every
    # session reads, so an overdue check says so instead of waiting to be
    # remembered.
    last = recheck_last()
    if last and last.get("ts"):
        try:
            stamp = dt.datetime.fromisoformat(str(last["ts"]))
            out["recheck_days"] = (dt.datetime.now(dt.timezone.utc) - stamp).days
        except ValueError:
            pass
    return out


def brief_repo_name(root: pathlib.Path) -> str:
    """A name a human recognises: the edit checkout is `dotfiles`, not `worktree`."""
    if root.name in ("worktree", "bare") and root.parent.name == "dotfiles":
        return "dotfiles"
    return root.name


def brief_archive() -> dict | None:
    """The archive index's size — the surface `mem query` reads.

    Printed in the brief because the closed loop is otherwise invisible: the
    schema card lives behind `mem query` with no argument and the skill that
    documents it only loads when something already went wrong. Measured over
    1,279 archived sessions, 9 ran a `mem query`/`recall`/`prior`/`show`.
    """
    if not ARCHIVE_DB.exists():
        return None
    try:
        con = sqlite3.connect(f"file:{ARCHIVE_DB}?mode=ro", uri=True, timeout=5)
        try:
            sessions = con.execute("select count(*) from sessions").fetchone()[0]
            turns = con.execute("select count(*) from turns").fetchone()[0]
        finally:
            con.close()
    except (sqlite3.Error, OSError):
        return None
    return {"sessions": sessions, "turns": turns}


def brief_text(cwd: pathlib.Path, repo, learnings: list, inbox: dict, fresh: dict,
               distill: dict, principles: dict | None = None,
               archive: dict | None = None) -> str:
    lines = []
    if repo is not None:
        lines.append(f"repo: {brief_repo_name(repo)} ({repo})")
        if learnings:
            shown = learnings[:BRIEF_MAX_LEARNINGS]
            more = f", {len(learnings) - len(shown)} older" if len(learnings) > len(shown) else ""
            lines.append(f"docs/learnings: {len(learnings)} entr"
                         f"{'y' if len(learnings) == 1 else 'ies'}{more}, newest first")
            for entry in shown:
                lines.append(f"- {entry['date']} — {entry['title'][:BRIEF_TITLE_CHARS]}")
        else:
            lines.append("docs/learnings: none yet — `learning` writes one when you find a trap")
    else:
        lines.append(f"no git repository at {cwd} — no repo learnings to show")

    # The archive is the one store a session cannot see into without a verb, so
    # the brief carries its shape and one working example. Tables and verbs are
    # the whole interface: `mem query` with no argument prints the schema card.
    if archive:
        lines.append(
            f"archive: {archive['sessions']:,} sessions / {archive['turns']:,} turns — "
            "`mem query \"select session,ts,dst from edges where kind='error' "
            "and dst like '%x%'\"`; tables: sessions turns edges scent docs; "
            "`mem recall <q> --mode hybrid`; `mem show <anchor>` = the verbatim turn; "
            "`mem hot` = the questions you repeat"
        )
        days = fresh.get("recheck_days")
        if days is not None and days > RECHECK_STALE_DAYS:
            lines.append(f"recheck: last archive-use reading {days}d ago — `mem recheck`")

    if inbox["count"]:
        age = f", oldest {inbox['oldest_days']}d" if inbox["oldest_days"] is not None else ""
        # The audit's counts belong here, not behind a second command: "5
        # contradicting" is what to read first, and a backlog with no numbers
        # reads as somebody else's problem.
        extra = []
        if distill.get("contradicting"):
            extra.append(f"{distill['contradicting']} contradicting")
        if distill.get("covered"):
            extra.append(f"{distill['covered']} already covered")
        if distill.get("stale"):
            extra.append(f"{distill['stale']} stale")
        tail = f"; {', '.join(extra)}" if extra else ""
        lines.append(
            f"inbox: {inbox['count']} candidate(s){age}{tail} — `mem distill` promotes them"
        )
    else:
        lines.append("inbox: empty")

    # Quiet when there is nothing to decide, and a count rather than a file when
    # there is: the proposals were generated once and never reviewed, so the only
    # useful thing to say is how many are still waiting.
    if principles and principles.get("proposed"):
        age = f" ({principles['days']}d)" if principles.get("days") is not None else ""
        lines.append(f"principles: {principles['proposed']} unreviewed{age} "
                     "— `mem principles --mark <slug> promoted:<path>`")

    if fresh["last_report"]:
        age = f" ({fresh['report_days']}d ago)" if fresh["report_days"] is not None else ""
        failed = fresh.get("report_failed") or []
        days = fresh["report_days"]
        # A stale or failing night job is the one thing a session should say out
        # loud: everything else in this block is a snapshot of healthy state.
        if fresh.get("alarm"):
            why = f"FAILED {', '.join(failed[:2])}" if failed else f"{days}d stale"
            lines.append(f"nightly: {why} ({fresh['last_report']}) — run `mem catchup`")
        else:
            lines.append(f"nightly: last report {fresh['last_report']}{age}")
    else:
        lines.append("nightly: no report yet")
    if fresh["index_built"]:
        age = f" ({fresh['index_days']}d old)" if fresh["index_days"] is not None else ""
        lines.append(f"semantic index: built {fresh['index_built']}{age}")

    text = "\n".join(lines)
    if len(text) > BRIEF_MAX_CHARS:
        text = text[: BRIEF_MAX_CHARS - 1].rstrip() + "…"
    return text


def cmd_brief(args) -> int:
    cwd = pathlib.Path(args.cwd or os.getcwd()).resolve()
    repo = brief_repo_root(cwd) or brief_dotfiles_fallback(cwd)
    learnings = brief_learnings(repo) if repo is not None else []
    inbox = brief_inbox()
    fresh = brief_freshness()
    distill = distill_stats()
    archive = brief_archive()
    text = brief_text(cwd, repo, learnings, inbox, fresh, distill, principles_summary(), archive)
    if args.json:
        print(json.dumps({
            "cwd": str(cwd),
            "repo": brief_repo_name(repo) if repo is not None else None,
            "repo_root": str(repo) if repo is not None else None,
            "learnings": learnings[:BRIEF_MAX_LEARNINGS],
            "learning_count": len(learnings),
            "inbox": inbox,
            "distill": distill,
            "principles": principles_summary(),
            "nightly": fresh,
            "archive": archive,
            "text": text,
        }, indent=2))
        return 0
    print(text)
    return 0
