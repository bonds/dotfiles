# mem dies with an f-string SyntaxError in the agent's bash shell

**Date:** 2026-12-15

## Symptom

Running mem learn ... in a bash tool call exits with 'File "/Users/scott/bin/mem", line 8400 ... SyntaxError: f-string: expecting \'}\''.

## Cause

The agent tool shell resolves python3 to /usr/bin/python3 (3.9.6, Xcode CLT), which predates PEP 701 nested-quote f-strings; fish puts the nix python3.14 first, so mem works interactively but not through bash.

## Fix

Invoke mem with the nix interpreter explicitly: /run/current-system/sw/bin/python3.14 ~/bin/mem <args>
