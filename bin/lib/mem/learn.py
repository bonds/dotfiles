"""Writing docs/learnings entries and reading DECISIONS.md."""

from __future__ import annotations

import pathlib
import re
import sys

from .archive import refuse_secrets
from .archive_db import index_doc_file
from .core import DECISIONS, die, dotfiles_edit_checkout, git_toplevel, today


def slugify(text: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    return re.sub(r"-{2,}", "-", s)[:60] or "lesson"


def cmd_learn(args) -> int:
    repo = pathlib.Path(args.repo).expanduser() if args.repo else git_toplevel()
    if repo is None:
        repo = dotfiles_edit_checkout()
    if repo is None:
        die(
            "not inside a git repository, so there is nowhere for this to live — "
            "pass --repo DIR for a repo elsewhere, or use `mem inbox add` for an "
            "agent-behaviour lesson"
        )
    # Scan every field, not just --fix: a credential usually arrives in the
    # symptom ("curl -H 'Authorization: Bearer …' failed"), and a learnings
    # entry is a committed markdown file in a public repo.
    refuse_secrets(
        " ".join([args.title, args.symptom, args.cause, args.fix, " ".join(args.see or [])]),
        getattr(args, "allow_secret", False),
        "this entry",
    )
    learnings = repo / "docs" / "learnings"
    if not learnings.is_dir():
        die(f"{learnings} does not exist — create it (with a README.md index) or pass --repo")
    slug = slugify(args.slug or args.title)
    path = learnings / f"{today()}-{slug}.md"
    if path.exists() and not args.force:
        die(f"{path.relative_to(repo)} already exists (use --force to overwrite)")
    body = f"""# {args.title}

**Date:** {today()}

## Symptom

{args.symptom}

## Cause

{args.cause}

## Fix

{args.fix}
"""
    # Provenance on the write path: an entry that records the session it came
    # from can be checked later, and one that does not has to be re-derived by
    # search. `mem why <slug>` walks these anchors; backfill-evidence retrofits
    # them for entries written before this existed.
    if args.evidence:
        body += "\n## Evidence\n\n" + "\n".join(f"- `{a}`" for a in args.evidence) + "\n"
    if args.see:
        body += "\n## See also\n\n" + "\n".join(f"- {s}" for s in args.see) + "\n"
    path.write_text(body, encoding="utf-8")
    # Findable now, not at the next nightly: the session that learned the lesson
    # is usually the next one to ask for it.
    index_doc_file(path)
    index = learnings / "README.md"
    entry = f"- [{today()} — {args.title}]({path.name})"
    if index.exists():
        text = index.read_text(encoding="utf-8")
        if path.name not in text:
            if not text.endswith("\n"):
                text += "\n"
            if "## Entries" not in text:
                text += "\n## Entries\n\n"
            index.write_text(text + entry + "\n", encoding="utf-8")
    else:
        index.write_text(
            f"# Learnings\n\nDomain lessons: symptom / cause / fix, one per file.\n\n## Entries\n\n{entry}\n",
            encoding="utf-8",
        )
    print(f"mem: wrote {path.relative_to(repo)}")
    print(f"mem: indexed in {(index.relative_to(repo))}")
    return 0


def cmd_decisions(_args) -> int:
    if not DECISIONS.exists():
        die(f"no {DECISIONS}")
    sys.stdout.write(DECISIONS.read_text(encoding="utf-8"))
    return 0
