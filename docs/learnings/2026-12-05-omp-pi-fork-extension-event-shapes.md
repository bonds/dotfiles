# OMP is a pi fork with two different extension event shapes

**Date:** 2026-12-05

## Symptom

A pi extension loaded in OMP but its before_agent_start handler threw 'undefined is not an object (evaluating event.systemPromptOptions.sections)'; a turn_end handler returning {entries} injected nothing; and a marker appended to event.systemPrompt looked absent because the model ignored the tail of a 67k-character system prompt.

## Cause

OMP's runner passes systemPrompt as a section array and expects the replacement array back. It has no systemPromptOptions, and its TurnEndEvent has no entry-append result. Its tool_result result accepts additionalContext, delivered before the next provider request. It has no agent_settled event (pi's run-end cleanup hook); its run-end event is agent_end, so a badge cleared only on agent_settled stays stuck in the OMP footer. Handlers are awaited, so async handlers work.

## Fix

Branch on the event shape, not a config flag: Array.isArray(event.systemPrompt) means OMP (return {systemPrompt: [...sections, text]}); otherwise use pi's mutable systemPromptOptions.sections. Deliver nudges and path hints through tool_result.additionalContext on OMP, and keep turn_end entries for pi. Register run-end cleanup on both agent_settled (pi) and agent_end (OMP). Verify prompt injection behaviorally (ask a question the injected text answers), never by asking the model to spot a marker buried in a long prompt.
