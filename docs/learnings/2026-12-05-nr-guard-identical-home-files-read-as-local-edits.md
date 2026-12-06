# nr builds a stale $HOME when a new tracked file already exists there byte-identical

**Date:** 2026-12-05

## Symptom

Edited the memory skill in worktree/, committed, pushed, ran nr: activation reported success but ~/.agents/skills/memory/SKILL.md still pointed at the old store path. bin/nr-guard had printed 'local edits to tracked files -- not applying main: bin/hermes-brief-hook, bin/tests/hermes-brief-hook-test.py' for two files that were byte-identical to main (same hash-object), and nr exited 0 regardless.

## Cause

$HOME's index is the previous main. A path that the new main adds, and that already exists in $HOME as an untracked copy (cp'd there earlier in the session), is absent from the index, so git diff main reports it as a deletion -- a local edit -- even though the worktree content matches main exactly. The guard's pre-loop proof ('every differing path holds an older committed state') cannot hold for a path with no $HOME-side commit, so it takes the refuse branch; nr then builds $HOME as it stands, and the only sign is a warning above the activation output.

## Fix

Compare content before trusting the warning: git hash-object $HOME/<f> vs git --git-dir=~/.local/share/dotfiles/bare rev-parse main:<f>. If equal, apply main with config read-tree -u --reset main (index and worktree equal main, untracked files untouched), then re-run nr and verify the deployed artifact (rg on the readlink -f of the ~/.agents/skills symlink), not the activation exit code.
