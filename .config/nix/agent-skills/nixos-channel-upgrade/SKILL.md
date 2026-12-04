---
name: nixos-channel-upgrade
description: "Use when upgrading a flake's NixOS release channel."
---

Moving a host or the whole flake to the next NixOS/nix-darwin release channel
(nixos-26.05 to nixos-26.11 and the like).

A channel bump is a **code** change to this flake, not a dependency bump: the new
nixpkgs removes options, renames others, narrows types and drops packages, so
`nix flake update` on its own leaves every host unevaluatable. `nr --update` and
its self-expiring pins are a different job (see the `nix-updates` skill); this
one is for moving `nixpkgs` / `nix-darwin` / home-manager to the next release.

## When to Use

- The user asks to upgrade a host or the whole flake to a new NixOS release
  ("upgrade to nixos-26.11", "we are on 26.05, move us up").
- A channel bump breaks module eval, or a build after a channel bump fails in a
  way that looks like a regression.
- A host is pinned to an old channel on purpose and needs to come back up.

## 1. Evaluate every host against the new channel first

Do not edit `flake.nix` yet. Override the channel per eval, from the repo root:

```fish
nix eval --raw .#nixosConfigurations.<host>.config.system.build.toplevel.drvPath \
  --override-input nixpkgs github:NixOS/nixpkgs/nixos-26.11
```

- **Space form only.** `--override-input nixpkgs=github:...` is accepted and
  silently does nothing, so a "clean" eval proves nothing.
- **Every host, every time.** Hosts use different options; a clean accismus says
  nothing about metanoia. Darwin also needs `nix-darwin-<rel>` and
  home-manager's `release-<rel>` overridden, or it fails on a mismatched `lib`.
- **The first error is the work list, not the result.** Fix, re-eval, repeat;
  each fix exposes the next one. Budget several rounds before the pin moves.
- A host deliberately pinned to an old channel (to dodge a toolchain crash, say)
  is the reason to migrate as one whole-flake bump rather than per host: fold the
  exception back in.

## 2. Find what the release removed

Release notes are incomplete — mine the channel's source as well:

- Search the new channel for removed/renamed options and their declarations
  (`has been removed`, the option name) to get the replacement name *and* its
  semantics.
- A rename can invert meaning: `publish.enable = true` becoming
  `"disable-publishing" = false` is the same intent spelled backwards.
- **Search with hidden paths included before concluding an option or package is
  unused.** Both `search_files` and a plain `rg` skip dot-directories by default,
  so a search for a symbol under `.config/` returns a false negative and sends
  you looking in the wrong file. Confirm the tool can read the file before
  treating empty output as absence.

## 3. Fix in the same batch as the bump

The module fixes and the channel bump land in one commit — Scott asks for that,
and a separate "fix the upgrade" commit only adds a broken intermediate state to
the history. Per-host config that has to change (a dropped package, a removed
option) is part of the same batch.

Edit multi-line Nix through a script, and have the script derive the paths it
writes rather than hardcoding them; assert the expected shape (exactly one match
for the line being replaced, say) before writing, so a wrong path or a stale
anchor aborts loudly instead of silently succeeding.

## 4. Verify before you deploy

- Re-eval all hosts against the bumped pin; the expected drv names carry the new
  channel string (`nixos-system-<host>-26.11.<date>.<rev>.drv`,
  `darwin-system-26.11.<rev>.drv`).
- Check the lock delta: only the channel inputs should have moved.
- Format with the repo's formatter before committing.
- **Verify a single package fix in isolation** instead of a full rebuild: eval
  the config, pull the package's drv out of the closure, and build just it —
  `nix build --no-link <drv>`. Minutes, not the hour a full switch costs, and it
  proves the fix before the long run.

## 5. Build and deploy, host by host

`nr` detaches into a tmux session and returns immediately, so its exit status
says only that it started:

- **Poll the pane into a file.** `tmux capture-pane -t nr-build -p >> log` in a
  foreground loop; the session (and its pane history) dies when the run ends, so
  a log that lives only in the pane is gone exactly when you need it. A
  background watcher is not a substitute — if it exits early it leaves no log.
- Keep each poll shorter than the tool timeout, and read `∑ ⏵ 0` as "nothing
  building", not "succeeded"; the generation link is the only real verdict.
- Remote hosts: ssh in and start `nr` there, then poll the same way.
- The expensive derivations (a compiler, a test suite, a from-source package)
  are cached once built, so a re-run after fixing one failure is cheap — which is
  why you fix one failure at a time rather than guessing at several.

## 6. Rules that apply to every upgrade

- **A pre-push gate failure is not an unanswered TouchID prompt.** The gate runs
  format, deadnix, statix, a secrets scan and an eval of all three hosts before
  the push leaves; read its output before retrying or asking for approval.
- **An unused lambda argument fails deadnix.** Overlay functions here are
  `(final: _prev: ...)` when only `final` is used and `(_final: prev: ...)` when
  only `prev` is used — the unused one is underscore-prefixed.
- **A test-only failure in a dependency is not a reason to hold the upgrade.**
  Disable the check in an overlay with a comment naming the upstream issue and a
  removal signal; the binary itself builds and links fine.
- **A build-hook change is a flag change.** When a Python package's check phase
  starts failing on a new channel, read that hook's source in the channel to get
  the variable that disables it — guessing the flag name wastes a build.
- **Before deleting a self-expiring overlay, check whether the new channel ships
  the same or a newer version.** Removing an overlay whose pin is *ahead* of
  nixpkgs silently downgrades the package; that one gets its threshold fixed, not
  removed.
- **Verify a version from the built derivation, not the working tree.** A rebase
  or reformat revert can silently roll back a version string while the tree still
  looks correct.
- **A secret consumed as an `environmentFile` must be a `KEY=value` line, not a
  bare value** — a bare value is a variable *name* with no value, so the consumer
  sees null and a stricter release rejects it. Rotating is the practical fix when
  the decryption identity is not available on this machine: encrypting to a
  public key needs no identity. If the error survives a correctly-shaped secret,
  the fault is in the consumer's own expansion of it — read that in the channel's
  source rather than guessing at the file again.
- **A restart trigger must carry the secret's CONTENT, and it must sit on the
  unit that expands it.** nixpkgs content-addresses a *path* trigger
  (`systemd-lib.nix` maps `isPath x -> "${x}"`, copying the file into the store),
  so a path fires on every rotation; `age.secrets.<n>.path` is a plain string
  (`/run/agenix/<n>`) and hashes identically forever, so it never fires — a
  trigger that looks correct and does nothing. And a rotation usually has to
  re-run the unit that *generates* the runtime config — typically an `envsubst`
  step in a `RemainAfterExit` oneshot — not just the service that reads it: the
  oneshot is already active so nothing re-runs it, and restarting only the
  consumer re-reads the same stale file it was handed. Read the service's module
  in the channel to see which unit does the expansion (nixpkgs' plain `searx`
  unit has no `restartTriggers` at all; `searx-init` is the one running
  `envsubst`).
- **A runtime-generated config file is stale after any change to its inputs.**
  Check the file's mtime against the last rotation before re-reading its content:
  a file under `/run` written once by a oneshot still holds the value from the run
  that created it, so "the key in the file is empty" and "the secret is wrong"
  are different faults with different fixes.
- **A remote host may have `doas` and no `sudo`.** A non-interactive `doas` that
  needs a password hangs rather than failing, so hand password-gated commands to
  the user instead of waiting on them.
- **A `launchctl` warning from the activation can mean the service is not running
  at all.** nix-darwin prints `Failed to start agent '<label>'` and carries on, so
  the switch succeeds and the generation link looks right while the daemon was
  never loaded. Verify with `launchctl print gui/501/<label>` — `Could not find
  service ... in domain` means it never loaded — then fix it with `launchctl
  bootstrap gui/501 ~/Library/LaunchAgents/<label>.plist` and confirm with
  `pgrep -fl <daemon>`. Check it rather than reading the warning as cosmetic.
- **Get a running program's store path from its unit, not from a glob.**
  `ls /nix/store/*-<pkg>-*` also matches that package's `.drv` and
  `_fish-completions` outputs, so a probe silently runs the wrong path and dies
  with `No such file or directory`. Derive it from the unit that runs it:
  `systemctl show <unit> -p ExecStart --value`.
- **`systemctl cat <unit>` is the fastest way to see what nixpkgs generated** —
  which unit runs the setup script, its `EnvironmentFile`, `ReadOnlyPaths` and
  whether it carries an `X-Restart-Triggers`. Read it before theorising about why
  a service sees the wrong input.

`references/remote-service-debugging.md` has the probe-script workflow for
diagnosing a service on another host.

`references/breakage-classes.md` lists the kinds of breakage a channel bump
produces and how to confirm each one.
