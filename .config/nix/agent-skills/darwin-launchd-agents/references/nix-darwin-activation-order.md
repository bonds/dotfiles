# nix-darwin activation: what runs, as whom, in what order

Used when you need to hang custom work off a darwin switch and the placement
matters. Verified against nix-darwin 26.05's rendered `/run/current-system/activate`.

## The built-in script slots, in render order

```
extraActivation   (activation-scripts.nix:118)  before launchd
launchd           (activation-scripts.nix:128)  unload/load the user agents
postActivation    (activation-scripts.nix:139)  after launchd
```

Only these built-in attribute names render. Custom names under
`system.activationScripts.<name>` are ignored by nix-darwin 26.05 — a script
that "didn't run" is usually one that was never rendered at all.

## Which slot for what

| Need | Slot | Why |
|---|---|---|
| Repair something the launchd step broke | `postActivation` | it runs after the agents are reloaded |
| Prepare state the launchd step reads | `extraActivation` | it runs before |
| Anything reading the user's `$HOME` | either, but say `/Users/<user>` explicitly | activation is root; `$HOME` is `/var/root` |

## Environment facts that bite

- Runs as **root**; `id -u` is 0. Get the user's session with
  `launchctl asuser "$(id -u -- <user>)" ...`.
- Runs under **`set -e`**. An unguarded non-zero command aborts the rest of the
  activation, so guard anything that can legitimately fail (an `ls`, a `grep`,
  a `kill` of a process that may already be gone).
- **`pkill`/`pgrep` patterns must not match the shell running them.** A pattern
  broad enough to catch the activation script itself kills the activation.
- The step runs on every switch, including switches where nothing changed, so
  keep it idempotent and cheap.
