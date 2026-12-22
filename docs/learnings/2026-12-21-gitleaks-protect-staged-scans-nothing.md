# gitleaks 8.30.1's `protect --staged` alias scans nothing

**Date:** 2026-12-21

## Symptom

`gitleaks protect --staged --source .` on a repo with a staged high-entropy
token exited 0 and logged `0 commits scanned` / `no leaks found`. `gitleaks
--help` no longer lists `protect`, yet the subcommand still runs.

## Cause

Gitleaks 8.30 replaced `protect`/`detect` with `git`/`dir`; `protect` remains a
compatibility alias, but its `--staged` path did not scan the staged diff. The
working command is `gitleaks git --staged`, which scans the index diff.

## Fix

Use `gitleaks git --staged` in `.config/git/hooks/pre-commit` (and anywhere
scanning staged changes); keep `gitleaks detect --no-git` for the tree check in
`.config/nix/flake/checks.nix`. Verify with a staged high-entropy fixture token —
an all-`a` `ghp_…` string is too low entropy to match.
