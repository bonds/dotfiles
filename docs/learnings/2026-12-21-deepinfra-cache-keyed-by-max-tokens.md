# Deep Infra's prompt cache is keyed by max_tokens too

**Date:** 2026-12-21

## Symptom

A composer-prediction request on a session that had just run read only 4,224 of 8,245 prompt tokens from cache and cost $0.000426, while the same request without a `maxTokens` cap read 7,936 of 8,051 tokens from cache and cost $0.000043. The only request difference was a 1024-token cap.

## Cause

Deep Infra's prompt-cache key includes the request's generation parameters, including `max_tokens`, not just `reasoning_effort` and the prompt prefix. The primary turn sends OpenCode's default output limit (~64000); capping a side request to 1024 moves it to a different cache key, so the primary turn's cached prefix is not reused. A second capped request then hit the capped key (8,192 cached), which confirmed the cap was the differentiator.

## Fix

Leave `maxTokens` unset on side requests that should reuse the primary turn's prompt cache (composer predictions), and rely on the 15-second deadline and short-prompt instruction to bound output. OMP's `ephemeralMaxTokensPreservesRequest` guard only checks thinking parameters; it does not cover this provider key. Verified 2026-12-21: uncapped prediction cost $0.000059 with 8,192 cache-read tokens vs $0.000426 with 4,224 capped.
