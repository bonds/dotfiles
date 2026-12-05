# mitmproxy 12 has no `done` hook, so a streamed tee must flush at the protocol terminator

**Date:** 2026-12-05

## Symptom

A `responseheaders` addon that teed SSE chunks into a buffer and wrote the record on `done` produced **zero** records for every streamed LLM call, while a plain GET logged fine and mitmdump reported no error. Leaving `flow.response.stream` unset instead (mitmproxy buffers) logged correctly but moved time-to-first-byte to the end of the response: proxied `ttfb=0.521s total=0.521s` against direct `ttfb=0.470s total=0.656s` — the client would see nothing until the last token, which freezes a TUI.

## Cause

mitmproxy 12.3.1's addon event set has no `done` event (`rg "def done" mitmproxy/addonmanager.py` finds nothing; `addons/save.py` has a `done()` that is a configure callback, not a hook). When `flow.response.stream` is set, the `response` hook fires *before* the body, so a tee that waits for a completion hook never writes.

## Fix / takeaway

Flush inside the tee when the stream's own terminator arrives, and keep a fallback: `SSE_END = (b"[DONE]", b"message_stop", b"event: error")`, then `if any(m in chunk for m in SSE_END): write(...)`. Guard with a `flow.metadata["sse_done"]` flag and also write from `response`/`error` when the stream ended without one. Verified streaming preserved: proxied `ttfb=0.318s total=0.579s` vs direct `0.372s/0.661s`. Working addon: `.config/nix/pkgs/agent-proxy/mitm-tee.py` (tee-only: never rewrites a byte, so `usage.estimated_cost` reaches the harness unchanged — pi's `cost.totalFromProvider: true` and 7.393904e-05 on both sides).
