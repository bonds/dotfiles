# Naming your own tmux session `nr-build` makes `nr` refuse to run, and the session dies with no output

**Date:** 2026-12-04

## Symptom

Launching a remote rebuild from the agent shell the way `~/AGENTS.md` shows:

```bash
tmux new-session -d -s nr-build 'tmux set-option remain-on-exit on; fish -i -c "nr"; echo "NR_DONE rc=$?"'
```

The session vanished within seconds, no log file was created even with output
redirected, and the system generation never moved. `tmux ls` showed only the
unrelated `remote` session. Repeated with a differently named session
(`nrrun`) and `fish -i -c "nr" > /tmp/nr5.log 2>&1`: again no log at all.

## Cause

`nr` (`.config/fish/conf.d/15-functions.fish`) **creates and owns** a session
named `nr-build` when it is invoked non-interactively. Two collisions follow:

1. If a session called `nr-build` already exists — including the one the agent
   just created to hold the build — nr prints
   `nr: a run is already in the 'nr-build' session — not starting another`,
   returns 1, and the wrapper pane exits immediately. The pane's own output is
   lost because the redirect belongs to a shell that never got to run fish.
2. Naming the wrapper `nr-build` also makes the wrapper the thing nr refuses to
   start over, so the "already running" guard fires against the agent's own
   scaffolding.

## Fix

Do not create a session at all — invoke `fish -c 'nr'` from a plain SSH command
and let nr build its own session:

```bash
ssh host "fish -c 'nr'"          # prints: nr: started in tmux session 'nr-build'
ssh host 'tmux capture-pane -p -t nr-build | tail -30'   # poll
ssh host 'tmux has-session -t nr-build; echo rc=$status' # gone = finished
```

`fish -c` (no `-i`) is what makes nr take the tmux path; `fish -i -c "nr"` runs
in the foreground and needs a real tty (`open terminal failed: not a terminal`
without one). A unit-file-only change builds and switches in about 60 seconds,
so poll quickly — the session is often gone before the first 20 s check.

## Follow-up (2026-12-05): a *finished* run still blocks the next one

`tmux has-session -t nr-build` is true for a session whose pane is already
**dead** (e.g. started with `remain-on-exit on`, as the nightly `nr --update`
does). The guard only tests for existence, so a completed run looks identical
to a live one:

```
nr: a run is already in the 'nr-build' session — not starting another
```

while the pane actually says `NR_DONE rc=0` and `Pane is dead (status 0, …)`.
An agent that trusts the message concludes a build is in flight and waits for
nothing. Always read the pane before believing it:

```bash
tmux capture-pane -t nr-build -p | tail -5   # NR_DONE / 'Pane is dead' = leftover
tmux kill-session -t nr-build && fish -c 'nr'
```
