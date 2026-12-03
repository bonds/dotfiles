# hermes sends post_tool_call status=ok for a success, so scanning the result text captures successes

**Date:** 2026-12-03

## Symptom

One hermes session (2026-12-03) filed 26 candidates in the shared inbox and 11 were successful tool calls: a read_file of ~/.config/nix/AGENTS.md, a skill_view of machines-and-services, and terminal results whose JSON envelope carries "exit_code": 0. Nothing was wrong; the docs simply contain the words the capture hook searched for.

## Cause

hermes derives post_tool_call's status/error_type/error_message by running its own detector over the tool result (model_tools._tool_result_observer_fields -> agent.display._detect_tool_failure) and sends status="ok" when the call succeeded. bin/hermes-memory-hook checked those structured fields first but then fell through to a free-text scan of extra['result'] for /exit code|traceback|command not found|no such file|permission denied/, so any successful output containing one of those phrases was filed as a failure.

## Fix

Treat a present status as authoritative: return None on ok/success/succeeded/completed, capture on error/failed/failure, and only fall back to the text scan when the payload has no status at all. Regression cases live in bin/tests/hermes-hook-test.py (run by capture-test.sh); 23/23 pass on the fixed hook, 14/23 on the old one.
