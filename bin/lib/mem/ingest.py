"""Importers for pi, omp, opencode, hermes, and osaurus sessions."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import pathlib
import re
import sqlite3

from .archive import (
    canonical,
    cap_text,
    chain_turns,
    ingest_jsonl_session,
    ms_to_iso,
    redact_obj,
    store_message,
    write_atomic,
    write_session,
)
from .core import (
    HERMES_DB,
    OMP_SESSIONS,
    OPENCODE_DB,
    OSAURUS_DB,
    PI_SESSIONS,
    RAW_DIR,
    RUN_STATE,
    SESSION_FILE_RE,
    die,
)


#
# opencode's V2 store keeps one row per turn in `session_message` (type + seq +
# a JSON `data`), which is both simpler and richer than the V1 message/part
# pair: it carries the composed system prompt as text, and the compaction events
# with their summaries. Those compaction rows are why this reads V2 — they are
# the pre-compaction narrative that D17 says an archive must not lose.

_OPENCODE_ROLES = {
    "user": "user",
    "assistant": "assistant",
    "system": "system",
    "synthetic": "synthetic",
    "compaction": "compaction",
}


_EVENT_TYPES = ("idle", "model-switched", "agent-switched")


def opencode_parts(content) -> list:
    out = []
    for part in content or []:
        if not isinstance(part, dict):
            out.append({"type": "text", "text": str(part)})
            continue
        kind = part.get("type")
        if kind == "text":
            out.append({"type": "text", "text": part.get("text", "")})
        elif kind == "reasoning":
            out.append({"type": "reasoning", "text": part.get("text", "")})
        elif kind == "tool":
            state = part.get("state") or {}
            out.append({
                "type": "tool_call",
                "id": part.get("id"),
                "name": part.get("name"),
                "status": state.get("status"),
                "input": state.get("input"),
                "output": cap_text(state.get("output")),
            })
        else:
            out.append(part)
    return out


def ingest_opencode_session(con, sess, state: dict, dry_run: bool) -> dict:
    result = {"id": sess["id"], "turns": 0, "created": 0, "skipped": False}
    count, max_seq = con.execute(
        "select count(*), coalesce(max(seq), 0) from session_message where session_id = ?",
        (sess["id"],),
    ).fetchone()
    count, max_seq = int(count or 0), int(max_seq or 0)
    if not count:
        result["skipped"] = True
        return result

    prev = state["sessions"].get(sess["id"]) or {}
    if prev.get("count") == count and prev.get("seq") == max_seq:
        result["skipped"] = True
        return result

    turns: list = []
    models: list = []
    tally = [0]

    for kind, seq, ts_ms, data in con.execute(
        "select type, seq, time_created, data from session_message"
        " where session_id = ? order by seq",
        (sess["id"],),
    ):
        try:
            payload = json.loads(data)
        except json.JSONDecodeError:
            continue

        role = _OPENCODE_ROLES.get(kind, "event")
        if kind == "assistant":
            parts = opencode_parts(payload.get("content"))
        elif kind == "compaction":
            parts = [{"type": "text", "text": cap_text(payload.get("summary") or "")}]
        elif kind in _EVENT_TYPES:
            parts = [{"type": "event", "name": kind,
                      "data": {k: v for k, v in payload.items() if k != "time"}}]
        else:
            parts = [{"type": "text", "text": payload.get("text") or ""}]

        doc = {"v": 1, "role": role, "content": parts}
        if kind == "compaction":
            doc["status"] = payload.get("status")
            doc["reason"] = payload.get("reason")
        doc = {k: v for k, v in doc.items() if v is not None}
        digest, created = store_message(redact_obj(doc, tally), dry_run)
        result["created"] += 1 if created else 0

        turn = {"i": len(turns), "seq": seq, "ts": ms_to_iso(ts_ms), "role": role, "msg": digest}
        if kind == "assistant":
            model = payload.get("model") or {}
            turn.update({
                "model": model.get("id"),
                "provider": model.get("providerID"),
                "variant": model.get("variant"),
                "agent": payload.get("agent"),
                "cost_usd": payload.get("cost"),
            })
            if model.get("id") and model["id"] not in models:
                models.append(model["id"])
        turns.append({k: v for k, v in turn.items() if v is not None})
        result["turns"] += 1

    chained = chain_turns(turns, sess["id"])
    started = ms_to_iso(sess["time_created"])
    manifest = {
        "v": 1,
        "id": sess["id"],
        "harness": "opencode",
        "parent": sess["parent_id"],
        "started": started,
        "ended": ms_to_iso(sess["time_updated"]) or (turns[-1]["ts"] if turns else started),
        "cwd": sess["directory"],
        "title": sess["title"],
        "agent": sess["agent"],
        "models": models or ([sess["model"]] if sess["model"] else []),
        "turns": len(chained),
        "usage": {
            "input": int(sess["tokens_input"] or 0),
            "output": int(sess["tokens_output"] or 0),
            "cache_read": int(sess["tokens_cache_read"] or 0),
            "cache_write": int(sess["tokens_cache_write"] or 0),
            "reasoning": int(sess["tokens_reasoning"] or 0),
        },
        "cost_usd": round(float(sess["cost"] or 0), 6),
        "redactions": tally[0],
        "retention": "hot",
        "source": {"db": str(OPENCODE_DB), "session_id": sess["id"],
                   "seq": max_seq, "count": count},
    }
    write_session("opencode", sess["id"], manifest, chained, dry_run)
    result["count"] = count
    result["seq"] = max_seq
    return result


#
# hermes never rewrites a message's content. Compaction flags the originals
# (`active=0, compacted=0`) and clones the carried tail under fresh ids
# (hermes_state_messages.py), so the archive can keep a plain snapshot of every
# row and still preserve what compaction did: the originals are still there,
# flagged, and the clones carry new ids.
#
# Two consequences drive the code below. The watermark must hash the flags as
# well as the content, because flags change without content changing. And the
# system prompt is not in `messages` at all — only a hash is on the session row,
# with the text in `system_prompts`, so it is joined and stored as its own
# content-addressed message.

_HERMES_SQL = """
select id, role, content, tool_calls, tool_call_id, tool_name, api_content,
       reasoning_content, timestamp, token_count, finish_reason,
       active, compacted, display_order
  from messages where session_id = ? order by id
"""


def sec_to_iso(value) -> str | None:
    if not value:
        return None
    return dt.datetime.fromtimestamp(float(value), dt.timezone.utc).isoformat(timespec="milliseconds")


def hermes_digest(rows) -> str:
    """Hash everything that can change without a row being added."""
    seen = []
    for r in rows:
        seen.append([
            r["id"],
            hashlib.sha256((r["content"] or "").encode()).hexdigest()[:16],
            hashlib.sha256((r["tool_calls"] or "").encode()).hexdigest()[:16],
            hashlib.sha256((r["api_content"] or "").encode()).hexdigest()[:16],
            int(r["active"] or 0),
            int(r["compacted"] or 0),
        ])
    return hashlib.sha256(canonical(seen).encode()).hexdigest()


def ingest_hermes_session(con, sess, state: dict, dry_run: bool) -> dict:
    sid = sess["id"]
    result = {"id": sid, "turns": 0, "created": 0, "skipped": False}

    rows = con.execute(_HERMES_SQL, (sid,)).fetchall()
    if not rows:
        result["skipped"] = True
        return result

    digest = hermes_digest(rows)
    prev = state["sessions"].get(sid) or {}
    if prev.get("digest") == digest:
        result["skipped"] = True
        return result

    turns: list = []
    tally = [0]
    started = sec_to_iso(sess["started_at"]) or sec_to_iso(rows[0]["timestamp"])

    # The system prompt comes from `system_prompts` by hash, not from `messages`.
    prompt_hash = sess["system_prompt_hash"]
    if prompt_hash:
        hit = con.execute(
            "select prompt from system_prompts where hash = ?", (prompt_hash,)
        ).fetchone()
        if hit and hit["prompt"]:
            doc = redact_obj({"v": 1, "role": "system",
                              "content": [{"type": "text", "text": hit["prompt"]}]}, tally)
            msg, created = store_message(doc, dry_run)
            result["created"] += 1 if created else 0
            turns.append({"i": 0, "ts": started, "role": "system", "msg": msg,
                          "synthetic": True, "prompt_hash": prompt_hash})
            result["turns"] += 1

    for r in rows:
        role = r["role"] or "unknown"
        parts = [{"type": "text", "text": (cap_text(r["content"]) if role == "tool" else (r["content"] or ""))}]
        if r["reasoning_content"]:
            parts.append({"type": "reasoning", "text": r["reasoning_content"]})

        doc = {"v": 1, "role": role, "content": parts}
        if r["tool_calls"]:
            try:
                doc["tool_calls"] = json.loads(r["tool_calls"])
            except json.JSONDecodeError:
                doc["tool_calls_raw"] = r["tool_calls"]
        if r["tool_call_id"]:
            doc["tool_call_id"] = r["tool_call_id"]
        if r["tool_name"]:
            doc["tool_name"] = r["tool_name"]
        if r["api_content"]:
            # Byte-fidelity sidecar: the exact string sent to the API when it
            # differed from `content` (hermes_state_messages.py).
            doc["api_content"] = cap_text(r["api_content"])
        doc = {k: v for k, v in doc.items() if v is not None}

        msg, created = store_message(redact_obj(doc, tally), dry_run)
        result["created"] += 1 if created else 0

        turn = {
            "i": len(turns),
            "src_id": r["id"],
            "ts": sec_to_iso(r["timestamp"]),
            "role": role,
            "msg": msg,
            "active": int(r["active"] or 0),
            "compacted": int(r["compacted"] or 0),
        }
        if r["display_order"] is not None:
            turn["display_order"] = r["display_order"]
        if r["token_count"]:
            turn["tokens"] = r["token_count"]
        if r["finish_reason"]:
            turn["finish_reason"] = r["finish_reason"]
        turns.append(turn)
        result["turns"] += 1

    chained = chain_turns(turns, sid)
    manifest = {
        "v": 1,
        "id": sid,
        "harness": "hermes",
        "parent": sess["parent_session_id"],
        "started": started,
        "ended": sec_to_iso(sess["ended_at"]) or sec_to_iso(rows[-1]["timestamp"]),
        "cwd": sess["cwd"],
        "title": sess["title"],
        "git_branch": sess["git_branch"],
        "model": sess["model"],
        "model_config": sess["model_config"],
        "system_prompt_hash": prompt_hash,
        "turns": len(chained),
        "usage": {
            "input": int(sess["input_tokens"] or 0),
            "output": int(sess["output_tokens"] or 0),
            "cache_read": int(sess["cache_read_tokens"] or 0),
            "cache_write": int(sess["cache_write_tokens"] or 0),
            "reasoning": int(sess["reasoning_tokens"] or 0),
        },
        "cost_usd": round(float(sess["actual_cost_usd"] or sess["estimated_cost_usd"] or 0), 6),
        "cost_source": sess["cost_source"],
        "redactions": tally[0],
        "retention": "hot",
        "source": {"db": str(HERMES_DB), "session_id": sid,
                   "messages": len(rows), "digest": digest},
    }
    write_session("hermes", sid, manifest, chained, dry_run)
    result["digest"] = digest
    return result


#
# osaurus is the only harness whose log already contains the wire bodies
# (`wireRequestBody` / `wireResponseBody`), so nothing here has to reconstruct
# what was sent. It is also the only one that streams: most responses are SSE
# with `data: [DONE]`, so the parser reassembles deltas rather than reading a
# `choices[0].message`.
#
# Two filters matter. `/internal/...` paths are utility calls (chat titles,
# memory distillation) with synthetic prompts, not conversation. And Chat UI
# rows carry no `session_id` — their conversation identity is the first segment
# of `request_id` (`<chat-uuid>:<turn>:r0-...`), which is what groups them.

_OSAURUS_SQL = """
select seq, ts_ms, source, path, status, model, provider_id, agent_id, agent_name,
       session_id, turn_id, request_id, input_tokens, output_tokens, duration_ms,
       error_message, payload
  from activity
 where category = 'inference' and path not like '/internal/%'
 order by seq
"""


def osaurus_session_key(row) -> str | None:
    if row["session_id"]:
        return row["session_id"]
    rid = row["request_id"] or ""
    if ":" in rid:
        return "chat-" + rid.split(":", 1)[0].lower()
    return None


def openai_parts(msg: dict) -> list:
    """Normalise an OpenAI-shaped message, as found in a request body."""
    parts = []
    content = msg.get("content")
    if isinstance(content, str) and content:
        parts.append({"type": "text", "text": cap_text(content)})
    elif isinstance(content, list):
        for part in content:
            if isinstance(part, dict) and part.get("type") == "text":
                parts.append({"type": "text", "text": part.get("text", "")})
            elif isinstance(part, dict):
                parts.append(part)
    if msg.get("reasoning_content"):
        parts.append({"type": "reasoning", "text": msg["reasoning_content"]})
    for call in msg.get("tool_calls") or []:
        fn = call.get("function") or {}
        parts.append({"type": "tool_call", "id": call.get("id"),
                      "name": fn.get("name"), "arguments": fn.get("arguments")})
    return parts


def parse_osaurus_completion(body) -> dict:
    """Reassemble a completion from a JSON body or an SSE stream."""
    text = (body or "").strip()
    if not text:
        return {"parts": [], "usage": None, "finish_reason": None}

    if not text.startswith("data:"):
        try:
            obj = json.loads(text)
        except json.JSONDecodeError:
            return {"parts": [{"type": "text", "text": cap_text(text)}],
                    "usage": None, "finish_reason": None, "raw": True}
        choices = obj.get("choices") or []
        if not choices:
            return {"parts": [], "usage": obj.get("usage"), "finish_reason": None}
        msg = choices[0].get("message") or {}
        return {"parts": openai_parts(msg), "usage": obj.get("usage"),
                "finish_reason": choices[0].get("finish_reason")}

    said: list = []
    tools: dict = {}
    usage = None
    finish = None
    for line in text.splitlines():
        line = line.strip()
        if not line.startswith("data:"):
            continue
        chunk = line[5:].strip()
        if not chunk or chunk == "[DONE]":
            continue
        try:
            obj = json.loads(chunk)
        except json.JSONDecodeError:
            continue  # a body truncated at the 256 KiB cap ends mid-chunk
        if obj.get("usage"):
            usage = obj["usage"]
        for choice in obj.get("choices") or []:
            delta = choice.get("delta") or {}
            if delta.get("content"):
                said.append(delta["content"])
            # Providers disagree on the key: OpenAI-compatible ones use
            # `reasoning_content`, OpenRouter-shaped ones use `reasoning`.
            reasoning_delta = delta.get("reasoning_content") or delta.get("reasoning")
            if reasoning_delta:
                tools.setdefault("_reasoning", []).append(reasoning_delta)
            for call in delta.get("tool_calls") or []:
                slot = tools.setdefault(call.get("index", 0),
                                        {"id": None, "name": None, "arguments": ""})
                if call.get("id"):
                    slot["id"] = call["id"]
                fn = call.get("function") or {}
                if fn.get("name"):
                    slot["name"] = fn["name"]
                if fn.get("arguments"):
                    slot["arguments"] += fn["arguments"]
            if choice.get("finish_reason"):
                finish = choice["finish_reason"]

    parts = []
    reasoning = tools.pop("_reasoning", None)
    if reasoning:
        parts.append({"type": "reasoning", "text": "".join(reasoning)})
    if said:
        parts.append({"type": "text", "text": "".join(said)})
    for _, slot in sorted(tools.items()):
        parts.append({"type": "tool_call", "id": slot["id"], "name": slot["name"],
                      "arguments": slot["arguments"]})
    # An SSE body that never reached `[DONE]` was cut at the 256 KiB capture
    # cap. Say so on the record: a truncated answer that looks complete is
    # worse than one that admits it.
    truncated = not text.rstrip().endswith("[DONE]")
    return {"parts": parts, "usage": usage, "finish_reason": finish,
            "truncated": truncated}


def ingest_osaurus_session(rows, key: str, state: dict, dry_run: bool) -> dict:
    result = {"id": key, "turns": 0, "created": 0, "skipped": False, "count": len(rows),
              "seq": max(int(r["seq"]) for r in rows)}
    prev = state["sessions"].get(key) or {}
    if prev.get("count") == result["count"] and prev.get("seq") == result["seq"]:
        result["skipped"] = True
        return result

    turns: list = []
    models: list = []
    sources: list = []
    tally = [0]
    usage = {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0, "reasoning": 0}
    duration = 0.0
    last_digest = None
    system_stored = False

    for row in rows:
        try:
            payload = json.loads(row["payload"])
        except json.JSONDecodeError:
            continue
        if row["source"] and row["source"] not in sources:
            sources.append(row["source"])

        body = payload.get("wireRequestBody") or payload.get("requestBody") or ""
        try:
            request = json.loads(body) if body else {}
        except json.JSONDecodeError:
            request = {}
        messages = request.get("messages") or []

        # The system prompt is the same on every call in a session; store once.
        if messages and messages[0].get("role") == "system" and not system_stored:
            doc = {"v": 1, "role": "system", "content": openai_parts(messages[0])}
            msg, created = store_message(redact_obj(doc, tally), dry_run)
            result["created"] += 1 if created else 0
            turns.append({"i": 0, "ts": ms_to_iso(row["ts_ms"]), "role": "system",
                          "msg": msg, "synthetic": True})
            system_stored = True
            last_digest = msg
            result["turns"] += 1

        # And the message that triggered this call is the last one in the array.
        if messages:
            prompt = messages[-1]
            doc = {"v": 1, "role": prompt.get("role") or "user",
                   "content": openai_parts(prompt)}
            if prompt.get("tool_call_id"):
                doc["tool_call_id"] = prompt["tool_call_id"]
            doc = {k: v for k, v in doc.items() if v is not None}
            digest, created = store_message(redact_obj(doc, tally), dry_run)
            result["created"] += 1 if created else 0
            if digest != last_digest:
                turns.append({"i": len(turns), "ts": ms_to_iso(row["ts_ms"]),
                              "role": doc["role"], "msg": digest})
                last_digest = digest
                result["turns"] += 1

        completion = parse_osaurus_completion(
            payload.get("wireResponseBody") or payload.get("responseBody"))
        doc = {"v": 1, "role": "assistant", "content": completion["parts"]}
        if completion.get("raw"):
            doc["raw"] = True
        if completion.get("truncated"):
            doc["truncated"] = True
        doc = {k: v for k, v in doc.items() if v is not None}
        digest, created = store_message(redact_obj(doc, tally), dry_run)
        result["created"] += 1 if created else 0

        model = payload.get("model") or row["model"]
        if model and model not in models:
            models.append(model)
        spend = completion.get("usage") or {}
        usage["input"] += int(spend.get("prompt_tokens") or payload.get("inputTokens") or 0)
        usage["output"] += int(spend.get("completion_tokens") or payload.get("outputTokens") or 0)
        cached = (spend.get("prompt_tokens_details") or {}).get("cached_tokens")
        if cached:
            usage["cache_read"] += int(cached)
        if payload.get("durationMs"):
            duration += float(payload["durationMs"])

        turn = {
            "i": len(turns),
            "seq": int(row["seq"]),
            "ts": ms_to_iso(row["ts_ms"]),
            "role": "assistant",
            "msg": digest,
            "model": model,
            "provider": row["provider_id"],
            "path": row["path"],
            "status": row["status"],
            "duration_ms": round(float(row["duration_ms"]), 1) if row["duration_ms"] else None,
            "finish_reason": completion.get("finish_reason"),
            "prompt_messages": len(messages),
            "truncated": completion.get("truncated"),
        }
        turns.append({k: v for k, v in turn.items() if v is not None})
        last_digest = digest
        result["turns"] += 1

    chained = chain_turns(turns, key)
    first = rows[0]
    manifest = {
        "v": 1,
        "id": key,
        "harness": "osaurus",
        "started": ms_to_iso(first["ts_ms"]),
        "ended": ms_to_iso(rows[-1]["ts_ms"]),
        "agent_id": first["agent_id"],
        "agent_name": first["agent_name"],
        "sources": sources,
        "models": models,
        "calls": len(rows),
        "turns": len(chained),
        "usage": usage,
        "avg_duration_ms": round(duration / len(rows), 1) if rows else None,
        "redactions": tally[0],
        "retention": "hot",
        "source": {"db": str(OSAURUS_DB), "category": "inference",
                   "seq": result["seq"], "count": result["count"]},
    }
    write_session("osaurus", key, manifest, chained, dry_run)
    return result


def _ingest_state(harness: str) -> tuple[pathlib.Path, dict]:
    path = RAW_DIR / "state" / f"{harness}.json"
    state = {"v": 1, "sessions": {}}
    if path.exists():
        try:
            state = json.loads(path.read_text())
        except json.JSONDecodeError:
            die(f"corrupt ingest state at {path}; move it aside to rebuild", 1)
    state.setdefault("sessions", {})
    return path, state


def _record_ingest_run(harness: str, processed: int, skipped: int) -> None:
    runs = {}
    if RUN_STATE.exists():
        try:
            runs = json.loads(RUN_STATE.read_text())
        except json.JSONDecodeError:
            runs = {}
    runs[harness] = {
        "ran": dt.datetime.now().isoformat(timespec="seconds"),
        "processed": processed,
        "skipped": skipped,
    }
    RUN_STATE.parent.mkdir(parents=True, exist_ok=True)
    write_atomic(RUN_STATE, json.dumps(runs, indent=2, sort_keys=True) + "\n")


def _finish_ingest(harness, args, state_path, state, processed, turns, created, skipped) -> int:
    # Only touch the archive's state when something changed, so a no-op run leaves
    # the archive repo clean — that is what makes `git status` usable as an
    # idempotence check. The run stamp lives outside the archive and is written
    # every time, so "ran and found nothing" stays distinguishable from "did not
    # run" (which is what `mem doctor` needs to know).
    if not args.dry_run:
        if processed:
            state["updated"] = dt.datetime.now().isoformat(timespec="seconds")
            write_atomic(state_path, json.dumps(state, indent=2, sort_keys=True) + "\n")
        _record_ingest_run(harness, processed, skipped)
    verb = "would ingest" if args.dry_run else "ingested"
    print(f"mem: {verb} {processed} {harness} session(s): {turns} turn(s), "
          f"{created} new message(s), {skipped} unchanged")
    print(f"mem: archive at {RAW_DIR}")
    return 0


def _ingest_jsonl(args, harness: str, root: pathlib.Path,
                  pattern: re.Pattern | None = None) -> int:
    if not root.is_dir():
        die(f"no {harness} sessions at {root}", 1)
    state_path, state = _ingest_state(harness)
    processed = skipped = turns = created = 0
    for path in sorted(root.rglob("*.jsonl")):
        if pattern is not None and not pattern.match(path.name):
            continue
        result = ingest_jsonl_session(path, state, args.dry_run, harness)
        if result["skipped"]:
            skipped += 1
            continue
        processed += 1
        turns += result["turns"]
        created += result["created"]
        if not args.dry_run:
            st = path.stat()
            state["sessions"][str(path)] = {
                "size": st.st_size,
                "mtime_ns": st.st_mtime_ns,
                "id": result["id"],
                "updated": dt.datetime.now().isoformat(timespec="seconds"),
            }
    return _finish_ingest(harness, args, state_path, state, processed, turns, created, skipped)


def _ingest_pi(args) -> int:
    return _ingest_jsonl(args, "pi", PI_SESSIONS)


def _ingest_omp(args) -> int:
    return _ingest_jsonl(args, "omp", OMP_SESSIONS, SESSION_FILE_RE)


def _ingest_opencode(args) -> int:
    if not OPENCODE_DB.exists():
        die(f"no opencode database at {OPENCODE_DB}", 1)
    state_path, state = _ingest_state("opencode")
    processed = skipped = turns = created = 0
    con = sqlite3.connect(f"file:{OPENCODE_DB}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    try:
        rows = con.execute(
            "select id, parent_id, directory, title, agent, model, cost,"
            " tokens_input, tokens_output, tokens_reasoning,"
            " tokens_cache_read, tokens_cache_write, time_created, time_updated"
            # session_v2, not session: V1 stopped being written on 2026-09-30
            # while V2 kept going, and messages are keyed to V2 ids. Reading V1
            # silently archived a month-stale subset (479 of 518 sessions).
            " from session_v2 order by time_created"
        ).fetchall()
        for sess in rows:
            result = ingest_opencode_session(con, sess, state, args.dry_run)
            if result["skipped"]:
                skipped += 1
                continue
            processed += 1
            turns += result["turns"]
            created += result["created"]
            if not args.dry_run:
                state["sessions"][sess["id"]] = {
                    "count": result.get("count"),
                    "seq": result.get("seq"),
                    "updated": dt.datetime.now().isoformat(timespec="seconds"),
                }
    finally:
        con.close()
    return _finish_ingest("opencode", args, state_path, state, processed, turns, created, skipped)


def _ingest_hermes(args) -> int:
    if not HERMES_DB.exists():
        die(f"no hermes database at {HERMES_DB}", 1)
    state_path, state = _ingest_state("hermes")
    processed = skipped = turns = created = 0
    try:
        con = sqlite3.connect(f"file:{HERMES_DB}?mode=ro", uri=True, timeout=10)
    except sqlite3.Error as exc:
        die(f"cannot open {HERMES_DB}: {exc}", 1)
    con.row_factory = sqlite3.Row
    try:
        rows = con.execute(
            "select id, parent_session_id, cwd, title, git_branch, model, model_config,"
            " system_prompt_hash, started_at, ended_at, input_tokens, output_tokens,"
            " cache_read_tokens, cache_write_tokens, reasoning_tokens,"
            " estimated_cost_usd, actual_cost_usd, cost_source"
            " from sessions order by started_at"
        ).fetchall()
        for sess in rows:
            try:
                result = ingest_hermes_session(con, sess, state, args.dry_run)
            except sqlite3.OperationalError as exc:
                # A lock means another writer holds the lease. Fail the run
                # rather than skip: a silently skipped session is invisible,
                # a failed ingest is not.
                die(f"hermes database unavailable mid-run ({exc}); rerun when idle", 1)
            if result["skipped"]:
                skipped += 1
                continue
            processed += 1
            turns += result["turns"]
            created += result["created"]
            if not args.dry_run:
                state["sessions"][sess["id"]] = {
                    "digest": result.get("digest"),
                    "updated": dt.datetime.now().isoformat(timespec="seconds"),
                }
    finally:
        con.close()
    return _finish_ingest("hermes", args, state_path, state, processed, turns, created, skipped)


def _ingest_osaurus(args) -> int:
    if not OSAURUS_DB.exists():
        die(f"no osaurus activity database at {OSAURUS_DB}", 1)
    state_path, state = _ingest_state("osaurus")
    processed = skipped = turns = created = 0
    con = sqlite3.connect(f"file:{OSAURUS_DB}?mode=ro", uri=True, timeout=10)
    con.row_factory = sqlite3.Row
    try:
        buckets: dict = {}
        for row in con.execute(_OSAURUS_SQL):
            key = osaurus_session_key(row)
            if key is None:
                continue
            buckets.setdefault(key, []).append(row)
        for key in sorted(buckets, key=lambda k: buckets[k][0]["seq"]):
            result = ingest_osaurus_session(buckets[key], key, state, args.dry_run)
            if result["skipped"]:
                skipped += 1
                continue
            processed += 1
            turns += result["turns"]
            created += result["created"]
            if not args.dry_run:
                state["sessions"][key] = {
                    "count": result["count"],
                    "seq": result["seq"],
                    "updated": dt.datetime.now().isoformat(timespec="seconds"),
                }
    finally:
        con.close()
    return _finish_ingest("osaurus", args, state_path, state, processed, turns, created, skipped)


def cmd_ingest(args) -> int:
    if args.harness == "pi":
        return _ingest_pi(args)
    if args.harness == "omp":
        return _ingest_omp(args)
    if args.harness == "opencode":
        return _ingest_opencode(args)
    if args.harness == "hermes":
        return _ingest_hermes(args)
    if args.harness == "osaurus":
        return _ingest_osaurus(args)
    die(f"no importer for {args.harness} (available: pi, omp, opencode, hermes, osaurus)", 2)
