# fish and bash completion scripts fail in ways only an interactive shell shows

**Date:** 2026-12-06

## Symptom

A generated fish completion file printed 'complete: too many arguments' and ran 'mem __complete' while being sourced; a bash completion function tested with bash -c said 'complete: command not found'.

## Cause

fish expands command substitutions in complete -a at source time unless the argument is quoted, and a bare word list after -a is split into separate arguments. bash only exposes the complete builtin in an interactive shell, so bash -c cannot test a completion script.

## Fix

Quote every complete -a argument: -a '(mem __complete kind (commandline -ct))' and -a 'pi omp ...'. Check fish with 'fish -n FILE' and 'fish -c "source FILE; complete -C \"mem \""'. Check bash in an interactive shell (bash -i), not bash -c.
