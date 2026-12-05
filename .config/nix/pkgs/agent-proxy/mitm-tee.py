"""Tee every LLM request/response to JSONL. Never modifies a byte.

Streaming (SSE) responses are teed chunk-by-chunk and written when the stream
ends — mitmproxy 12 has no `done` hook, so the end is detected from the
protocol's own terminator (`data: [DONE]` for OpenAI, `event: message_stop`
for Anthropic). Buffering instead would break token streaming in the TUI.
"""

import json
import os
import re
import time

OUT = os.path.expanduser(
    os.environ.get("WIRE_OUT", "~/.local/share/agents/wire/wire.jsonl")
)
HARNESS = os.environ.get("WIRE_HARNESS", "unknown")
MAX_BODY = 4 * 1024 * 1024
SSE_END = (b"[DONE]", b"message_stop", b"event: error")

# Each pattern captures only the PREFIX in group 1; the secret itself is outside
# the group and is replaced wholesale. Capturing the whole token and re-emitting
# `m.group(1) + "«redacted»"` writes the secret to the log and then labels it
# redacted — a redaction that leaks.
SECRETS = [
    re.compile(r"\b(sk-)[A-Za-z0-9_\-]{16,}"),
    re.compile(r"\b(ghp_)[A-Za-z0-9]{20,}"),
    re.compile(r"\b(github_pat_)[A-Za-z0-9_]{20,}"),
    re.compile(r"(?i)\b(bearer\s+)[A-Za-z0-9._\-]{16,}"),
    re.compile(r"(?i)(\"?api[_-]?key\"?\s*[:=]\s*\"?)[A-Za-z0-9._\-]{16,}"),
]


def scrub(text: str) -> str:
    for rx in SECRETS:
        text = rx.sub(lambda m: m.group(1) + "«redacted»", text)
    return text


def body_bytes(msg) -> bytes:
    try:
        return msg.content or b""
    except Exception:
        return b""


def as_obj(raw: bytes):
    if not raw:
        return None
    try:
        return json.loads(raw)
    except Exception:
        text = raw.decode("utf-8", "replace")
        if len(text) > MAX_BODY:
            text = text[:MAX_BODY] + f"…[{len(text)} bytes truncated]"
        return {"_raw": text}


def sse_chunks(raw: bytes):
    for line in raw.decode("utf-8", "replace").splitlines():
        line = line.strip()
        if line.startswith("data:"):
            payload = line[5:].strip()
            if payload and payload != "[DONE]":
                try:
                    yield json.loads(payload)
                except Exception:
                    continue


def sse_text(raw: bytes) -> str:
    out = []
    for obj in sse_chunks(raw):
        for ch in obj.get("choices") or []:
            d = ch.get("delta") or ch.get("message") or {}
            if isinstance(d.get("content"), str):
                out.append(d["content"])
        if obj.get("type") == "content_block_delta":
            d = obj.get("delta") or {}
            if isinstance(d.get("text"), str):
                out.append(d["text"])
    return "".join(out)


def sse_usage(raw: bytes):
    usage = None
    for obj in sse_chunks(raw):
        if obj.get("usage"):
            usage = obj["usage"]
        elif obj.get("message", {}).get("usage"):
            usage = obj["message"]["usage"]
    return usage


class Wire:
    def request(self, flow):
        flow.metadata["t0"] = time.time()

    def responseheaders(self, flow):
        ctype = flow.response.headers.get("content-type") or ""
        if "event-stream" not in ctype:
            return
        buf = bytearray()
        flow.metadata["sse"] = buf
        flow.metadata["sse_done"] = False

        def tee(chunk: bytes) -> bytes:
            buf.extend(chunk)
            if not flow.metadata.get("sse_done") and any(m in chunk for m in SSE_END):
                flow.metadata["sse_done"] = True
                self.write(flow, bytes(buf), streamed=True)
            return chunk

        flow.response.stream = tee

    def response(self, flow):
        if flow.metadata.get("sse") is not None:
            # Streamed: normally written by `tee` at the terminator; this is
            # the fallback for a stream that ended without one.
            if not flow.metadata.get("sse_done"):
                flow.metadata["sse_done"] = True
                self.write(flow, bytes(flow.metadata["sse"]), streamed=True)
            return
        self.write(flow, body_bytes(flow.response), streamed=False)

    def error(self, flow):
        if flow.metadata.get("sse") is not None and not flow.metadata.get("sse_done"):
            flow.metadata["sse_done"] = True
            self.write(flow, bytes(flow.metadata["sse"]), streamed=True)

    def write(self, flow, raw: bytes, streamed: bool):
        t0 = flow.metadata.get("t0")
        ctype = (flow.response.headers.get("content-type") or "") if flow.response else ""
        is_sse = streamed or "event-stream" in ctype or raw.startswith(b"data:")
        if is_sse:
            res_obj = {"_sse_text": sse_text(raw), "_sse_usage": sse_usage(raw),
                       "_sse_bytes": len(raw)}
        else:
            res_obj = as_obj(raw)
        usage = None
        if isinstance(res_obj, dict):
            usage = res_obj.get("usage") or res_obj.get("_sse_usage")
        rec = {
            "ts": time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(t0 or time.time())),
            "harness": HARNESS,
            "method": flow.request.method,
            "path": flow.request.path,
            "status": getattr(flow.response, "status_code", None),
            "dur_ms": int((time.time() - t0) * 1000) if t0 else None,
            "streamed": bool(is_sse),
            "req": as_obj(body_bytes(flow.request)),
            "res": res_obj,
            "usage": usage,
        }
        try:
            line = scrub(json.dumps(rec, ensure_ascii=False)) + "\n"
            with open(OUT, "a", encoding="utf-8") as fh:
                fh.write(line)
        except Exception as exc:  # never let logging break the proxy
            with open(OUT + ".err", "a") as fh:
                fh.write(f"{exc}\n")


addons = [Wire()]
