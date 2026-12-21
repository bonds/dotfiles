"""The nightly job, catchup, store commits, and git backup helpers."""

from __future__ import annotations

import datetime as dt
import os
import pathlib
import re
import subprocess
import sys

from .archive import write_atomic
from .core import (
    BATCH_SSH,
    LAUNCHER,
    MEMORY_DIR,
    NIGHTLY_HARNESSES,
    RAW_DIR,
    REPORTS,
    STORE_REMOTE,
    die,
)


def _git_store(*argv, timeout: int = 120, batch: bool = False) -> tuple:
    """Run git inside the curated store. Returns (rc, combined output)."""
    try:
        proc = subprocess.run(["git", "-C", str(MEMORY_DIR), *argv],
                              capture_output=True, text=True, timeout=timeout,
                              env={**os.environ, "GIT_SSH_COMMAND": BATCH_SSH} if batch else None)
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, str(exc)
    return proc.returncode, (proc.stdout or "") + (proc.stderr or "")


def store_is_repo() -> bool:
    return (MEMORY_DIR / ".git").exists()


def _dirty_paths(git) -> int:
    rc, out = git("status", "--porcelain")
    return len([ln for ln in out.splitlines() if ln.strip()]) if rc == 0 else 0


def _last_commit_age(git) -> int | None:
    rc, out = git("log", "-1", "--format=%cI")
    if rc != 0 or not out.strip():
        return None
    try:
        when = dt.datetime.fromisoformat(out.strip())
    except ValueError:
        return None
    return (dt.datetime.now(when.tzinfo) - when).days


def _unpushed(git, ref: str) -> int | None:
    """Commits ahead of `ref`, without touching the network."""
    if git("rev-parse", "--verify", "--quiet", ref)[0] != 0:
        return None
    rc, out = git("rev-list", "--count", f"{ref}..HEAD")
    if rc != 0:
        return None
    try:
        return int(out.strip() or 0)
    except ValueError:
        return None


def store_dirty_paths() -> int:
    return _dirty_paths(_git_store)


def store_last_commit_age() -> int | None:
    return _last_commit_age(_git_store)


def store_unpushed() -> int | None:
    """Commits ahead of the store's remote-tracking ref."""
    rc, branch = _git_store("rev-parse", "--abbrev-ref", "HEAD")
    branch = branch.strip()
    if rc != 0 or not branch:
        return None
    return _unpushed(_git_store, f"refs/remotes/{STORE_REMOTE}/{branch}")


def archive_dirty_paths() -> int:
    return _dirty_paths(_git_archive)


def archive_last_commit_age() -> int | None:
    return _last_commit_age(_git_archive)


def archive_unpushed() -> int | None:
    """Commits ahead of the archive's configured upstream."""
    rc, upstream = _git_archive("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}")
    upstream = upstream.strip()
    if rc != 0 or not upstream:
        return None
    return _unpushed(_git_archive, upstream)


def commit_store(message: str, push: bool = False, batch: bool = False) -> tuple:
    """Commit the curated store, and push only when asked to.

    `batch` is the scheduler's push: ssh in BatchMode, so a missing key fails
    instead of waiting on a human. A session pushes without it and may prompt.
    """
    if not store_is_repo():
        return 0, "no store repository"
    rc, out = _git_store("status", "--porcelain")
    if rc != 0:
        return 1, out.strip()[:400]
    if not out.strip():
        # A clean tree is not a no-op when pushing was asked for: the case that
        # matters is a commit made earlier on this machine and never published,
        # which is exactly how the store sat 40 days behind.
        return (0, _push_store("store clean", batch)) if push else (0, "store clean")
    # `add -A` is safe here and nowhere else in this repo family: every path
    # under the store is written by mem, so nothing unrelated can be swept in.
    rc, out = _git_store("add", "-A")
    if rc != 0:
        return 1, f"git add failed: {out.strip()[:300]}"
    rc, out = _git_store("commit", "-m", message)
    if rc != 0:
        return 1, f"git commit failed: {out.strip()[:300]}"
    first = (out.strip().splitlines() or ["committed"])[0][:120]
    detail = f"committed: {first}"
    return (0, _push_store(detail, batch)) if push else (0, detail)


def _push_store(detail: str, batch: bool = False) -> str:
    rc, out = _git_store("push", STORE_REMOTE, "HEAD", timeout=90, batch=batch)
    if rc != 0:
        # A push needs TouchID over ssh: an unanswered prompt is a hand-off,
        # exactly as it is in a session, not a failed night.
        return f"{detail}; push to {STORE_REMOTE} failed: {out.strip()[:160]}"
    return f"{detail}; pushed to {STORE_REMOTE}"


def archive_is_repo() -> bool:
    return (RAW_DIR / ".git").exists()


def _git_archive(*argv, timeout: int = 600, batch: bool = False) -> tuple:
    """Run git inside the raw archive. Returns (rc, combined output)."""
    try:
        proc = subprocess.run(["git", "-C", str(RAW_DIR), *argv],
                              capture_output=True, text=True, timeout=timeout,
                              env={**os.environ, "GIT_SSH_COMMAND": BATCH_SSH} if batch else None)
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, str(exc)
    return proc.returncode, (proc.stdout or "") + (proc.stderr or "")


def commit_archive(message: str, push: bool = False, batch: bool = False) -> tuple:
    """Commit the raw archive when it is a repository, and push when asked.

    The archive is the only copy of what the harnesses rotate away, so the
    night job keeps it committed and publishes it; a session can push too,
    with a prompt if the key needs one. `add -A` is safe here for the same
    reason as in the store: every path under the archive is written by ingest.
    """
    if not archive_is_repo():
        return 0, "no archive repository"
    rc, out = _git_archive("status", "--porcelain")
    if rc != 0:
        return 1, out.strip()[:400]
    if not out.strip():
        return (0, _push_archive("archive clean", batch)) if push else (0, "archive clean")
    rc, out = _git_archive("add", "-A")
    if rc != 0:
        return 1, f"git add failed: {out.strip()[:300]}"
    rc, out = _git_archive("commit", "-m", message)
    if rc != 0:
        return 1, f"git commit failed: {out.strip()[:300]}"
    first = (out.strip().splitlines() or ["committed"])[0][:120]
    detail = f"committed: {first}"
    return (0, _push_archive(detail, batch)) if push else (0, detail)


def _push_archive(detail: str, batch: bool = False) -> str:
    rc, out = _git_archive("push", timeout=180, batch=batch)
    if rc != 0:
        return f"{detail}; push failed: {out.strip()[:160]}"
    return f"{detail}; pushed"


def cmd_store_commit(args) -> int:
    if not store_is_repo():
        die(f"no git repository at {MEMORY_DIR}", 2)
    message = args.message or f"memory: {dt.datetime.now().strftime('%Y-%m-%d %H:%M')}"
    rc, out = commit_store(message, push=args.push)
    print(f"mem: {out}")
    return rc


REPORT_STAGE_RE = re.compile(r"^## (.+?) — (ok|exit \d+)$", re.M)


def report_status(path: pathlib.Path) -> dict:
    """Stage outcomes from a nightly report, read from its headings.

    The headings are the only record of a stage's exit code: `mem nightly` exits
    0 when only `doctor` fails, on purpose, so the report is where a finding
    lives. Parsing it is how a reader — `mem brief`, `mem doctor` — notices that
    the loop is running but failing.
    """
    out = {"ok": None, "stages": 0, "failed": []}
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return out
    for match in REPORT_STAGE_RE.finditer(text):
        out["stages"] += 1
        if match.group(2) != "ok":
            out["failed"].append(match.group(1))
    if out["stages"]:
        out["ok"] = not out["failed"]
    return out


def _step(args: list) -> tuple:
    """Run one stage of this script. Returns (rc, combined output)."""
    try:
        proc = subprocess.run(
            [sys.executable, str(LAUNCHER), *args],
            capture_output=True, text=True, timeout=1800)
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, f"could not run {' '.join(args)}: {exc}"
    return proc.returncode, (proc.stdout or "") + (proc.stderr or "")


def cmd_nightly(args) -> int:
    stages = []
    failed = False

    if not args.no_ingest:
        for harness in NIGHTLY_HARNESSES:
            rc, out = _step(["ingest", harness])
            failed = failed or rc != 0
            stages.append((f"ingest {harness}", rc, out.strip()))

    if not args.no_summarize:
        rc, out = _step(["summarize", "--budget", str(args.budget), "--jobs", "8"])
        failed = failed or rc != 0
        stages.append((f"summarize (budget ${args.budget:.2f})", rc, out.strip()))

    if not getattr(args, "no_index", False):
        # After summarize, not before: a summary is the `scent` row the failure
        # trigger quotes, and indexing first would make every summary wait a day
        # to be searchable. Incremental and derived either way, so a failure
        # here must not fail the night — the archive it indexes is intact and
        # the next run retries.
        rc, out = _step(["index"])
        # The report is three lines of index output; the per-batch progress bars
        # are what those three lines used to be. Keep the counts instead — the
        # archive, hot and doc totals are what a morning reader checks.
        keep = [ln for ln in out.strip().splitlines()
                if not re.match(r"^\s*\d+/\d+ embedded", ln)]
        tail = "\n".join(keep[-5:])
        stages.append(("index (semantic)", rc, tail))

    if not getattr(args, "no_distill", False):
        # Counts only: distillation itself is a human decision, so the night job
        # reports what is waiting and leaves the promotion alone.
        rc, out = _step(["distill", "--summary"])
        stages.append(("distill", rc, out.strip()))

    rc, out = _step(["doctor"])
    # doctor exits 1 for a failing check, which is a finding, not a crash: the
    # report carries it and the run still completes.
    stages.append(("doctor", rc, out.strip()))

    stamps = dt.datetime.now().isoformat(timespec="seconds")
    header = f"# Nightly — {stamps[:10]}\n\nrun at {stamps}\n"
    body = []
    for name, rc, out in stages:
        mark = "ok" if rc == 0 else f"exit {rc}"
        body.append(f"## {name} — {mark}\n\n```\n{out or '(no output)'}\n```\n")

    report = header + "\n" + "\n".join(body)
    if args.dry_run:
        print(report)
        return 0

    REPORTS.mkdir(parents=True, exist_ok=True)
    target = REPORTS / f"{stamps[:10]}.md"
    write_atomic(target, report)
    # After the report is on disk, so the commit carries today's record. It is
    # deliberately not added to the report body: the body is written above, and
    # a stage that describes the commit of its own file can only describe the
    # previous night. `mem doctor` reports store drift instead.
    if not getattr(args, "no_commit", False):
        rc, out = commit_store(f"nightly: {stamps[:10]}", push=True, batch=True)
        stages.append(("store-commit", rc, out))
        # The archive is the only copy of sessions the harnesses rotate away,
        # so the night job keeps it committed and published too.
        if archive_is_repo():
            rc, out = commit_archive(f"ingest: {stamps[:10]}", push=True, batch=True)
            stages.append(("archive-commit", rc, out))
    print(f"mem: nightly report {target}")
    for name, rc, out in stages:
        first = (out.splitlines() or [""])[0][:100]
        print(f"  {name:28} {'ok' if rc == 0 else f'exit {rc}'}  {first}")
    return 1 if failed else 0


def cmd_catchup(args) -> int:
    """The repair a session may run: ingest and index, and nothing else.

    A session that finds the archive stale should not run the whole night:
    summarizing spends money and distilling is a human decision. Ingest and the
    index are local, incremental and idempotent, so they are safe to run at any
    time and safe to interrupt.
    """
    stages = []
    failed = False

    harnesses = (args.harness,) if getattr(args, "harness", None) else NIGHTLY_HARNESSES
    for harness in harnesses:
        rc, out = _step(["ingest", harness])
        failed = failed or rc != 0
        stages.append((f"ingest {harness}", rc, out.strip()))

    if not getattr(args, "no_index", False):
        rc, out = _step(["index"])
        failed = failed or rc != 0
        stages.append(("index (semantic)", rc, "\n".join(out.strip().splitlines()[-3:])))

    # Same rule as the night job: doctor's exit code is a finding, not a crash.
    rc, out = _step(["doctor"])
    stages.append(("doctor", rc, out.strip()))

    # A repair is also the moment to close the store's loop, for the same reason
    # it exists: ingest and index are local and idempotent, and so is a commit.
    if not getattr(args, "no_commit", False) and store_is_repo():
        rc, out = commit_store(f"catchup: {dt.datetime.now().strftime('%Y-%m-%d %H:%M')}")
        stages.append(("store-commit", rc, out))

    for name, rc, out in stages:
        first = (out.splitlines() or [""])[0][:100]
        print(f"  {name:28} {'ok' if rc == 0 else f'exit {rc}'}  {first}")
    return 1 if failed else 0
