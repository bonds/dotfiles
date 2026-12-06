# nr-guard skipped the whole apply when one tracked path held a local edit, so ~/bin/mem went stale

**Date:** 2026-12-06

## Symptom

Activation reported success but ~/bin/mem still ran the previous day's logic: it returned the old row count for a semantic query while bin/mem in the worktree returned the new one. git --git-dir=~/.local/share/dotfiles/bare --work-tree=~ status showed 'MM bin/mem' plus one edited learning note; nr-guard had never printed its 'applying' line.

## Cause

The apply was all-or-nothing. nr-guard collected every path whose work tree differed from main, asked find_position about each, and applied only when ALL of them matched an older committed state. One hand-edited docs/learnings entry (a swapped evidence anchor, content that exists nowhere in main's history) failed that test, so the guard took the refuse branch: it warned about that one path and applied nothing at all. bin/mem -- a tracked program, older main, nothing local -- stayed frozen for a day. The index for it also kept its old blob, so 'git status' showed it dirty forever, and a cp'd copy with identical content could never heal.

## Fix

Classify per path in bin/nr-guard: stale (an older position explains the content) is reset to main, local (no position does) is kept and named. With nothing local, the whole-tree read-tree -u --reset main is unchanged; with local work present, the stale paths are checked out one by one (deletions removed from disk and index) and a path whose content already equals main gets its index entry refreshed via update-index --add. Tests: bin/tests/nr-guard-test.sh case 3 now asserts the stale path moves while the edit survives, 3b covers a deletion beside a local edit, 3c the cp'd copy.

## See also

- bin/nr-guard
- bin/tests/nr-guard-test.sh
