---
name: nixpkgs-channel-upgrade
description: "Use when bumping every host to a new release channel."
---

# Bumping every host to a new channel

## When to Use

Bumping a multi-host configuration from one release channel (`nixos-XX.YY`) to the
next, or fixing the eval/build fallout of such a bump. Also when one host is held
back on the old channel (an upstream crash) and you need to know what unblocks it,
or when a rebuild after a bump fails somewhere in the dependency closure.

One channel pin feeds every host, so a channel bump is ONE whole-flake bump, not
one per host. Every module fix the new channel demands rides in the same commit as
the bump; the user does not want separate fix commits.

## Procedure

1. Confirm the upstream branch heads exist and note their revs: `nixos-<ver>`,
   `nix-darwin-<ver>`, home-manager `release-<ver>`.
2. Evaluate every host against the new channel BEFORE touching the lock. Pass the
   channel with the SPACE form of the input override:
   `--override-input nixpkgs github:NixOS/nixpkgs/nixos-<ver>`.
   The `=` form is silently ignored — you then evaluate the OLD channel and
   conclude the bump is clean when it is not.
   `nix eval --raw <flake>#nixosConfigurations.<host>.config.system.build.toplevel.drvPath`
   (`darwinConfigurations.<host>` on macOS).
3. Fix every eval error (`references/channel-bump-fixes.md`), bump the lock, then
   re-run every host's eval as the final gate before committing.
4. Push. The pre-push hook is the real gate — formatter, deadnix, statix, secrets,
   plus a direct eval of every host — so run the formatter's check over the files
   you touched first. **The gate runs on the FIRST push**, so a failure leaves
   every remote unmoved; re-read each remote's tip instead of assuming a partial
   push landed.
5. Switch. `nr` applies the branch into `$HOME` itself before building. On a
   non-fish shell invoke the underlying switch command instead: a bare `nr` there
   is a silent no-op that exits 0 and creates no generation.

## Verifying one failing derivation instead of a whole switch

    D=$(nix eval --raw <flake>#<config>.<host>.config.system.build.toplevel.drvPath)
    R=$(nix-store -qR "$D" | tr -d '\r' | grep -E '<pkg>-[0-9.]+\.drv$' | head -1)
    nix build --no-link "$R" > /tmp/b.log 2>&1; rc=$?

- Strip carriage returns before matching: nix's output carries them, and an
  anchored grep then matches nothing at all.
- Take the exit code from the redirect, never from a pipeline.

This confirms a fix in minutes instead of re-running a switch that takes tens of
minutes, and it is worth doing before every re-run.

## Rules that apply to every channel bump

- Evaluate before bumping and re-evaluate every host after: an eval pass is
  seconds, a switch is tens of minutes.
- Never hand-type a channel head, a store path, or the path of a script you are
  about to run. Read it off the flake metadata, the store, or the filesystem and
  derive from that — resolve a scratch path with a glob instead of retyping it,
  and make a commit helper assert the file count so a wrong path cannot pass
  silently (a pathspec that matches nothing looks like success). A typo here
  costs a round trip in the middle of a long rebuild.
- For a package the running system already uses, derive its store path from the
  unit, not a glob: `systemctl show <unit> -p ExecStart`. A `/nix/store/*-<name>-*`
  glob matches the `.drv` and the `-fish-completions` output first and hands you a
  path with no `bin/` — a "no such file" that looks like a broken package rather
  than the wrong path.
- **A switch that changes nothing creates NO new generation.** When the closure is
  identical the profile link is re-pointed at the same generation, so "no new
  generation" is not evidence of failure — check the link target and the store
  path the running system points at.
- Long runs: the rebuild runs inside a tmux session whose pane dies WITH the
  session, so its output is lost. Capture the pane into a FILE in a poll loop and
  never plan to read the pane afterwards. Report status at each checkpoint rather
  than idling in the loop — the user will otherwise ask.
- When a flag or option name in this skil is rejected — including the channel
  input's own name — read the real one off the flake, the tool's help or the
  channel's module source instead of re-guessing it.
