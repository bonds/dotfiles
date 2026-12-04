# An emitted command can carry a corrupted token, so a typo-shaped 127 is the model, not the shell

**Date:** 2026-12-04

## Symptom

One hermes session produced 'launcHtl: command not found' (three times, in a bootout/bootstrap test), 'tell: command not found' from a scratch script, 'machimes-and-servixes' as a skill name, 'memry' as a memory target, and a bare 'NOMATCH' line that bash tried to execute (rc 127). Each looked like a plausible typo of a real identifier -- launchctl, machines-and-services, memory, echo NOMATCH -- and the corrupted form fails at 127 with a message that reads like a missing tool.

## Cause

The corruption is in the emitted text, not in the shell, the heredoc or the tool: the model's token stream occasionally mangles an identifier inside an otherwise well-formed command. Because the mangled word is a valid command position, bash reports it as 'command not found' and the agent's instinct is to install a package or hunt a PATH problem. A bare sentinel word is the same trap from the other side: the sentinel is data, but written alone it is executed.

## Fix

When the command matters, emit it to a file and read the file back before running it (or patch and read the diff) -- do not trust an inline transcription of an identifier. Verify with counts and sentinels rather than re-reading prose: 'echo NOMATCH' as a line of its own, never a bare NOMATCH. If a 127 arrives for a word that is one character off a real command, suspect the emission before the environment, and re-emit instead of debugging the shell.
