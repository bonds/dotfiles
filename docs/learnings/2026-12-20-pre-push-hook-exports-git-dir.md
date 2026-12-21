# A pre-push hook exports GIT_DIR, so tests that call git can clobber the real repo

**Date:** 2026-12-20

## Symptom

During a push, nr-guard-test's fixture commits (init, clean, ahead, edit made before main moved) landed on the real bare repo's main and the worktree switched to branch edit; a mem-test fixture also rewrote remote.sophrosyne.url to /tmp/mem-tests.*/no-such-remote.

## Cause

git exports GIT_DIR, GIT_WORK_TREE and GIT_COMMON_DIR into hook environments. Test helpers like `git -C $T ...` without an explicit --git-dir, and `git init` inside a fixture, inherited them and operated on ~/.local/share/dotfiles/bare and its worktree instead of the throwaway repo.

## Fix

Unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX at the top of bin/tests/run, .config/git/hooks/pre-push, and every test that runs git. Tests must build their own repos and never inherit the caller's. If it happens, restore main from `git reflog show main`, check `git remote -v`, and delete the stray fixture branch.
