"""Health checks for the memory store and agent setup."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import shutil
import sqlite3
import subprocess

from .archive_db import doc_candidates, open_archive
from .brief import (
    brief_dotfiles_fallback,
    brief_freshness,
    brief_inbox,
    brief_learnings,
    brief_repo_root,
    brief_text,
)
from .core import (
    ARCHIVE_DB,
    HOME,
    MEMORY_DIR,
    NIGHTLY_STALE_DAYS,
    RAW_DIR,
    REPORTS,
    RUN_STATE,
    STORE_REMOTE,
    SUMMARIES,
    stored_digest,
)
from .distill import distill_stats
from .nightly import (
    archive_dirty_paths,
    archive_is_repo,
    archive_last_commit_age,
    archive_unpushed,
    report_status,
    store_dirty_paths,
    store_is_repo,
    store_last_commit_age,
    store_unpushed,
)
from .principles import principles_summary

#
# Report only. Nothing here edits a skill or AGENTS.md — the same hard rule as
# the principle proposals. Exit code is non-zero when any check fails, so it can
# gate a commit.
#
# Slice 1 covers the three checks that already found something by hand: the
# always-loaded budget (4,827 tokens against a 4,000 target), the skills layer (a
# 1.1 MB opencode-only duplicate and an unroutable skill with no description),
# and whether a skill's referenced paths still exist (the unroutable one was a
# stale copy of a document that had moved on).

_WIRED_SKILL_DIRS = (
    ".agents/skills",
    ".claude/skills",
    ".config/opencode/skills",
    ".hermes/skills/dotfiles",
)

# Package-bundled skills linked into a client directory by home-manager rather
# than the shared store. REA ships reverse-engineer-anything inside the
# rea-agents npm package; linking it from the package keeps it in step with the
# server, so doctor should not flag it as a stray skill.
_PACKAGE_SKILLS = {"reverse-engineer-anything": "rea-agents"}


# Deliberately a fixed list rather than every backticked token: `nr` and `config`
# are fish functions, so `which` alone reports false failures, and probing every
# word-shaped token would drown the report in `true`, `null` and `int`.
_DOCTOR_COMMANDS = ("nr", "nh", "mem", "alejandra", "gh", "nix", "git", "rg", "fd", "hx", "ssh")


DOCTOR_AGENTS = pathlib.Path(os.environ.get("MEM_DOCTOR_AGENTS") or HOME / "AGENTS.md")


DOCTOR_SKILLS = pathlib.Path(os.environ.get("MEM_DOCTOR_SKILLS") or HOME / ".config" / "nix" / "agent-skills")


_DOCTOR_WIRED_ENV = os.environ.get("MEM_DOCTOR_WIRED")


def _tokens(text: str) -> int:
    return len(text) // 4


def _skills(root: pathlib.Path) -> dict:
    out = {}
    for skill in sorted(root.glob("*/SKILL.md")):
        body = skill.read_text()
        found = re.search(r"(?m)^description:\s*(.*)$", body)
        out[skill.parent.name] = (found.group(1).strip() if found else "", body)
    return out


def _package_skill_link(path: pathlib.Path, name: str) -> bool:
    package = _PACKAGE_SKILLS.get(name)
    if package is None or not path.is_symlink():
        return False
    target = os.path.realpath(path)
    return f"/lib/node_modules/{package}/skills/{name}" in target


def _resolvable(command: str) -> bool:

    if shutil.which(command):
        return True
    try:  # fish functions like `nr` are not binaries
        return subprocess.run(["fish", "-c", f"type -q {command}"],
                              capture_output=True, timeout=5).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def cmd_doctor(args) -> int:
    findings = []  # (level, section, text)

    # --- budget ---------------------------------------------------------
    agents_tokens = _tokens(DOCTOR_AGENTS.read_text()) if DOCTOR_AGENTS.exists() else 0
    skills = _skills(DOCTOR_SKILLS)
    desc_tokens = sum(len(d) for d, _ in skills.values()) // 4
    total = agents_tokens + desc_tokens
    findings.append(("info", "budget", f"AGENTS.md            {agents_tokens:5} tokens"))
    findings.append(("info", "budget", f"skill descriptions   {desc_tokens:5} tokens ({len(skills)} skills)"))
    level = "fail" if total > args.budget else ("warn" if total > args.budget * 0.95 else "ok")
    findings.append((level, "budget", f"always-loaded total  {total:5} / {args.budget} tokens"))
    # The session brief is injected too, but it is repo-scoped, so it is
    # reported and not counted: the total above is the same in every repo.
    brief_repo = brief_repo_root(pathlib.Path.cwd()) or brief_dotfiles_fallback(pathlib.Path.cwd())
    brief = brief_text(
        pathlib.Path.cwd(), brief_repo,
        brief_learnings(brief_repo) if brief_repo is not None else [],
        brief_inbox(), brief_freshness(), distill_stats(), principles_summary(),
    )
    findings.append(("info", "budget",
                     f"session brief        {_tokens(brief):5} tokens (this repo, per session)"))

    for label, path in ((".config/nix/AGENTS.md", HOME / ".config" / "nix" / "AGENTS.md"),
                        ("docs/plans/", HOME / "docs" / "plans"),
                        ("DECISIONS.md", HOME / "DECISIONS.md")):
        if not path.exists():
            continue
        size = path.read_text() if path.is_file() else "".join(
            f.read_text() for f in path.glob("*.md"))
        findings.append(("info", "conditional",
                         f"{label:22} {_tokens(size):5} tokens (loads only in context)"))

    # --- skill inventory ------------------------------------------------
    canonical = set(skills)
    for name, (desc, _body) in skills.items():
        if not desc:
            findings.append(("fail", "skills", f"{name}: no description — nothing can route to it"))

    wired = (_DOCTOR_WIRED_ENV.split(":") if _DOCTOR_WIRED_ENV
             else [str(HOME / d) for d in _WIRED_SKILL_DIRS])
    for directory in wired:
        path = pathlib.Path(directory)
        if not path.is_dir():
            findings.append(("fail", "skills", f"{str(path).replace(str(HOME), '~')}: missing"))
            continue
        entries = {p.name for p in path.iterdir() if p.is_dir() and not p.name.startswith(".")}
        extras = sorted(entries - canonical)
        missing = sorted(canonical - entries)
        package_extras = {extra for extra in extras if _package_skill_link(path / extra, extra)}
        extras = [extra for extra in extras if extra not in package_extras]
        for extra in extras:
            findings.append(("fail", "skills",
                             f"{str(path).replace(str(HOME), '~')}: {extra} is not in the shared store"))
        for gone in missing:
            findings.append(("fail", "skills",
                             f"{str(path).replace(str(HOME), '~')}: {gone} missing"))
        for entry in sorted(entries & canonical):
            if not (path / entry).is_symlink():
                findings.append(("warn", "skills",
                                 f"{str(path).replace(str(HOME), '~')}/{entry} is a real directory, not a nix link"))
        if not extras and not missing:
            findings.append(("ok", "skills", f"{str(path).replace(str(HOME), '~')}: {len(entries)} skills, in step"))

    # --- skill truth ----------------------------------------------------
    # A skill that documents where something *used to* live is correct, not stale:
    # "moved here from ~/.gitconfig, which is gone" would otherwise be reported
    # twice. Likewise macOS app-support paths, which are noisy and rarely ours.
    absent = re.compile(
        r"(?i)\b(gone|moved from|no longer|instead|removed|not link|historic|deprecated|absent"
        r"|do not|don't|never|must not)\b")
    # A path that lives on another machine is not missing here, and a file the
    # caller supplies (`--body-file ~/body.md`) is not a broken reference.
    elsewhere = re.compile(r"(?i)\b(sophrosyne|metanoia|remote host|home\.ggr\.com)\b")
    supplied = re.compile(r"--(body|notes)-file|-F\b")
    for name, (_desc, body) in skills.items():
        for line in body.splitlines():
            # Strip emphasis before matching: "do **not** also link" is a
            # negation, but markdown bold puts asterisks inside the phrase.
            flat = line.replace("**", "").replace("__", "")
            if absent.search(flat) or elsewhere.search(flat) or supplied.search(flat):
                continue
            for match in re.finditer(r"(?:~/|/Users/scott/)[A-Za-z0-9._/@+-]+", line):
                raw = match.group(0).rstrip(".,;:)")
                if any(ch in raw for ch in "<>*$") or raw.startswith(("~/Library", "/Users/scott/Library")):
                    continue
                target = pathlib.Path(raw.replace("~", str(HOME), 1))
                if not target.exists():
                    findings.append(("warn", "truth", f"{name}: references missing {raw}"))
    mentioned = {cmd for cmd in _DOCTOR_COMMANDS
                 if any(re.search(rf"`{cmd}[ `]", body) for _, body in skills.values())}
    for command in sorted(mentioned):
        if not _resolvable(command):
            findings.append(("warn", "truth", f"`{command}` is referenced by a skill but not resolvable"))

    # --- freshness ------------------------------------------------------
    # The archive is only as true as its last ingest, and every claim built on it
    # — recall finding things, principles being current, the MCP server answering
    # for Osaurus — quietly degrades as it ages. Nothing else in doctor looks at
    # time, so this is the check that would have caught yesterday's data being
    # served today.
    now = dt.datetime.now()
    runs = {}
    if RUN_STATE.exists():
        try:
            runs = json.loads(RUN_STATE.read_text())
        except json.JSONDecodeError:
            runs = {}
    for harness in ("pi", "omp", "opencode", "hermes", "osaurus"):
        state_file = RAW_DIR / "state" / f"{harness}.json"
        changed = ""
        if state_file.exists():
            try:
                changed = str(json.loads(state_file.read_text()).get("updated") or "")
            except (ValueError, json.JSONDecodeError):
                findings.append(("warn", "freshness", f"{harness}: unreadable ingest state"))
                continue
        # Judge freshness by when the importer last RAN, not when the archive last
        # changed: a harness you have not used for a few days ingests 0 sessions
        # and, by design, touches nothing, so its state stamp goes stale while the
        # nightly job is perfectly healthy. Fall back to the archive stamp for a
        # harness that has no run record yet.
        ran = str((runs.get(harness) or {}).get("ran") or "")
        stamped = ran or changed
        if not stamped:
            findings.append(("warn", "freshness", f"{harness}: never ingested"))
            continue
        try:
            when = dt.datetime.fromisoformat(stamped)
        except ValueError:
            findings.append(("warn", "freshness", f"{harness}: unreadable ingest state"))
            continue
        sessions = list((RAW_DIR / "sessions" / harness).glob("*/*/*/session.json"))
        age = now - when
        level = "warn" if age > dt.timedelta(days=3) else "ok"
        detail = f"last run {stamped[:16]} ({age.days}d)"
        if changed and changed != stamped:
            detail += f", last change {changed[:10]}"
        findings.append((level, "freshness", f"{harness}: {detail}, {len(sessions)} sessions"))

    missing = drifted = 0
    for manifest_file in RAW_DIR.glob("sessions/*/*/*/*/session.json"):
        try:
            manifest = json.loads(manifest_file.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        if manifest.get("turns", 0) < 2:
            continue  # the summarizer skips these by design
        harness = manifest.get("harness") or manifest_file.parts[-5]
        session = manifest.get("id") or manifest_file.parent.name
        target = SUMMARIES / harness / f"{session}.md"
        if not target.exists():
            missing += 1
            continue
        current = hashlib.sha256(
            (manifest_file.parent / "turns.jsonl").read_bytes()).hexdigest()
        recorded = stored_digest(target)
        if recorded and recorded != current:
            drifted += 1
    if missing:
        findings.append(("info", "freshness", f"{missing} session(s) not summarized yet"))
    findings.append(("warn" if drifted else "ok", "freshness",
                     f"{drifted} summary(ies) behind their session" if drifted
                     else "summaries match their sessions"))

    # The derived views are only as good as their last build: recall ranks from
    # archive.db, so an index behind the archive answers yesterday's question
    # today. Judge it by coverage of the archive and by the build stamp, not by
    # the clock alone — a quiet week rebuilds nothing and is still healthy.
    if ARCHIVE_DB.exists():
        con = open_archive()
        try:
            indexed = con.execute("select count(*) from sessions").fetchone()[0]
            turns = con.execute("select count(*) from turns").fetchone()[0]
            edges = con.execute("select count(*) from edges").fetchone()[0]
            built = dict(con.execute("select k, v from meta")).get("built") or ""
        except sqlite3.Error as exc:
            # A corrupt or half-written index is a finding, not a crash: this
            # check exists so a broken derived view cannot take doctor down.
            findings.append(("warn", "freshness",
                             f"archive index unreadable ({exc}) — delete it and run `mem index`"))
            indexed = turns = edges = None
            built = ""
        finally:
            con.close()
        archived = sum(1 for _ in RAW_DIR.glob("sessions/*/*/*/*/session.json"))
        try:
            built_age = (now - dt.datetime.fromisoformat(built)).days
        except ValueError:
            built_age = None
        detail = f"{indexed} session(s), {turns} turn(s), {edges} edge(s)"
        if indexed is None:
            pass
        elif indexed < archived:
            findings.append(("warn", "freshness",
                             f"archive index behind: {detail} for {archived} archived — "
                             "run `mem index`"))
        elif built_age is None or built_age > 3:
            findings.append(("warn", "freshness",
                             f"archive index {detail}, built {built[:10] or 'never'}"))
        else:
            findings.append(("ok", "freshness", f"archive index {detail}"))
    else:
        findings.append(("warn", "freshness",
                         "archive index missing — run `mem index` "
                         "(recall falls back to the unranked rg scan)"))

    # The curated docs are the other half of the L1 view: a lesson on disk but
    # not in the index is invisible to the ranked recall path, and that failure
    # is silent — the answer just does not appear.
    if ARCHIVE_DB.exists():
        # Count doc ids, not files: `_doc_roots()` lists the edit checkout and
        # the applied copy of every lesson, and `index_docs` keeps one row per
        # `label/inner`. Counting files made a fresh index look 82 docs behind.
        on_disk = len(doc_candidates())
        try:
            con = open_archive()
            try:
                indexed_docs = con.execute("select count(*) from docs").fetchone()[0]
            finally:
                con.close()
        except sqlite3.Error:
            indexed_docs = 0
        if indexed_docs < on_disk:
            findings.append(("warn", "freshness",
                             f"docs index behind: {indexed_docs} of {on_disk} doc(s) — "
                             "run `mem index`"))
        else:
            findings.append(("ok", "freshness", f"docs index {indexed_docs} doc(s)"))

    learn_root = HOME / "docs" / "learnings"
    index_file = learn_root / "README.md"
    if index_file.exists():
        listed = set(re.findall(r"\((\d{4}-\d{2}-\d{2}-[a-z0-9-]+\.md)\)",
                                index_file.read_text()))
        files = {f.name for f in learn_root.glob("*.md") if f.name != "README.md"}
        dangling = sorted(listed - files)
        unlisted = sorted(files - listed)
        for name in dangling:
            findings.append(("fail", "freshness", f"docs/learnings index points at missing {name}"))
        if unlisted:
            findings.append(("warn", "freshness",
                             f"{len(unlisted)} learnings missing from the index, e.g. {unlisted[0]}"))
        if not dangling and not unlisted:
            findings.append(("ok", "freshness",
                             f"docs/learnings: {len(files)} entries, index in step"))

    # A scheduled job that died looks exactly like one with nothing to do, so the
    # age of the newest report is the only evidence the loop is still running.
    if REPORTS.is_dir():
        reports = sorted(REPORTS.glob("*.md"))
        if reports:
            try:
                age = (dt.date.today() - dt.date.fromisoformat(reports[-1].stem)).days
            except ValueError:
                age = None
            if age is None:
                findings.append(("warn", "freshness", f"unreadable report name {reports[-1].name}"))
            else:
                # A job that stopped firing looks like one with nothing to do,
                # so a report past the grace period is a failure rather than a
                # note — that is what makes a dead agent go red in `nr` and the
                # pre-push hook. A failing *stage* is a warning: the night job
                # already reported it, and today's run has not happened yet.
                findings.append(
                    ("fail" if age > NIGHTLY_STALE_DAYS else "ok", "freshness",
                     f"last nightly report {reports[-1].stem} ({age}d old)"))
                status = report_status(reports[-1])
                if status["failed"]:
                    findings.append(("warn", "freshness",
                                     "that report has failed stage(s): "
                                     + ", ".join(status["failed"])))
        else:
            findings.append(("warn", "freshness", "nightly reports directory is empty"))

    # --- store ----------------------------------------------------------
    # The curated store's own history: an uncommitted store is a store that
    # exists on one machine, which is the opposite of what it is for.
    if store_is_repo():
        dirty = store_dirty_paths()
        age = store_last_commit_age()
        aged = f", last commit {age}d ago" if age is not None else ""
        findings.append(("warn" if dirty else "ok", "store",
                         f"{dirty} uncommitted path(s){aged}" if dirty
                         else f"clean{aged}"))
        ahead = store_unpushed()
        if ahead:
            findings.append(("warn", "store",
                             f"{ahead} commit(s) not pushed to {STORE_REMOTE} "
                             "— `mem store-commit --push`"))
        elif ahead is None:
            # No tracking ref means nobody has fetched or pushed yet: "in step"
            # would be a guess, so say what is actually known.
            findings.append(("info", "store",
                             f"no refs/remotes/{STORE_REMOTE}/* — never fetched or pushed"))
    else:
        findings.append(("info", "store", f"no git repository at {MEMORY_DIR}"))

    # --- archive --------------------------------------------------------
    # The raw archive is the only copy of what the harnesses rotate away, so
    # drift there matters more than in the store: an uncommitted archive is a
    # backup that does not exist, and a commit that never reached the remote
    # is still one machine. The night job commits it (after this report), so
    # `warn` here means either the loop stopped or nobody pushed.
    if archive_is_repo():
        dirty = archive_dirty_paths()
        age = archive_last_commit_age()
        aged = f", last commit {age}d ago" if age is not None else ""
        findings.append(("warn" if dirty else "ok", "archive",
                         f"{dirty} uncommitted path(s){aged}" if dirty
                         else f"clean{aged}"))
        ahead = archive_unpushed()
        if ahead:
            findings.append(("warn", "archive",
                             f"{ahead} commit(s) not pushed — the archive is backed up "
                             "only on this machine"))
        elif ahead is None:
            findings.append(("info", "archive", "no upstream ref — never pushed"))
    else:
        findings.append(("info", "archive", f"no git repository at {RAW_DIR}"))

    # --- principles -----------------------------------------------------
    # A proposal file nobody closes out is a wall of text pretending to be a
    # worklist. Nothing here promotes anything; it counts what is waiting.
    proposals = principles_summary()
    if proposals["total"]:
        days = f" ({proposals['days']}d old)" if proposals["days"] is not None else ""
        level = "warn" if proposals["proposed"] and (proposals["days"] or 0) > 30 else "ok"
        findings.append((level, "principles",
                         f"{proposals['proposed']} of {proposals['total']} proposal(s) "
                         f"unreviewed{days}" if proposals["proposed"]
                         else f"all {proposals['total']} reviewed{days}"))

    # --- report ---------------------------------------------------------
    if args.json:
        print(json.dumps({
            "budget": {"agents": agents_tokens, "skills": desc_tokens,
                       "total": total, "target": args.budget},
            "skills": sorted(canonical),
            "findings": [{"level": lvl, "section": sec, "text": txt} for lvl, sec, txt in findings],
            "ok": not any(lvl == "fail" for lvl, _, _ in findings),
        }, indent=2))
    else:
        section = None
        for level, sec, text in findings:
            if sec != section:
                print(f"\n{sec}")
                section = sec
            print(f"  {level:4}  {text}")
        fails = sum(1 for level, _, _ in findings if level == "fail")
        warns = sum(1 for level, _, _ in findings if level == "warn")
        print(f"\nmem: {fails} failing, {warns} warning(s)")

    return 1 if any(level == "fail" for level, _, _ in findings) else 0
