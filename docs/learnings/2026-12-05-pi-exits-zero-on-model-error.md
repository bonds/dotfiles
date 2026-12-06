# pi exits 0 when the model call fails; the error lives only in the JSONL

**Date:** 2026-12-05

## Symptom

`pi --mode json "…"` against a dead endpoint (providers.deepinfra.baseUrl port 9) retried three times, wrote an assistant entry with "stopReason":"error","errorMessage":"Connection error.: bad port" and {"type":"auto_retry_end","success":false,…}, then exited 0. A caller that gates on $? — a script, an agent, a test — reads a failed model call as success.

## Cause

pi treats a failed request as a completed agent run (agent_settled aborted:false), so the process status means "the CLI ran", not "the model answered". The failure is recorded only in the session JSONL: the assistant message stopReason/errorMessage and the auto_retry_end event.

## Fix

Never read rc as proof a model call succeeded. Parse the JSONL: the last assistant entry must have stopReason "stop" (a failed call is "error" with errorMessage), and no auto_retry_end with success:false. To reproduce against a scratch config, set XDG_CONFIG_HOME (the pi wrapper re-exports PI_CODING_AGENT_DIR from it, so env PI_CODING_AGENT_DIR=… is ignored) or exec the store binary directly; verified on pi 1.8.0.

## Evidence

- `session://pi/01a24773-db4e-7464-a190-f95082d106e1#turn-112`
