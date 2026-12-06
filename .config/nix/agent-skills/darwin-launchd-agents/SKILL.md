---
name: darwin-launchd-agents
description: "Use when a macOS launchd agent won't start or reload."
---

# launchd agents on macOS (darwin)

For user agents declared through nix-darwin (`launchd.user.agents.<name>`) or
home-manager (a `services.*` option with darwin support), which render into
`~/Library/LaunchAgents/<label>.plist`. Applies to accismus and any darwin host.

## When to Use

- An agent that never starts, or a service that is silently absent.
- A `launchctl bootout`/`bootstrap` pair failing with `Input/output error`.
- An activation warning about failing to start an agent.
- Declaring or reloading any user agent, under nix-darwin or home-manager.

Which agents exist on a given machine, and what they do, is the
`machines-and-services` skill's job — this one is the mechanics.

## First: tell 'never loaded' from 'not running'

An agent whose bootstrap failed is **not registered at all**. It is not
retrying, not crashed, not waiting to start: nothing is supervising it. The
activation prints a single line —
`Failed to start agent '<domain>/<label>' with I/O error` — and the switch
still exits 0, so the warning reads as cosmetic noise. It is not.

```
launchctl print gui/$(id -u)/<label>   # "Could not find service ... in domain" = never loaded
launchctl list | grep <label>          # absent = never loaded; column 2 is the last exit status
pgrep -fl <process-substring>          # empty = the agent's program is not running
```

Run all three, because they disagree in both directions: `launchctl list` can
show an agent whose program is dead, and a program can be alive under a stale
registration. `scripts/agent-status.sh <label> [process-substring]` prints all
three.

## The bootout/bootstrap race

Reloading an agent is `bootout` then `bootstrap`. **A `bootstrap` that follows
a `bootout` too closely fails with `Bootstrap failed: 5: Input/output error`,
and the agent is left unloaded.** launchd has not finished retiring the old
registration. Nothing is wrong with the plist, the program path, or the
arguments.

```
launchctl bootout gui/$(id -u)/<label>
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/<label>.plist  # -> 5: Input/output error
sleep 5
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/<label>.plist  # -> rc=0
```

A `bootstrap` with no preceding `bootout` also succeeds — that contrast is the
tell that the interval, not the definition, is the problem. Wait a few seconds
and retry instead of editing the agent.

nix-darwin's own agents sidestep this by using the legacy `launchctl unload` /
`launchctl load -w` pair; home-manager's agents use the modern pair and can hit
it. The label prefix says which layer declared the agent: `org.nixos.<name>` is
nix-darwin, `org.nix-community.home.<name>` is home-manager.

## Where a retry has to live

nix-darwin renders its activation scripts in a fixed order (line numbers from
nix-darwin 26.05's `activation-scripts.nix`):

```
extraActivation (118)  ->  launchd (128)  ->  postActivation (139)
```

The launchd step is what bootouts and re-bootstraps the agents, so a retry
belongs in `postActivation`. In `extraActivation` it runs *before* the breakage
it is meant to repair, finds the agent still loaded from the previous
generation, and does nothing. Custom `system.activationScripts.<name>` entries
are ignored by nix-darwin 26.05 — only the built-in names render at all.

Activation runs as **root**: `$HOME` is `/var/root` and `id -u` is 0. Address
the user's session explicitly and use the user's absolute home for the plist:

```
launchctl asuser "$(id -u -- <user>)" sudo --user=<user> -- launchctl bootstrap gui/$(id -u -- <user>) /Users/<user>/Library/LaunchAgents/<label>.plist
```

`references/nix-darwin-activation-order.md` has the slot table and the
environment gotchas that apply to any activation script, not just launchd ones.

## Pitfalls

- **Never dismiss the activation warning as cosmetic.** An unloaded agent has no
  supervisor, so `KeepAlive` never fires — nothing is watching it. A service can
  be silently absent for weeks while every switch reports success.
- **Guard the retry, and make it idempotent.** Activation runs under `set -e`;
  one unguarded failing command aborts the whole activation. Test the outcome first, but **never with `pgrep -f
  '<process-substring>'`**: launchd reaps asynchronously, so the dying process
  is still listed immediately after `bootout`, and a process check skips the
  retry in exactly the case it exists for. Ask launchd for the agent's loaded
  state instead:

  ```
  launchctl print "gui/$(id -u)/<label>" 2>&1 | awk '/state = running/ { found = 1 } END { exit !found }'
  ```

  Non-zero means retry; rc 0 means healthy, so no-op. Measured on a live
  launchd: a loaded agent gives rc 0, an absent label gives rc 1.
- **A rewritten plist is not a reload.** The rendered plist points at store
  paths, so a package bump rewrites it on the next switch; the agent only picks
  that up if the bootstrap actually succeeded.
- **Check the domain.** `gui/<uid>` is the logged-in user's session; a `bootout`
  against `system/` or a stale uid silently targets the wrong domain.

## Verifying a fix

The only proof is a real switch followed by the three checks above plus the
service's own health (its port answering, its log advancing). A wrapper that
prints "complete" is not evidence: read its exit status and the job's own log —
a gate reporting success while its condition failed is a failure. Re-running `nr`
when nothing needs building re-points the same closure and exercises nothing —
the agent has to survive an activation that actually re-bootstraps it.
