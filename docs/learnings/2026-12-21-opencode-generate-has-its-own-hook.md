# OpenCode's session.generate runs only the generate hook, not context

**Date:** 2026-12-21

## Symptom

A transient `ctx.session.generate` request (composer prediction) missed the primary turn's prompt cache even though the transcript, model and reasoning effort looked identical.

## Cause

OpenCode's model-request builder dispatches one hook per request flow: `context` for the agent loop, `compaction` for summaries, and `generate` for `session.generate` calls. Plugins registered only on `context` (prompt-cache's system normalization, agent-model's `reasoningEffort` override) never ran for generate requests, so the system prompt still carried `core/agent`/date differences and the request did not match the cached prefix.

## Fix

Register prompt-cache and agent-model hooks on `generate` as well as `context` and `compaction` (`.config/opencode/plugins/prompt-cache/index.ts` and `agent-model/index.ts`). `session.generate` then reuses the primary turn's normalized system prompt, tools, history and `reasoning_effort`; with no `maxTokens` cap, Deep Infra served 8,192 cached of 8,245 prompt tokens for a prediction.
