"""Answer a failed tool call from the shared memory archive.

`transform_tool_result` runs after `post_tool_call` and before the result enters
context, and a plugin may replace the result string — the one injection point
hermes offers. (`post_tool_call`'s stdout JSON is parsed and then dropped, and
`pre_llm_call` only lands on the *next* turn's user message.)

Gated like the pi/omp extension, because recall costs a subprocess and a hint
costs attention: at most two lookups per failure class per session (a miss is
retried once — a busy machine can lose the first one to the timeout), three
hints per session, none for a search that found nothing (`rg` exit 1, `| head`
exit 141), and a miss returns the result untouched.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
from typing import Any, Dict, Optional

MEM = os.environ.get("MEM_BIN") or os.path.expanduser("~/bin/mem")
MAX_PER_SESSION = 3
MAX_QUERY = 4000
MAX_CHARS = 1200
# `mem prior` answers in 0.1-0.6 s on an idle machine; the hook runs on the
# caller's thread, so this is a ceiling, not a budget. 1.5 s lost the lookup
# while Electron was launching (2026-12-05: three desktop sessions, no hint),
# and the miss cache then silenced the class for the rest of the session.
TIMEOUT_SECONDS = 3.0
MAX_LOOKUP_ATTEMPTS = 2

# A search that found nothing is a result, not a failure.
SEARCH_TOOLS = {
    "grep", "rg", "find", "fd", "ag", "ack", "glob", "search_files", "list_files",
}
NEGATIVE_EXIT = {1, 141}

# A line that reports a failure rather than mentioning one: a tool prefix, a
# language error, a test runner's verdict (`FAIL`, `FAILED`, `npm ERR!`), or a
# stock phrase.
ERROR_LINE = re.compile(
    r"^[a-z][\w.+-]*:\s|fatal:|error:|Error:|panic:|Traceback|Exception|"
    r"No such file|Permission denied|command not found|operation not permitted|"
    r"unrecognized|invalid option|unknown option|FAIL(?:ED)?\b|npm ERR!|"
    r"error\[[A-Z]\d+\]",
    re.M,
)
EXIT_RE = re.compile(r"exit(?:ed)?(?: with)?(?: code)?[:= ]+(-?\d+)", re.I)
# A traceback's banner is the same for every Python crash; the failure is the
# exception line it ends with.
TRACEBACK = re.compile(r"(?i)^traceback \(most recent call last\):")
EXCEPTION_LINE = re.compile(r"^[A-Za-z_][\w.]*: \S")

# Per session: hints sent, classes answered, lookups already paid for (a miss is
# cached too). Bounded by the session count of one process.
_state: Dict[str, Dict[str, Any]] = {}


def _text(result: Any) -> str:
    if isinstance(result, str):
        # The terminal tool's result arrives as a JSON string; its `output` field
        # is the text, and matching on the envelope names no failure at all.
        if result.lstrip().startswith("{"):
            try:
                return _text(json.loads(result))
            except ValueError:
                return result
        return result
    if isinstance(result, dict):
        for key in ("output", "stdout", "content", "text"):
            value = result.get(key)
            if isinstance(value, str):
                # A field can itself hold the JSON envelope (`{"output": "{\"output\": …}"}`).
                return _text(value)
            if isinstance(value, dict):
                inner = value.get("output") or value.get("stdout")
                if isinstance(inner, str):
                    return _text(inner)
    return ""


def _exit_code(result: Any) -> Optional[int]:
    if isinstance(result, str):
        try:
            return _exit_code(json.loads(result))
        except ValueError:
            return None
    if isinstance(result, dict):
        for key in ("exit_code", "exitCode", "exit"):
            value = result.get(key)
            if isinstance(value, int):
                return value
        meta = result.get("metadata")
        if isinstance(meta, dict):
            for key in ("exit", "exit_code", "exitCode"):
                value = meta.get(key)
                if isinstance(value, int):
                    return value
        output = result.get("output")
        if isinstance(output, dict):
            for key in ("exitCode", "exit_code", "exit"):
                value = output.get(key)
                if isinstance(value, int):
                    return value
    return None


def _failure_line(text: str, exit_code: Optional[int]) -> str:
    cleaned = re.sub(r"\x1b\[[0-9;]*m", "", str(text or ""))
    lines = [line.strip() for line in cleaned.splitlines() if line.strip()]
    for index, line in enumerate(lines):
        if not ERROR_LINE.search(line):
            continue
        if TRACEBACK.match(line):
            for candidate in reversed(lines[index + 1:]):
                if EXCEPTION_LINE.match(candidate):
                    return candidate
        return line
    # Nothing error-shaped: on a negative exit the output is a search's result.
    if exit_code is not None and exit_code in NEGATIVE_EXIT:
        return ""
    return lines[0] if lines else ""


def _signature(line: str) -> str:
    out = re.sub(r"(?:/[\w.@+-]+){2,}", "<path>", line.lower())
    out = re.sub(r"\b[0-9a-f]{8}-[0-9a-f-]{20,}\b", "<id>", out)
    out = re.sub(r"\b\d+\b", "<n>", out)
    return out.strip()[:160]


def _lookup(line: str, session_id: Optional[str]) -> Optional[dict]:
    args = [MEM, "prior", line[:MAX_QUERY], "--harness", "hermes", "--json"]
    if session_id:
        args += ["--session", str(session_id)]
    try:
        proc = subprocess.run(
            args, capture_output=True, timeout=TIMEOUT_SECONDS, check=False
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    try:
        parsed = json.loads(proc.stdout.decode("utf-8", "replace"))
    except ValueError:
        return None
    useful = bool(parsed.get("fixes") or parsed.get("summaries") or parsed.get("seen"))
    return parsed if useful else None


def _format(prior: dict) -> str:
    fixes = (prior.get("fixes") or [])[:1]
    accounts = [] if fixes else (prior.get("summaries") or [])[:1]
    seen = (prior.get("seen") or [])[:2]
    if not fixes and not accounts and not seen:
        return ""
    klass = str(prior.get("class") or "")[:100]
    lines = [
        f'A prior session hit this same failure ("{klass}").',
        "From the memory archive — verify before trusting it:",
    ]
    for fix in fixes:
        body = " ".join(str(fix.get("fix") or fix.get("symptom") or fix.get("text") or "").split())[:320]
        if body:
            lines.append(f"  fix: {body}")
        if fix.get("rel"):
            lines.append(f"       ({fix['rel']})")
    for hit in accounts:
        body = " ".join(str(hit.get("text") or "").split())[:320]
        if not body:
            continue
        heading = f" ({hit['heading']})" if hit.get("heading") else ""
        lines.append(f"  session{heading}: {body}")
        if hit.get("anchor"):
            lines.append(f"       ({hit['anchor']})")
    for hit in seen:
        times = f" {hit['hits']}x" if (hit.get("hits") or 0) > 1 else ""
        when = f", last {hit['when']}" if hit.get("when") else ""
        lines.append(f"  seen{times}{when} — {hit.get('anchor')}")
    lines.append("Open one with `mem show <anchor>`; `recall` searches further.")
    return "\n".join(lines)[:MAX_CHARS]


def _rewrite(result: Any, hint: str) -> Optional[str]:
    """The result with the hint appended, as a string — the only shape the hook accepts."""
    if isinstance(result, dict):
        copy = dict(result)
        for key in ("output", "content", "text"):
            if isinstance(copy.get(key), str):
                copy[key] = copy[key] + "\n\n" + hint
                return json.dumps(copy, ensure_ascii=False)
        copy["output"] = hint
        return json.dumps(copy, ensure_ascii=False)
    if isinstance(result, str):
        try:
            parsed = json.loads(result)
        except ValueError:
            return result + "\n\n" + hint
        return _rewrite(parsed, hint)
    return None


def _on_transform_tool_result(
    tool_name: Optional[str] = None,
    result: Any = None,
    session_id: Optional[str] = None,
    status: Optional[str] = None,
    error_message: Optional[str] = None,
    **_: Any,
) -> Optional[str]:
    try:
        if tool_name in SEARCH_TOOLS:
            return None
        exit_code = _exit_code(result)
        if status != "error" and not exit_code:
            return None
        line = _failure_line(_text(result) or str(error_message or ""), exit_code)
        if not line:
            return None
        key = _signature(line)
        if not key:
            return None
        state = _state.setdefault(
            str(session_id or ""),
            {"count": 0, "seen": set(), "cache": {}, "attempts": {}},
        )
        if state["count"] >= MAX_PER_SESSION or key in state["seen"]:
            return None
        if key in state["cache"]:
            prior = state["cache"][key]
        else:
            prior = _lookup(line, session_id)
            attempts = state["attempts"].get(key, 0) + 1
            state["attempts"][key] = attempts
            # A miss is final only after the second look: the first one can lose
            # its timeout to a machine that is busy launching something else, and
            # a cached miss would silence the class for the rest of the session.
            if prior or attempts >= MAX_LOOKUP_ATTEMPTS:
                state["cache"][key] = prior
        if not prior:
            return None
        hint = _format(prior)
        if not hint:
            return None
        state["seen"].add(key)
        state["count"] += 1
        return _rewrite(result, hint)
    except Exception:  # noqa: BLE001 — a broken hint must never break the tool result
        return None


def register(ctx: Any) -> None:
    ctx.register_hook("transform_tool_result", _on_transform_tool_result)
