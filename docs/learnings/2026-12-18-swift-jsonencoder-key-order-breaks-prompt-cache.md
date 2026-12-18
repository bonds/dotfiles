# Swift JSONEncoder dictionary key order breaks provider prompt caches

**Date:** 2026-12-18

## Symptom

DeepInfra/DeepSeek prompt cache hit only the ~896-token system prompt; tool schemas were rebuilt with a different key order each request and cached tokens stayed near 15% even though messages and tools were unchanged.

## Cause

`ModelToolDefinition.parameters` is a Swift `Dictionary`; plain `JSONEncoder` does not sort dictionary keys, so separately constructed equal schemas serialize to different JSON bytes. Provider prefix caches require byte-identical prefixes.

## Fix / takeaway

Set `encoder.outputFormatting = [.sortedKeys]` at the wire boundary (both streaming and non-streaming) and add a regression test that builds identical schemas independently and compares request bodies. Pal's dotfiles run then cached 610,944 of 649,536 prompt tokens (94%) and cost $0.0068 instead of $0.0428.
