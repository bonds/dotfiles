# Drive a real Hermes session over the /api/ws sidecar to prove a plugin hook fires end to end

**Date:** 2026-12-05

## Symptom

A transform_tool_result plugin can pass its unit test and still not fire in the desktop path, and the chat transport (/api/pty) is a raw terminal whose ANSI frames cannot be asserted on. The CLI (hermes -z) runs in a different process than the dashboard, so it proves nothing about desktop sessions.

## Cause

The dashboard exposes the same JSON-RPC dispatch Ink uses over stdio at /api/ws (tui_gateway.ws.handle_ws); /api/pty is only a terminal client of that gateway, and both transports bind to the same session id.

## Fix

GET / and read window.__HERMES_SESSION_TOKEN__ from the SPA HTML. Connect ws://127.0.0.1:9119/api/ws?token=<token> WITH header Origin: http://127.0.0.1:9119 — no token closes 4401, no Origin returns 403 at the upgrade. Then session.create {} returns session_id (short) plus stored_session_id (date-keyed); prompt.submit {session_id, text} starts the turn; event frames arrive as {"method":"event","params":{"type":…}} with tool.start then tool.complete, whose payload.result is the post-hook tool result — exactly what the model sees. Ground truth is ~/.hermes/state.db, messages rows for stored_session_id (role=tool, content), because that is what later turns re-read. Clean up with session.close (short id) then session.delete (stored id); delete refuses while the session is still live in the gateway snapshot.

## Evidence

- `session://omp/01a24923-a6e1-7127-99c3-022d67a66c31`

## See also

- modules/home/hermes.nix
