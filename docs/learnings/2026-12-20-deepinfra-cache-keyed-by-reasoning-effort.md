# Deep Infra's prompt cache is keyed by reasoning_effort

**Date:** 2026-12-20

## Symptom

Switching an OpenCode session between the plan agent (`#high`) and build agent (`#low`) re-billed almost the whole conversation as uncached input, even when the system prompt and tool definitions were byte-identical and the request arrived seconds later (e.g. 48,742 uncached tokens on one switch; 409k in a long session).

## Cause

Deep Infra namespaces its prompt cache by `reasoning_effort`. A direct sequence of identical requests on the same model showed: `high` -> `high` cached 5,632 of 5,639 prompt tokens; `high` -> `low` cached **0**; `low` -> `low` cached 5,632; `low` -> `high` hit the old `high` cache again. An OpenCode variant change (or the agent-model plugin forcing a different agent variant) sets `reasoning_effort`, so it invalidates the prefix regardless of identical prompt content.

## Fix

Keep agents' variants the same if switches between them should reuse the cache, or accept a full-context miss on every switch. The prompt-cache plugin still normalises the system prompt (`core/agent` moved to a transient tail message, `core/date` pinned per session) so same-variant switches and midnight stay cache-neutral. Verify with `bin/opencode-cache-report`; the switch step should read nearly all of the prior context.
