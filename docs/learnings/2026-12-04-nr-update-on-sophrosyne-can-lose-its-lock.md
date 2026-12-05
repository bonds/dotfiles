# `nr --update` on sophrosyne can lose its flake.lock to the next `post-receive` checkout

**Date:** 2026-12-04

## Symptom

`nr --update` on sophrosyne finished happily — "12 packages updated", new system
`26.11.20261203.dd3cfca` live — and then printed:

```
nr: no dependency bumps to commit
fatal: The current branch main has no upstream branch.
nr: push to origin FAILED — the bump is committed but not pushed; re-run nr
```

Nothing was committed. `git --git-dir=$HOME/.local/share/dotfiles log` still
showed the pre-update HEAD, and the tracked `flake.lock` still pinned
`ddb397f` (2026-12-02) while the running system was built from `dd3cfaf`
(2026-12-03).

## Cause

Two separate things stacked:

1. The server's bare repo had **no upstream** for `main`
   (`rev-parse --abbrev-ref main@{upstream}` → "no upstream configured"), so
   nr's post-update push died before it could push — and it had already given
   up on committing.
2. The next push from accismus ran the `post-receive` hook, which **force
   checks out `main` into `$HOME`**, discarding the uncommitted `flake.lock`.
   The running system stayed on the newer lock; the work tree silently went
   back to the older one.

Net effect: the machine runs packages the repo does not describe, and the next
plain `nr` there quietly *downgrades* those 12 packages.

## Fix

Set the upstream once, so nr's auto-push works from the server:

```bash
G="git --git-dir=$HOME/.local/share/dotfiles"
$G fetch origin && $G branch --set-upstream-to=origin/main main
```

Done 2026-12-04. If it happens again and the lock is already lost, regenerate it
where you can commit it (accismus): `nix flake update` in `.config/nix` produces
the same revs, commit, push both remotes, then `nr` on the server — the build is
a no-op because those store paths are already present.

**Rule of thumb:** after `nr --update` on a remote host, check
`git --git-dir=… log --oneline -1` moved. If it did not, do not push from
accismus until the lock is regenerated, or the checkout will erase the bump.
