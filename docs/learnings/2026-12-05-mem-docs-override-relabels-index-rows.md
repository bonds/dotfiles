# MEM_DOCS relabels curated docs, so indexing a fixture adds duplicate rows to the shared index

**Date:** 2026-12-05

## Symptom

After `MEM_DOCS=~/.local/share/dotfiles/worktree/docs/learnings mem index --docs-only`, the index held 130 doc rows instead of 72, and `select ref, count(*) from vec where kind = "doc" group by ref having count(*) > 1` showed every entry twice.

## Cause

DOC_ROOTS is built from MEM_DOCS as a single ("docs", path) pair, while the real roots are labelled learnings/plans/decisions. The index key is `doc:{label}/{name}`, so the label is part of the row identity: pointing the override at the worktree learnings directory created a second row per entry rather than replacing it.

## Fix

Treat MEM_DOCS as fixture-only: pair it with MEM_INDEX_DIR pointing at a throwaway index. If it was run against the real index, delete the orphans with `sqlite3 ~/.local/share/agents/index/semantic.db "delete from vec where key like 'doc:docs/%'"`. The apply checkout is the documented source for `mem index`, so worktree entries appear after `nr`.
