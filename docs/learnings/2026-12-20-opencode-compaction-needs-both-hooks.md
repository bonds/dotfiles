# OpenCode compaction requests need plugins on both context and compaction hooks

**Date:** 2026-12-20

## Symptom

Compaction LLM calls (manual `/compact` or auto-compact) were billed almost entirely as uncached input — one call read 104,083 tokens as uncached and only 5,888 cached — after the `memory-brief` plugin was installed. Earlier compactions in the same server used 465k and 145k cache reads.

## Cause

OpenCode V2 exposes two separate model-request hooks: `context` for the agent loop and `compaction` for checkpoint summaries. `memory-brief` only registered `context`, so normal requests sent `[system + <memory>][conversation]` while compaction sent `[system][conversation]`. The prefix diverged at the end of the system prompt, so the provider cached only the base system prompt and re-billed the whole transcript. The `compaction` event has the same `system`/`messages`/`sessionID` shape, so the same hook handler can be registered on both.

## Fix

Register every system-prompt mutation on both `context` and `compaction`. `memory-brief` and `prompt-cache` now do. Live check: a compaction request after the fix read 8,064 cached tokens and only 590 uncached (93.2% hit). Check a session's breakdown with `bin/opencode-cache-report <session-id>`.
