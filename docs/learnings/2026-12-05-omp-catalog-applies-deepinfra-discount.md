# OMP's Deep Infra catalog already applies the discount; a cost override defeats it

**Date:** 2026-12-05

## Symptom

OMP's footer and session usage showed the 1017 at ~2x the Deep Infra bill, while GLM/MiMo were understated, even though the shared model block's list prices looked plausible.

## Cause

OMP's provider discovery builds a model's cost as metadata.pricing * (1 - metadata.discount), i.e. the billed rate. The generated models.yml carried the shared block's list prices, and an explicit cost overrides the catalog. OMP's applyProviderReportedCost only reads a reported cost for openrouter/cline-pass, not deepinfra, so usage.estimated_cost is ignored.

## Fix

Omit cost from OMP's models.yml (lib.removeAttrs m ["cost"] in omp.nix) and let the catalog supply the billed rate. Keep list prices in lib/deepinfra-models.nix for pi, whose reported-cost.ts rewrites each message from usage.estimated_cost. Verified: input 14 * 0.098/M + cacheRead 23168 * 0.00294/M matched the session's cost after the change.
