# The routing evals are one model sample per case, so a lone FAIL is noise, not a regression

**Date:** 2026-12-15

## Symptom

After adding four lines to the memory skill, evals/run.sh reported 17/19 with inbox-sources and memory-shared-across-harnesses failing. Re-running only those two cases passed inbox-sources and failed memory-shared-across-harnesses; stashing the edit made it pass; restoring the edit and re-running the whole suite gave 19/19 with no further change.

## Cause

Each case is a single pi --print completion graded by substring containment (cases.txt), and the grader model paraphrases: it may say 'when you correct the agent' instead of the required token 'correction', or describe the inbox without printing .local/share/agents/memory/inbox.md. One sample per case cannot separate a wording regression from sampling variance, and the memory skill's advice to treat a failure as proof of worse wording is wrong on its own.

## Fix

Re-run the failing case (or the whole suite) before reverting a wording change: run.sh cases.txt <case-name> ... takes case names. When a case fails twice with the same answer shape, the wording is the cause; once, it is the sampler. Use PI_EVAL_ARGS="--no-skills --skill $HOME/.config/nix/agent-skills" to grade the repo copies before nr has applied them, and remember the nix-store skill symlinks are the previous generation until the switch.
