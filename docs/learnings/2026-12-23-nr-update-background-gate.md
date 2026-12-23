# `nr --update` spent most of its time on duplicated work, not Nix

**Date:** 2026-12-23

## Symptom

`nr --update` took ~25 minutes on an update night and ~4 minutes with no
changes at all. Profiling showed `nr-pins check` alone took 1:24 for two pins,
the three host evals in `bin/check` took 55 + 22 + 30 s sequentially, and the
pre-push hook ran the full gate twice (once per remote).

## Cause

- The six overlay updaters had no early exit when already at the latest
  version, so every run downloaded ~1.4 GB of release assets before rewriting
  the same pins.
- The updaters and `nr-pins check`'s probes ran sequentially; the probes are
  independent whole-system dry runs.
- `nr --update` pushed `origin` and `sophrosyne` separately, so the pre-push
  hook's `bin/check` ran twice.
- `nice` alone does not throttle disk I/O on macOS, and nix-daemon build
  processes do not inherit the client's `nice`/`taskpolicy` policy.

## Fix

- Updaters read the current version first and exit early; when a pin moves they
  use publisher metadata (GitHub `assets[].digest`, npm `dist.integrity`, omp's
  `SHA256SUMS.txt`) instead of downloading the asset, falling back to download
  and hash only when no digest exists. `verify-darwin.sh` still smoke-tests the
  built payload.
- Update scripts run in parallel; `nr-pins check` probes every `(input, pname)`
  pair concurrently with `--no-write-lock-file`.
- `nr --update` stages the candidate tree in a throwaway index, starts
  `bin/check` in the background alongside `nh build` under
  `taskpolicy -b -d throttle nice -n 19`, and reuses the result only when
  `HEAD^{tree}` matches the checked tree. `NR_CHECK_BACKGROUND=1` caps the
  check's daemon builds with `--max-jobs 2 --cores 2`. On success it pushes
  both remotes once with `--no-verify` and verifies the refs; on failure it
  aborts the push and names `~/.cache/nr/last-check.log`. A changed tree
  (revert/pin) falls back to a synchronous check.
- Unattended update work (updaters, pin probes, `nix flake update`) uses
  `nice -n 19` only. `taskpolicy -b -d throttle` slowed whole-system Nix evals
  ~5x (`nr-pins check` 232s vs 48s); keep taskpolicy for the background
  `bin/check`, not the update phase.
- `nr-pins check` caches "still builds" probe verdicts in
  `~/.cache/nr/pins-check.json` keyed by branch head rev + flake.nix/lock
  fingerprint with a 24h TTL (`NR_PINS_CACHE_TTL`). Repeated updates with
  unchanged heads skip the ~65s whole-system probes (~2s instead); only
  "still builds" is cached so a stale entry can never drop a pin. Cleared pins
  and failed probes are not cached.
- `bin/check` evaluates the three hosts in parallel. A no-diff update whose
  `HEAD` and current system match `~/.cache/nr/last-built` skips the build and
  switch.
