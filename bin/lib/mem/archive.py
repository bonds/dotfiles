"""Archive message store, secrets, edges, and session ingestion primitives."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import pathlib
import re

from .core import _ANSI, _MESSAGES, GENESIS, RAW_DIR, die

# Longest and most specific first, so the generic assignment pattern cannot
# swallow a variable name that a narrower pattern already claimed.
_SECRETS = [
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"), "private_key"),
    (re.compile(r"\bsk-[A-Za-z0-9_\-]{20,}"), "api_key"),
    (re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}"), "gh_token"),
    (re.compile(r"\bghp_[A-Za-z0-9]{20,}"), "gh_token"),
    (re.compile(r"\bxox[baprs]-[A-Za-z0-9\-]{10,}"), "slack_token"),
    (re.compile(r"\bAKIA[0-9A-Z]{16}\b"), "aws_key"),
    (re.compile(r"(?i)\b(bearer)\s+[A-Za-z0-9._\-]{16,}"), "bearer"),
]


# Assignments need a judgement call, not a pattern. `maxTokens = 1048576`,
# `const apiKey = config.value` and `NOPASSWD: ALL` are configuration and code,
# and redacting them corrupts the transcripts this archive exists to preserve.
# Real credentials in a transcript look like an ENV assignment: an upper-case
# name with an underscore, and a value with a digit or a symbol.
_ASSIGNMENT = re.compile(
    r"\b([A-Z][A-Z0-9_]*(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD)[A-Z0-9_]*)"
    r"\s*[:=]\s*([\"']?)([^\s\"',;}\]){(]{16,})"
)


def looks_secret(value: str) -> bool:
    """True when a value looks like a credential rather than a number or code."""
    if len(value) < 16 or not any(c.isalpha() for c in value):
        return False  # 1048576 is a context window, not a key
    return (
        any(c.isdigit() for c in value)
        or any(not c.isalnum() for c in value)
        or len(value) >= 24  # a long all-alphabetic value is still suspicious
    )


def secret_kinds(text: str) -> list[str]:
    """Kinds of credential-shaped value in `text`.

    The archive redacts on ingest (a transcript is evidence and must be kept);
    capture REFUSES instead, because the inbox and docs/learnings are plain
    markdown in a public repo and a redacted lesson is a lesson nobody can
    trust to be complete. Same patterns, opposite decision, one source of truth
    for what counts as a credential.
    """
    kinds: list[str] = []
    for pattern, kind in _SECRETS:
        if pattern.search(text):
            kinds.append(kind)

    def flagged(match) -> bool:
        name = match.group(1)
        if "_" not in name and name not in ("KEY", "TOKEN", "SECRET", "PASSWORD"):
            return False
        return "REDACTED" not in match.group(3) and looks_secret(match.group(3))

    if any(flagged(m) for m in _ASSIGNMENT.finditer(text)):
        kinds.append("assignment")
    return kinds


def refuse_secrets(text: str, allow: bool, what: str) -> None:
    """Refuse to store a credential. `--allow-secret` is for patterns, not keys."""
    if allow:
        return
    kinds = secret_kinds(text)
    if not kinds:
        return
    die(
        f"refused: {what} looks like a credential ({', '.join(sorted(set(kinds)))}). "
        "This repo is public and the store is plain text — describe the shape "
        "(\"a ghp_ token\") instead, or pass --allow-secret when it really is a pattern.",
        1,
    )


def canonical(obj) -> str:
    """Stable JSON: sorted keys, no whitespace, so a digest means one thing."""
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def redact_text(text: str) -> tuple[str, int]:
    """Replace secrets with a marker; returns the text and how many were hit."""
    count = 0
    for pattern, kind in _SECRETS:
        marker = f"[REDACTED:{kind}]"
        if pattern.groups:
            text, hits = pattern.subn(lambda m, _marker=marker: f"{m.group(1)} {_marker}", text)
        else:
            text, hits = pattern.subn(marker, text)
        count += hits

    def swap(match) -> str:
        nonlocal count
        name = match.group(1)
        # An env-style name has an underscore, or is the bare word. That alone
        # drops `NOPASSWD`, which contains PASSWD but is a sudoers permission.
        if "_" not in name and name not in ("KEY", "TOKEN", "SECRET", "PASSWORD"):
            return match.group(0)
        if "REDACTED" in match.group(3) or not looks_secret(match.group(3)):
            return match.group(0)  # already marked, or not credential-shaped
        count += 1
        return f"{name} {match.group(2)}[REDACTED:assignment]"

    text = _ASSIGNMENT.sub(swap, text)
    return text, count


def redact_obj(obj, tally: list) -> object:
    if isinstance(obj, str):
        text, hits = redact_text(obj)
        tally[0] += hits
        return text
    if isinstance(obj, list):
        return [redact_obj(v, tally) for v in obj]
    if isinstance(obj, dict):
        return {k: redact_obj(v, tally) for k, v in obj.items()}
    return obj


def write_atomic(path: pathlib.Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(text)
    os.replace(tmp, path)


def store_message(doc: dict, dry_run: bool = False) -> tuple[str, bool]:
    """Write one message under its content digest. Returns (digest, created)."""
    body = canonical(doc)
    digest = hashlib.sha256(body.encode()).hexdigest()
    path = RAW_DIR / "messages" / digest[:2] / f"{digest}.json"
    if path.exists():
        return digest, False
    if not dry_run:
        write_atomic(path, body + "\n")
    return digest, True


# pi content parts are already close to ours; keep the mapping explicit rather
# than pass them through, so a harness reshaping its parts shows up as an
# unknown part instead of silently changing what we store.
def pi_parts(raw) -> list:
    if not isinstance(raw, list):
        raw = [{"type": "text", "text": "" if raw is None else raw}]
    parts = raw
    out = []
    for part in parts:
        if not isinstance(part, dict):
            out.append({"type": "text", "text": str(part)})
            continue
        kind = part.get("type")
        if kind == "text":
            out.append({"type": "text", "text": part.get("text", "")})
        elif kind == "thinking":
            out.append({"type": "reasoning", "text": part.get("thinking", "")})
        elif kind == "toolCall":
            out.append({
                "type": "tool_call",
                "id": part.get("id"),
                "name": part.get("name"),
                "arguments": part.get("arguments"),
            })
        else:
            out.append(part)  # unknown shape: keep it verbatim rather than lose it
    return out


def chain_turns(turns: list, session_id: str) -> list:
    """Chain turns so an edit to the archive is visible rather than only unverified."""
    prev_hash = hashlib.sha256(f"{GENESIS}:{session_id}".encode()).hexdigest()
    chained = []
    for turn in turns:
        digest = hashlib.sha256(canonical(turn).encode()).hexdigest()
        chained.append({**turn, "prev": prev_hash, "hash": digest})
        prev_hash = digest
    return chained


_PATH_KEYS = ("path", "file", "file_path", "filename", "target", "dir", "directory", "cwd")


_CMD_KEYS = ("cmd", "command", "script", "bash", "shell")


# Harnesses disagree on how a failed tool call is recorded: pi flags the result
# message, opencode puts `status: error` on the tool part, osaurus carries an
# HTTP status on the turn, and hermes records nothing at all. The phrase list is
# the same one the capture hooks use, so "what counts as a failure" stays
# consistent between the inbox and the graph.
_ERROR_PHRASE = re.compile(
    r"(?i)(no such file or directory|permission denied|command not found"
    r"|operation not permitted|traceback \(most recent call last\)|segmentation fault"
    r"|fatal:|exit code [1-9]|is not a function|unknown option|invalid option"
    r"|npm ERR!|\bpanic:|\bassertionerror\b"
    # A language error line starts with the exception's own name: `TypeError:`,
    # `Error:`, `json.decoder.JSONDecodeError:` — a capitalized identifier
    # ending in Error/Exception, or a bare `error:`/`exception:`. Anchored to
    # the line, because the edge extractor sees every tool output, not only the
    # failed ones: `isError: true,` and "`settings.json` is the exception: …"
    # are fields and prose, not failures.
    r"|^(?-i:(?:[A-Z][\w.]*?(?:Error|Exception)|Error|Exception|error|exception)):\s"
    # A test runner's verdict is uppercase and a word of its own: `FAIL
    # src/x.test.ts`, `FAILED test_x.py::test_y`. Lowercase `failed = False` is
    # code, and `fail=0` is not a verdict at all.
    r"|^\s*(?-i:FAIL|FAILED)(?:\s|$))")


def unwrap_output(text: str) -> str:
    """hermes stores a tool result as JSON: {"output": ..., "exit_code": ...}."""
    stripped = text.strip()
    if not stripped.startswith("{"):
        return text
    try:
        obj = json.loads(stripped)
    except json.JSONDecodeError:
        return text
    if isinstance(obj, dict):
        for key in ("output", "content", "message", "error"):
            value = obj.get(key)
            if isinstance(value, str) and value.strip():
                return value
    return text


_TRACEBACK = re.compile(r"(?i)^\s*traceback \(most recent call last\):")


# The line that ends a traceback: `TypeError: …`, `KeyError: 'x'`. The frames
# are indented, and a chained traceback has a prose separator, so neither
# matches — the last match is the exception the traceback was about.
_EXCEPTION_LINE = re.compile(r"^[A-Za-z_][\w.]*: \S")


def first_error_line(text: str) -> str:
    # Rich/IPython colorize a traceback, so the exception line starts with an
    # escape and `^Name:` would miss it; the hooks strip color before matching
    # for the same reason.
    lines = _ANSI.sub("", str(text or "")).splitlines()
    for index, line in enumerate(lines):
        if not _ERROR_PHRASE.search(line):
            continue
        if _TRACEBACK.match(line):
            # `Traceback (most recent call last):` is the banner, not the
            # failure: every Python crash has it, so a class of it would claim
            # "you hit this before" for unrelated bugs.
            for candidate in reversed(lines[index + 1:]):
                if _EXCEPTION_LINE.match(candidate.strip()):
                    return candidate.strip()[:160]
        return line.strip()[:160]
    return ""


def looks_like_path(value: str) -> bool:
    if not value or len(value) > 240 or "\n" in value:
        return False
    if value.startswith(("http://", "https://")):
        return False
    return value.startswith(("/", "~/", "./", "../")) or ("/" in value and " " not in value.strip())


def extract_edges(doc: dict, cwd: str | None) -> list:
    """Deterministic entities from a message: the things a provenance graph needs."""
    edges = []
    role = doc.get("role")

    for part in doc.get("content") or []:
        if part.get("type") != "tool_call":
            continue
        args = part.get("arguments")
        if args is None:
            args = part.get("input")
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except json.JSONDecodeError:
                args = {"raw": args}
        if not isinstance(args, dict):
            continue
        status = str(part.get("status") or "").lower()
        if status in ("error", "failed"):
            output = unwrap_output(str(part.get("output") or ""))
            # `rg`/`grep`/`glob` exit non-zero for "no matches", which is a
            # result, not a failure — the capture hooks learned this the same
            # way. Require a recognizable signature, or enough output to be a
            # real error rather than an empty result.
            signature = first_error_line(output)
            if not signature and len(output.strip()) >= 80:
                signature = output.strip().splitlines()[0][:160]
            if signature:
                edges.append(("error", signature))

        for key, value in args.items():
            if not isinstance(value, str) or not value.strip():
                continue
            low = key.lower()
            if low in _CMD_KEYS or (isinstance(value, str) and value.startswith("#!/")):
                edges.append(("command", value[:200]))
            elif low in _PATH_KEYS or looks_like_path(value):
                edges.append(("file", value[:200]))

    if role == "tool":
        text = unwrap_output(" ".join(str(p.get("text") or "") for p in doc.get("content") or ""))
        flagged = bool(doc.get("is_error")) or str(doc.get("status") or "").lower() in ("error", "failed")
        signature = first_error_line(text)
        if signature:
            edges.append(("error", signature))
        elif flagged and len(text.strip()) >= 80:
            edges.append(("error", text.strip().splitlines()[0][:160]))

    # Dedupe, and cap: a turn that touched 200 files is not more useful than one
    # that touched 20, but it is much more expensive to query.
    seen = set()
    unique = []
    for kind, value in edges:
        if kind == "file":
            value = str(pathlib.PurePath(value))
            if cwd and not value.startswith(("/", "~")) and (pathlib.Path(cwd) / value).exists():
                value = str(pathlib.Path(cwd) / value)
        key = (kind, value)
        if key in seen:
            continue
        seen.add(key)
        unique.append({"kind": kind, "dst": value})
        if len(unique) >= 25:
            break
    return unique


def write_session(harness: str, session_id: str, manifest: dict, turns: list, dry_run: bool) -> None:
    if dry_run:
        return
    stamp = str(manifest.get("started") or "")
    if len(stamp) >= 7 and stamp[4] == "-":
        year, month = stamp[:4], stamp[5:7]
    else:
        now = dt.datetime.now()
        year, month = now.strftime("%Y"), now.strftime("%m")
    out = RAW_DIR / "sessions" / harness / year / month / session_id
    write_atomic(out / "session.json", json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    write_atomic(out / "turns.jsonl", "".join(canonical(t) + "\n" for t in turns))

    edges = session_edges(manifest, turns)
    if edges:
        write_atomic(out / "edges.jsonl", "".join(canonical(e) + "\n" for e in edges))


def session_edges(manifest: dict, turns: list) -> list[dict]:
    """Edges are derived from the messages already on disk, so every importer
    gets them without knowing they exist — and a changed extractor can rebuild
    them from the log instead of re-ingesting it."""
    cwd = manifest.get("cwd")
    edges = []
    for turn in turns:
        digest = turn.get("msg")
        path = message_path(digest) if digest else None
        if not path or not path.exists():
            continue
        try:
            doc = json.loads(path.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        for edge in extract_edges(doc, cwd):
            edges.append({**edge, "turn": turn.get("i"), "ts": turn.get("ts")})
        # osaurus records an HTTP status per call rather than flagging content.
        status = turn.get("status")
        if isinstance(status, int) and status >= 400:
            edges.append({"kind": "error", "dst": f"http {status} {turn.get('path') or ''}".strip()[:160],
                          "turn": turn.get("i"), "ts": turn.get("ts")})
    return edges


def ms_to_iso(value) -> str | None:
    if not value:
        return None
    return dt.datetime.fromtimestamp(int(value) / 1000, dt.UTC).isoformat(timespec="milliseconds")


def cap_text(text, limit: int = 16 * 1024) -> str:
    """Keep head and tail of a large tool output (plan D5).

    Tool results are most of the bytes and least of the causal chain; a rendered
    build log or file dump pushes a session into the hundreds of KB without
    telling a later reader anything the head and tail do not.
    """
    if not isinstance(text, str) or len(text) <= limit:
        return text
    head = limit // 2
    tail = limit // 4
    digest = hashlib.sha256(text.encode()).hexdigest()[:12]
    return (
        text[:head]
        + f"\n…[truncated {len(text)} chars, sha256:{digest}]…\n"
        + text[-tail:]
    )


def ingest_jsonl_session(path: pathlib.Path, state: dict, dry_run: bool,
                         harness: str = "pi") -> dict:
    """Normalise one pi-style session file. OMP (a pi fork) writes the same v3 shape."""
    result = {"id": None, "turns": 0, "created": 0, "skipped": False}
    st = path.stat()
    key = str(path)
    prev = state["sessions"].get(key) or {}
    if prev.get("size") == st.st_size and prev.get("mtime_ns") == st.st_mtime_ns:
        result["skipped"] = True
        return result

    lines = []
    for line in path.read_text(errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            lines.append(json.loads(line))
        except json.JSONDecodeError:
            continue  # a half-written trailing line; the next pass picks it up

    head = next((o for o in lines if o.get("type") == "session"), {})
    session_id = str(head.get("id") or path.stem)
    result["id"] = session_id

    turns: list = []
    changes: list = []
    models: list = []
    tally = [0]
    usage = {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0, "reasoning": 0}
    cost = 0.0

    for obj in lines:
        kind = obj.get("type")
        if kind in ("model_change", "thinking_level_change"):
            changes.append({k: v for k, v in obj.items() if k != "type"} | {"type": kind})
            continue
        if kind != "message":
            continue

        msg = obj.get("message") or {}
        role = msg.get("role")
        if role == "toolResult":
            role = "tool"

        doc = {"v": 1, "role": role, "content": pi_parts(msg.get("content"))}
        if role == "tool":
            doc["tool_call_id"] = msg.get("toolCallId")
            doc["tool_name"] = msg.get("toolName")
            doc["is_error"] = msg.get("isError")
        doc = {k: v for k, v in doc.items() if v is not None}
        digest, created = store_message(redact_obj(doc, tally), dry_run)
        result["created"] += 1 if created else 0

        turn = {"i": len(turns), "ts": obj.get("timestamp"), "role": role, "msg": digest}
        if role == "assistant":
            turn.update({
                "model": msg.get("model"),
                "provider": msg.get("provider"),
                "thinking_level": msg.get("thinkingLevel"),
                "stop_reason": msg.get("stopReason"),
                "response_id": msg.get("responseId"),
                "duration_ms": msg.get("durationMs"),
            })
            turn = {k: v for k, v in turn.items() if v is not None}
            spend = msg.get("usage") or {}
            for src, dst in (("input", "input"), ("output", "output"), ("cacheRead", "cache_read"),
                             ("cacheWrite", "cache_write"), ("reasoning", "reasoning")):
                usage[dst] += int(spend.get(src) or 0)
            # OMP names the same field `reasoningTokens`; pi uses `reasoning`.
            usage["reasoning"] += int(spend.get("reasoningTokens") or 0)
            billed = spend.get("cost")
            if isinstance(billed, dict):
                cost += float(billed.get("total") or sum(
                    v for v in billed.values() if isinstance(v, (int, float))))
            elif isinstance(billed, (int, float)):
                cost += float(billed)
            model = msg.get("model")
            if model and model not in models:
                models.append(model)
        turns.append(turn)
        result["turns"] += 1

    # Chain the turns so a later edit to the archive is visible.
    chained = chain_turns(turns, session_id)

    started = head.get("timestamp") or (turns[0]["ts"] if turns else None)

    manifest = {
        "v": 1,
        "id": session_id,
        "harness": harness,
        "started": started,
        "ended": turns[-1]["ts"] if turns else started,
        "cwd": head.get("cwd"),
        "models": models or ([head.get("modelId")] if head.get("modelId") else []),
        "thinking_level": head.get("thinkingLevel"),
        "turns": len(chained),
        "usage": usage,
        "cost_usd": round(cost, 6),
        "redactions": tally[0],
        "retention": "hot",
        "changes": changes,
        "source": {"path": key, "size": st.st_size, "mtime_ns": st.st_mtime_ns},
    }

    write_session(harness, session_id, manifest, chained, dry_run)
    return result


def message_path(digest: str) -> pathlib.Path:
    return _MESSAGES / digest[:2] / f"{digest}.json"


def doc_text(doc: dict) -> str:
    content = doc.get("content")
    if isinstance(content, str):
        # Older records and hand-written fixtures keep the text flat; treating it
        # as one text part is the same answer as the list form.
        return content
    chunks = []
    for part in content or []:
        kind = part.get("type")
        if kind in ("text", "reasoning"):
            chunks.append(part.get("text") or "")
        elif kind == "tool_call":
            args = part.get("arguments") or part.get("input")
            chunks.append(f"{part.get('name')}({args if isinstance(args, str) else canonical(args)})")
    return "\n".join(c for c in chunks if c)


def message_text(digest: str) -> str:
    path = message_path(digest)
    if not path.exists():
        return ""
    try:
        doc = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return ""
    return doc_text(doc)


def doc_tool_status(doc: dict) -> tuple[str, str]:
    """(tool names, status) for one message: the result's tool, or the calls' names.

    A tool *result* is one tool and one verdict, which is the row a "which tool
    failed" query wants. An assistant row can call several tools; its status is
    an error only when a call says so, because pi and omp record the verdict on
    the result, not the call.
    """
    if doc.get("role") == "tool":
        return str(doc.get("tool_name") or ""), ("error" if doc.get("is_error") else "ok")
    names: list[str] = []
    flagged = False
    for part in doc.get("content") or []:
        if not isinstance(part, dict) or part.get("type") != "tool_call":
            continue
        name = part.get("name")
        if name and name not in names:
            names.append(name)
        if str(part.get("status") or "").lower() in ("error", "failed"):
            flagged = True
    # Hermes keeps its calls beside `content`, not inside it.
    for call in doc.get("tool_calls") or []:
        name = (call.get("function") or {}).get("name") if isinstance(call, dict) else None
        if name and name not in names:
            names.append(name)
    if not names:
        return "", ""
    return ",".join(names)[:120], ("error" if flagged else "")


def message_meta(digest: str) -> tuple[str, str, str]:
    """(text, tool, status) in one read: the index needs all three per turn."""
    path = message_path(digest)
    if not path.exists():
        return "", "", ""
    try:
        doc = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return "", "", ""
    tool, status = doc_tool_status(doc)
    return doc_text(doc), tool, status


def archive_index() -> dict:
    """digest -> [(harness, session, ts, role)] over the whole archive."""
    index: dict = {}
    for f in RAW_DIR.glob("sessions/*/*/*/*/turns.jsonl"):
        harness = f.parts[-5]
        session = f.parent.name
        try:
            lines = f.read_text().splitlines()
        except OSError:
            continue
        for line in lines:
            if not line.strip():
                continue
            turn = json.loads(line)
            index.setdefault(turn["msg"], []).append(
                (harness, session, turn.get("ts") or "", turn.get("role") or ""))
    return index


def archive_session_ids() -> list:
    return sorted(p.parent.name for p in RAW_DIR.glob("sessions/*/*/*/*/session.json"))
