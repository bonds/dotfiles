"""The stdio MCP server for Osaurus and other clients."""

from __future__ import annotations

import json
import sys

from .core import HOME, RAW_DIR, _words
from .hot import mcp_query
from .query import anchor_text, recall_archive, recall_docs

#
# Osaurus can spawn a stdio MCP command on the host; verified 2026-10-26 with a
# probe that read all three memory paths as uid 501. That makes this the one
# integration that gives it the archive, without copying anything into its own
# memory store (which would duplicate, double-distil and decay).
#
# Read-only on purpose. The client called the probe tool twice in one session; a
# read is idempotent, a write would have filed the same lesson twice. Capture
# already flows from Osaurus through activity.sqlite ingestion.

MCP_TOOLS = [
    {
        "name": "recall",
        "description": (
            "Search Scott's accumulated memory before re-deriving an answer: every archived "
            "session from pi, opencode, hermes and osaurus, plus the curated notes in "
            "~/docs/learnings. Returns hits with session ids and [turn-N] anchors."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "words to look for"},
                "days": {"type": "integer", "description": "how far back (default 365)"},
                "limit": {"type": "integer", "description": "hits per source (default 6)"},
                "source": {"type": "string", "enum": ["all", "archive", "docs"]},
            },
            "required": ["query"],
        },
    },
    {
        "name": "show",
        "description": (
            "Print the turns of an archived session by anchor, e.g. "
            "session://opencode/ses_abc#turn-12, to check the evidence behind a recall hit."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"anchor": {"type": "string"}},
            "required": ["anchor"],
        },
    },
    {
        "name": "learnings",
        "description": "List the curated domain lessons in ~/docs/learnings: date, slug and title.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "query",
        "description": (
            "Run one read-only SELECT/WITH statement over the archive index: "
            "sessions(harness, session, started, ended, cwd, turns, models, summary), "
            "turns(harness, session, i, ts, role, digest, tool, status, model, text), "
            "edges(harness, session, i, ts, kind, dst) with kind file|command|error, "
            "scent (FTS5: where scent match 'words'). Use it for what text search cannot "
            "answer — which sessions touched a path, where a command failed, which repos "
            "were active in a date range. Then `show` an anchor for the verbatim turn."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "sql": {"type": "string", "description": "one SELECT or WITH statement"},
                "limit": {"type": "integer", "description": "rows (default 50)"},
            },
            "required": ["sql"],
        },
    },
]


def mcp_recall(arguments: dict) -> str:
    words = _words(str(arguments.get("query") or ""))
    if not words:
        raise ValueError("query is required")
    days = int(arguments.get("days") or 365)
    limit = int(arguments.get("limit") or 6)
    source = str(arguments.get("source") or "all")
    hits = []
    if source in ("all", "archive") and (RAW_DIR / "messages").is_dir():
        hits.extend(recall_archive(words, days, limit))
    if source in ("all", "docs"):
        hits.extend(recall_docs(words, days, limit, False))
    def tie(h):
        return (h.get("score", 0), h["when"], h.get("anchor") or h.get("doc") or h["session"])
    curated = sorted((h for h in hits if h["source"].startswith("docs/")),
                     key=tie, reverse=True)
    evidence = sorted((h for h in hits if not h["source"].startswith("docs/")),
                      key=tie, reverse=True)
    lines = []
    for group, cap in ((curated, limit), (evidence, limit * 2)):
        for h in group[:cap]:
            role = f" ({h['role']})" if h.get("role") else ""
            anchor = f"  {h['anchor']}" if h.get("anchor") else ""
            lines.append(f"{h['when'][:16]}  {h['source']}  {h['session']}{role}{anchor}")
            lines.append(f"    {h['text']}")
    if not lines:
        return f"Nothing matching {' '.join(words)}."
    return "\n".join(lines)


def mcp_learnings(_arguments: dict) -> str:
    rows = []
    for path in sorted((HOME / "docs" / "learnings").glob("*.md")):
        if path.name == "README.md":
            continue
        title = ""
        for line in path.read_text().splitlines():
            if line.startswith("# "):
                title = line[2:].strip()
                break
        rows.append(f"{path.name[:10]}  {path.stem}  {title}")
    return "\n".join(rows) or "No learnings recorded."


def mcp_call(name: str, arguments: dict) -> dict:
    handler = {"recall": mcp_recall, "learnings": mcp_learnings, "query": mcp_query}.get(name)
    try:
        if name == "show":
            text = anchor_text(str(arguments.get("anchor") or ""))
        elif handler:
            text = handler(arguments)
        else:
            return {"content": [{"type": "text", "text": f"unknown tool {name}"}],
                    "isError": True}
    except ValueError as exc:
        return {"content": [{"type": "text", "text": str(exc)}], "isError": True}
    return {"content": [{"type": "text", "text": text}]}


def cmd_mcp(_args) -> int:
    out = sys.stdout.buffer

    def send(payload: dict, framed: bool) -> None:
        body = json.dumps(payload).encode()
        out.write((b"Content-Length: %d\r\n\r\n" % len(body) + body) if framed else body + b"\n")
        out.flush()

    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return 0
        framed = line.lower().startswith(b"content-length:")
        if framed:
            try:
                length = int(line.split(b":", 1)[1].strip())
            except ValueError:
                continue
            while True:
                header = sys.stdin.buffer.readline()
                if header in (b"\r\n", b"\n", b""):
                    break
            payload = sys.stdin.buffer.read(length).decode("utf-8", "replace")
        else:
            payload = line.decode("utf-8", "replace").strip()
            if not payload:
                continue

        try:
            message = json.loads(payload)
        except json.JSONDecodeError:
            continue

        method = message.get("method")
        ident = message.get("id")

        if method == "initialize":
            send({"jsonrpc": "2.0", "id": ident, "result": {
                "protocolVersion": (message.get("params") or {}).get("protocolVersion", "2024-11-05"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "mem", "version": "1.0.0"}}}, framed)
        elif method in ("notifications/initialized", "notifications/cancelled"):
            continue
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": ident, "result": {"tools": MCP_TOOLS}}, framed)
        elif method == "tools/call":
            params = message.get("params") or {}
            send({"jsonrpc": "2.0", "id": ident,
                  "result": mcp_call(str(params.get("name") or ""),
                                     params.get("arguments") or {})}, framed)
        elif method == "ping":
            send({"jsonrpc": "2.0", "id": ident, "result": {}}, framed)
        elif ident is not None:
            send({"jsonrpc": "2.0", "id": ident,
                  "error": {"code": -32601, "message": f"unknown method {method}"}}, framed)
