# llama.cpp 0.9.0's tools/MCP security gate fails at random, and its advice names a flag that does not exist

**Date:** 2026-12-04

## Symptom

During `nr --update` on sophrosyne (2026-12-04 16:59), `llamacpp-server` entered
a crash loop and stayed dead for ~57 minutes:

```
E srv server_setup: security: server tools, MCP servers or MCP proxy are enabled
  on a non-loopback address without an API key
E srv server_setup: set --api-key, bind to 127.0.0.1, or pass
  --allow-unauthenticated-tools on a trusted network
llamacpp-server.service: Main process exited, code=exited, status=1/FAILURE
```

Everything downstream of it failed too — `what-changed` reported "could not
reach OpenAI-compatible backend at http://sophrosyne.taileafac.ts.net:8080
(model 'qwen2.5-7b')" for all 22 packages of that update, so the changelog came
out empty.

## Cause

Three separate things:

1. **The suggested flag does not exist.** `--allow-unauthenticated-tools` is
   rejected: `error: invalid argument: --allow-unauthenticated-tools`. The real
   options in 0.9.0 are `--api-key` / `--api-key-file` (help lines 599-602), and
   the message is stale.
2. **The gate is nondeterministic.** The *same* argv
   (`--host 0.0.0.0 … --tools read_file,get_info --webui-mcp-proxy`, no API key)
   produced the fatal error on one start and only a warning —
   `W srv server_setup: security: router mode, MCP proxy (experimental), server
   tools (experimental) enabled - do not expose to untrusted environments` —
   on the next, then served normally. Reproduced: two failures during activation,
   success on the immediately following automatic restart, and success on a
   manual `systemctl restart` every time since.
3. **The start limit made a transient failure permanent.** Five fast restarts
   tripped `StartLimitBurst`, so systemd stopped trying and the backend stayed
   down until the next activation — long enough to empty an entire update's
   changelogs.

## Fix

Nothing to change in the module: the service comes up on the next start.

```bash
doas -n /run/current-system/sw/bin/systemctl restart llamacpp-server
systemctl is-active llamacpp-server          # active
curl -sS -m 120 http://sophrosyne.taileafac.ts.net:8080/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen2.5-7b","messages":[{"role":"user","content":"hi"}],"max_tokens":8}'
# 1.1 s, "Ready" — so the backend is genuinely serving, not just "active"
```

If it recurs at activation time, the hardening is to stop systemd giving up:
`StartLimitIntervalSec = 0` on the unit (it already has `Restart=always`), or a
`--api-key-file` so the gate's precondition never holds. Do **not** trust the
error message's flag suggestion.
