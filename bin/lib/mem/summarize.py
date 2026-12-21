"""Summarizing archived sessions through the Deep Infra API."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import time
import urllib.error
import urllib.request

from .archive import canonical, message_path, write_atomic
from .core import MESSAGE_CHARS, RAW_DIR, SUMMARIES, _schedule, die, stored_digest


KEY_FILE = pathlib.Path(os.environ.get("MEM_DEEPINFRA_KEY_FILE", "/run/agenix/hermes-deepinfra"))


SUMMARY_MODEL = os.environ.get("MEM_SUMMARY_MODEL", "deepseek-ai/DeepSeek-V4.1-Flash-1214")


SUMMARY_URL = os.environ.get("MEM_SUMMARY_URL", "https://api.deepinfra.com/v1/openai/chat/completions")


TRANSCRIPT_CHARS = 110_000


DECLINE = "NO DURABLE LESSONS"


# Deep Infra answers a burst of summary requests with a transient 429 that
# succeeds seconds later, so one rate-limited call must not end the night's
# stage: `chat` retries those statuses with backoff before giving up. Measured
# 2026-11-26 — a 429 on `say hi` came back OK on the next probe, while the
# night job had already recorded `summarize — exit 1` and lost the stage.
RETRY_STATUS = {429, 500, 502, 503, 504}


# Same window as the embedder, and for the same reason: a 429 is the documented
# transient, but a resolver or connection failure is the same class of "come
# back in a minute" and used to be fatal on the first attempt.
SUMMARY_BACKOFF = _schedule("MEM_SUMMARY_BACKOFF", "5,15,45,120")


SUMMARY_PROMPT = """You summarize one recorded agent session so a future session can learn \
from it without rereading it.

Return markdown with these sections, omitting any with nothing to say:
## Goal
## What was tried
## What worked
## What failed
## Gotchas
## Dead ends

Rules:
- End every factual claim with an anchor like [turn-12] referring to the numbered turns.
- Quote exact error text where it matters.
- If the session holds nothing durable — no reusable fact, no surprise, no lesson
  worth a future session's context — reply with exactly `NO DURABLE LESSONS` and
  nothing else. Routine work that went as expected is not durable.
- Bullet points, no preamble."""


CONSOLIDATE_PROMPT = """Below are summaries of consecutive windows of one long agent \
session. Merge them into a single summary in the same format, keeping every
anchor exactly as written and dropping repetition.

Rules:
- Keep the same sections: ## Goal / ## What was tried / ## What worked /
  ## What failed / ## Gotchas / ## Dead ends.
- Keep [turn-N] anchors; do not invent new ones.
- If the windows together hold nothing durable, reply with exactly
  `NO DURABLE LESSONS`."""


def deepinfra_key() -> str:
    try:
        for line in KEY_FILE.read_text().splitlines():
            if line.startswith("DEEPINFRA_API_KEY="):
                return line.split("=", 1)[1].strip()
    except OSError as exc:
        die(f"cannot read {KEY_FILE}: {exc}", 1)
    die(f"no DEEPINFRA_API_KEY in {KEY_FILE}", 1)


def chat(key: str, system: str, user: str, max_tokens: int = 1500) -> tuple:
    import urllib.request

    payload = {
        "model": SUMMARY_MODEL,
        "max_tokens": max_tokens,
        "messages": [{"role": "system", "content": system},
                     {"role": "user", "content": user}],
    }
    body = json.dumps(payload).encode()
    attempts = len(SUMMARY_BACKOFF) + 1
    data = None
    for attempt in range(1, attempts + 1):
        req = urllib.request.Request(
            SUMMARY_URL, data=body,
            headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=180) as resp:
                data = json.loads(resp.read())
            break
        except urllib.error.HTTPError as exc:
            if exc.code not in RETRY_STATUS or attempt == attempts:
                die(f"summary request failed: {exc}", 1)
            try:  # the server's own hint wins over our backoff
                wait = float(exc.headers.get("retry-after") or 0)
            except (TypeError, ValueError):
                wait = 0.0
            wait = wait or SUMMARY_BACKOFF[attempt - 1]
            print(f"mem: summary request {exc.code}, retry {attempt}/{attempts - 1} "
                  f"in {wait:.0f}s", flush=True)
            time.sleep(wait)
        except (urllib.error.URLError, OSError, ValueError) as exc:
            if attempt == attempts:
                die(f"summary request failed: {exc}", 1)
            wait = SUMMARY_BACKOFF[attempt - 1]
            print(f"mem: summary request failed ({exc}), retry {attempt}/{attempts - 1} "
                  f"in {wait:.0f}s", flush=True)
            time.sleep(wait)
        except Exception as exc:  # noqa: BLE001 - surfaced to the user
            die(f"summary request failed: {exc}", 1)
    if data is None:
        die("summary request failed: no response", 1)
    usage = data.get("usage") or {}
    tin = int(usage.get("prompt_tokens") or 0)
    tout = int(usage.get("completion_tokens") or 0)
    text = (data.get("choices") or [{}])[0].get("message", {}).get("content", "") or ""
    return text.strip(), tin, tout


def summary_cost(tin: int, tout: int) -> float:
    # DeepSeek Flash list price: $0.20/M in, $0.60/M out.
    return tin / 1e6 * 0.20 + tout / 1e6 * 0.60


def summary_path(harness: str, session: str) -> pathlib.Path:
    return SUMMARIES / harness / f"{session}.md"


def turn_text(digest: str) -> str:
    path = message_path(digest) if digest else None
    if not path or not path.exists():
        return ""
    try:
        doc = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return ""
    out = []
    for part in doc.get("content") or []:
        kind = part.get("type")
        if kind in ("text", "reasoning"):
            out.append(part.get("text") or "")
        elif kind == "tool_call":
            args = part.get("arguments") or part.get("input")
            out.append(f"{part.get('name')}({args if isinstance(args, str) else canonical(args)})")
    return "\n".join(o for o in out if o)[:MESSAGE_CHARS]


def transcript_windows(folder: pathlib.Path) -> list:
    """Split a session into windows that fit, preserving global turn numbers."""
    lines = []
    for line in (folder / "turns.jsonl").read_text().splitlines():
        if not line.strip():
            continue
        turn = json.loads(line)
        lines.append(f"[turn-{turn['i']}] {turn['role']}: {turn_text(turn['msg'])}")

    windows, current, size = [], [], 0
    for line in lines:
        if size + len(line) > TRANSCRIPT_CHARS and current:
            windows.append("\n\n".join(current))
            current, size = [], 0
        current.append(line)
        size += len(line)
    if current:
        windows.append("\n\n".join(current))
    return windows


def valid_turns(folder: pathlib.Path) -> set:
    return {json.loads(line)["i"] for line in (folder / "turns.jsonl").read_text().splitlines()
            if line.strip()}


def repair_anchors(body: str, valid: set) -> tuple[str, int]:
    """Drop [turn-N] citations the session does not have.

    The model occasionally shifts to 1-based numbering, so a two-turn session
    gets [turn-2] and [turn-3]. A fabricated citation is worse than none: it
    looks checkable and isn't. The claim survives, the anchor is removed, and
    the count is recorded so the summary can be treated as suspect.
    """
    repaired = 0

    def swap(match) -> str:
        nonlocal repaired
        if int(match.group(1)) in valid:
            return match.group(0)
        repaired += 1
        return ""

    return re.sub(r"\[turn-(\d+)\]", swap, body), repaired


def summarize_one(key: str, harness: str, session: str, folder: pathlib.Path,
                  digest: str, target: pathlib.Path, turns: int) -> dict:
    """Summarise one session and write it. Runs on a worker thread."""
    windows = transcript_windows(folder)
    tin = tout = 0
    if len(windows) == 1:
        body, a, b = chat(key, SUMMARY_PROMPT, f"Session:\n\n{windows[0]}")
        tin += a
        tout += b
    else:
        partials = []
        for number, window in enumerate(windows, 1):
            part, a, b = chat(key, SUMMARY_PROMPT,
                              f"Part {number} of {len(windows)} of one session:\n\n{window}")
            tin += a
            tout += b
            if part.upper().startswith(DECLINE):
                continue
            partials.append(f"### Part {number}\n{part}")
        if not partials:
            body = DECLINE
        else:
            body, a, b = chat(key, CONSOLIDATE_PROMPT, "\n\n".join(partials))
            tin += a
            tout += b

    body, repaired = repair_anchors(body, valid_turns(folder))
    cost = summary_cost(tin, tout)
    declined = body.upper().startswith(DECLINE)
    target.parent.mkdir(parents=True, exist_ok=True)
    write_atomic(target, (
        "---\n"
        f"harness: {harness}\n"
        f"session: {session}\n"
        f"turns: {turns}\n"
        f"model: {SUMMARY_MODEL}\n"
        f"source_digest: {digest}\n"
        "generated: true\n"
        f"declined: {'true' if declined else 'false'}\n"
        f"cost_usd: {cost:.6f}\n"
        f"tokens_in: {tin}\n"
        f"tokens_out: {tout}\n"
        f"windows: {len(windows)}\n"
        f"anchors_repaired: {repaired}\n"
        f"created: {dt.datetime.now().isoformat(timespec='seconds')}\n"
        "---\n\n"
        f"{body}\n"))
    print(f"  {harness:9} {session[:28]:28} turns={turns:5} "
          f"{'declined' if declined else 'summarized':10} ${cost:.4f}  "
          f"windows={len(windows)}", flush=True)
    return {"cost": cost, "declined": declined}


def cmd_summarize(args) -> int:
    key = deepinfra_key() if not args.dry_run else ""

    # Build the work list first, so the cheap filters (up-to-date, too short,
    # wrong harness) never occupy a worker slot.
    items = []
    skipped = 0
    for manifest_file in sorted(RAW_DIR.glob("sessions/*/*/*/*/session.json")):
        manifest = json.loads(manifest_file.read_text())
        harness = manifest.get("harness", "?")
        session = manifest.get("id", manifest_file.parent.name)
        if args.harness and harness != args.harness:
            continue
        if args.session and session != args.session:
            continue
        turns = manifest.get("turns", 0)
        if turns < 2:
            skipped += 1
            continue
        folder = manifest_file.parent
        turns_file = folder / "turns.jsonl"
        # A session still being written changes again in minutes, so summarizing
        # it now pays twice for the same content — and the nightly run makes that
        # a daily tax on the session you are in.
        if not args.force and (dt.datetime.now().timestamp() - turns_file.stat().st_mtime) < args.min_age_hours * 3600:
            skipped += 1
            continue
        digest = hashlib.sha256(turns_file.read_bytes()).hexdigest()
        target = summary_path(harness, session)
        if not args.force and stored_digest(target) == digest:
            skipped += 1
            continue
        items.append((harness, session, folder, digest, target, turns))
        if len(items) >= args.limit:
            break

    if args.dry_run:
        for harness, session, folder, _digest, _target, turns in items:
            windows = len(transcript_windows(folder))
            print(f"  {harness:9} {session[:28]:28} turns={turns:5} windows={windows}", flush=True)
        print(f"mem: would summarize {len(items)} session(s), {skipped} up to date")
        return 0

    # Concurrency because a backfill is otherwise hours: measured ~12 s per
    # session serially, ~1,045 sessions. The budget check is per batch, so a run
    # can overshoot by at most one batch.
    import concurrent.futures

    spent = 0.0
    done = declined = failed = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        for start in range(0, len(items), args.jobs):
            if spent >= args.budget:
                print(f"mem: budget ${args.budget:.2f} reached after {done} summar"
                      f"{'y' if done == 1 else 'ies'}", flush=True)
                break
            batch = items[start:start + args.jobs]
            futures = [pool.submit(summarize_one, key, *item) for item in batch]
            for future in futures:
                try:
                    result = future.result()
                except SystemExit as exc:  # `die` in a worker: count it, keep going
                    failed += 1 if exc.code else 0
                    continue
                except Exception as exc:  # noqa: BLE001 - one bad session must not stop the run
                    print(f"mem: session failed: {exc}", flush=True)
                    failed += 1
                    continue
                spent += result["cost"]
                declined += 1 if result["declined"] else 0
                done += 1

    print(f"mem: summarized {done} session(s), {skipped} up to date, {declined} declined, "
          f"spent ${spent:.4f}" + (f", {failed} failed" if failed else ""), flush=True)
    return 1 if failed else 0
