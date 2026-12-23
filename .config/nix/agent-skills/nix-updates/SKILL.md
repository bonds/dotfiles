---
name: nix-updates
description: "How `nr --update` heals itself: the self-expiring flake-input pins (`nr-pins` snapshot/check/diagnose, the registry, exit codes 0/1/2/3), the git revert of a bad prebuilt-overlay bump, and the per-overlay smoke tests (`verify-darwin.sh`) that run before the switch. Use when a dependency bump fails to build, a pin was added or expired, an overlay release builds but the app is broken, or you are touching nr-pins, flake-pins.json or modules/overlays/*/verify-*.sh."
---

`nr --update` bumps three different kinds of dependency, and only one of them is
a flake input. `nr-pins` (`.config/nix/nr-pins`) gives all three a way back.

| Kind | Bumped by | Undone by |
|---|---|---|
| flake input (`nixpkgs`, `nixpkgs-unstable`, rev-pinned `pi`) | `nix flake update`, `pkgs/pi/update.sh` | a **pin** in `flake-pins.json`, expiring on its own |
| prebuilt overlay (`modules/overlays/*`, prebuilt `pkgs/*`) | its `update.sh` | `git checkout HEAD -- <dir>` (the last committed pin) |
| same, broken at runtime | — | the same revert, triggered by the overlay's smoke test |

## Exit codes

`nr` reads these, so they are part of the contract:

| code | meaning | `nr` does |
|---|---|---|
| 0 | nothing to do / everything verified | proceed |
| 1 | could not undo it, or a hook failed with nothing to revert | stop; do not switch, do not commit |
| 2 | a pin was written (registry + `flake.nix` rewritten) | rebuild |
| 3 | a prebuilt-overlay bump was reverted | rebuild |

## The three commands `nr` calls

- `nr-pins snapshot` → before `nix flake update`: remember the revs that build
  right now. A failed update can only pin a culprit back if this ran.
- `nr-pins check` → drops pins whose blocker has cleared, so they expire on
  their own. **A probe that cannot run is never read as "cleared".**
- `nr-pins diagnose <log>` → after a failed build: parse the failing derivation
  out of the log, then undo the most specific cause that explains it —
  an uncommitted overlay bump whose `pname` is that derivation (revert, rc 3),
  then a moved rev-pinned input whose package is that derivation (pin, rc 2),
  then a nixpkgs-family input whose branch head would have to *build* that
  package from source (pin, rc 2).
- `nr-pins verify <system-path>` → after a SUCCESSFUL build, before the switch:
  run each overlay's hook against the freshly built store path, revert on
  failure. `--all` audits every overlay instead of only the bumped ones.

## Recovering from an interrupted run

`nr --update` writes into `$HOME`, so an interruption leaves half-written update
output there: `flake-pins.json` from the update scripts, `flake.lock` from
`nix flake update`, `flake.nix` from `nr-pins`. Without a recovery step the guard
cannot tell that from hand work, refuses to apply `main`, and the re-run quietly
builds the stale tree.

`bin/nr-update-recover` runs first, and only when `--update` is given. It
restores every update-managed file that differs from `main` — the update
re-derives them a moment later — and `nr` takes its `git add` list from the same
place (`--paths`), so what gets reset and what gets committed cannot drift apart.
Tests: `bin/tests/nr-update-recover-test.sh`.

Versions of update-managed packages are **never hand-edited** here, so the list is
**derived, not written out**: every directory holding an `update.sh` contributes
the pin file that script names, and the rest is `flake.lock`, `flake-pins.json`
and the rendered `flake.nix`. That is not tidiness — a hardcoded list is what left
`pkgs/swival/sources.nix` uncommitted on every swival bump, so each bump dirtied
`$HOME` and the next plain `nr` refused to apply `main`. A new overlay or package
is now covered the day it lands.

Deliberately excluded, because restoring them could throw away real work:
`nr-pins` / `nr-pins-tests.sh` (scripts, hand-edited — `nr` commits them but never
restores them, `5824dcd`), `pkgs/pi` (its updater moves a registry rev; the package
definition is hand-written), and anything outside `.config/nix` (an update never
writes it, so the guard judges it as before).

Two other shapes of "it was interrupted, run it again":

- **Committed but not pushed** — killed between commit and push, or a TouchID
  prompt that went unanswered. The push is keyed on the branch being *ahead* of
  `origin/main`, not on this run having committed, so a re-run finishes it. The
  corollary: `nr --update` will also push unrelated commits that are sitting
  unpushed on `main`.
- **A live `nr-build` tmux session** — `nr` now reports that a run is already in
  it, instead of printing "started" for a session it did not create. That false
  success made a retry look like it had done the work when it had done nothing.

What still needs a human: a build failure the pipeline cannot explain (our own
modules, a stale FOD hash, an eval error) is left alone on purpose, so re-running
fails the same way.

## Invariants that keep this safe

- **The registry is the source of truth for `flake.nix`.** The block between
  `BEGIN/END nr-managed input pins` is generated — edit `flake-pins.json`, then
  `nr-pins apply` (or `check`, which reconciles). Every input the block owns is
  always declared, pinned or not, or every `inputs.X.follows` dangles.
- **Only `owner == NixOS && repo == nixpkgs` inputs are ever pinned**, never on
  an eval error, never on an input that did not move.
- **A revert needs a pure version/hash diff.** An overlay directory is only
  reverted when it is modified *and* every changed line is a pin line — a hand
  edit beside the bump is never discarded.
- **Skips are not failures, but they are not silent either:** a package missing
  from the closure, or matching two store paths, is reported and skipped;
  a hook that exists but cannot run is a **failure**.
- **A probe's verdict is read out of nix's own text, so strip ANSI before
  parsing.** Lix wraps the `--dry-run` "these N derivations will be built" list
  in CSI/CR sequences *even on a pipe*, so each drv line ends in `\e[0m`, not
  `.drv`; an anchored `sed` then matches nothing and every input is exonerated
  (`check` drops a live pin, `diagnose` refuses to pin). Capture the probe's exit
  status first, then `strip_ansi` — a pipeline would report the last command's
  status. Background: `docs/learnings/2026-11-13-lix-dry-run-list-is-ansi-wrapped.md`.
- **The system path for `verify` comes from nh's `>>> /nix/store/…` line** in
  the log `nr` tees. A no-change build prints none, and then there is nothing
  new to verify.

## Speed: early exits, parallel work and the background gate

`nr --update` is mostly I/O and duplicated work, not Nix builds:

- **Update scripts exit early when already current.** A version check against the
  pin file runs before any asset download. When a version does change, the hash
  comes from the publisher's metadata where possible: GitHub release
  `assets[].digest` for the GUI overlays, npm `dist.integrity` (sha512) for the
  opencode CLI, and `SHA256SUMS.txt` for omp. Ghostty has no digest and still
  downloads on a real bump; opencode's desktop zip falls back to
  `SHA256SUMS` + bundle checks if GitHub has no digest. Nix fetches the asset
  once at build time, and `verify-darwin.sh` smoke-tests the built payload.
- **Independent update scripts and pin probes run in parallel.** The scripts
  write disjoint pin files; `nr-pins check` runs every `(input, pname)` probe
  concurrently (with `--no-write-lock-file` so probes never race on the lock).
  A missing probe result is treated as "probe failed" and keeps the pin.
- **Pin checks are cached per branch head.** `nr-pins check` resolves each
  pinned branch's head with `nix flake metadata --refresh` (metadata only, no
  tarball/eval) and reuses a cached "still builds from source" verdict when the
  head rev, `flake.nix`/`flake.lock` fingerprint and TTL (`NR_PINS_CACHE_TTL`,
  default 24h) all match. Only "still builds" is cached, so a stale entry can
  keep a pin longer but never drop one; cleared pins and failed probes are
  never cached, and any head or flake change re-probes. Cache:
  `~/.cache/nr/pins-check.json`; `NR_PINS_CACHE=""` disables it.
- **The push gate runs once, in the background, niced.** After
  `nix flake update` `nr` stages the update-owned paths into a throwaway index,
  archives that candidate tree, and starts `bin/check` alongside `nh build`.
  The check is wrapped in `taskpolicy -b -d throttle nice -n 19` (macOS I/O +
  CPU background priority); because nix-daemon builds do not inherit that,
  `NR_CHECK_BACKGROUND=1` makes `bin/check` pass `--max-jobs 2 --cores 2` to
  `nix flake check`. Output goes to `~/.cache/nr/last-check.log`.
- **Reuse only on the exact committed tree.** After the switch and commit `nr`
  compares `HEAD^{tree}` with the checked tree. On a match a passing check lets
  it push both remotes with `--no-verify` and verify both remote-tracking refs
  with `rev-parse` (like `bin/push-both`); a failing check aborts the push and
  names the log. If a failed build reverted/pinned something, the stale check is
  killed and the gate runs synchronously on the committed tree instead.
- **Unattended runs lower priority for the update phase too.** When not
  interactive (tmux worker, agent, timer), update scripts, pin probes and
  `nix flake update` run under `nice -n 19` only. Do not add
  `taskpolicy -b -d throttle` there: the background QoS throttle slows
  whole-system Nix evals ~5x (pin check 232s vs 48s), while `nice` costs
  nothing measurable. An interactive run keeps them at full speed.
- **No-diff updates skip the build.** `nr` records `HEAD` + current system path
  in `~/.cache/nr/last-built` after a successful switch when `.config/nix` is
  clean; a later `nr --update` with no candidate-tree change and the same stamp
  skips `nh build`/switch (extra `nr` args or `-U` disable the skip). A plain
  `nr` still builds.

## Smoke-test hooks

`<overlay>/verify-<os>.sh <system-path> <pname> <package-out-path>`, called once
per `pname` the overlay's `default.nix` declares. A platform-agnostic
`verify.sh` is the fallback; the suffixed file wins. Shared helpers:
`modules/overlays/lib-verify.sh` — `verify_app <bundle> <version>` (present,
`codesign --verify --deep --strict`, `CFBundleShortVersionString` equal to the
derivation's version) and `verify_no_updater <bundle>`.

The opencode hook additionally proves `--version` matches the derivation and
that `models --standalone` still parses the real config (throwaway `HOME`, the
real `opencode.jsonc` copied in). `--standalone` goes **after** the subcommand.

Write a hook to assert only what is deterministic: a network-dependent check
must warn, not fail, or an offline `nr --update` reverts a good release.

## Changelogs during `nr --update`

- **A blank changelog is usually a failed URL guess, not an absent upstream.**
  `nix-what-changed` guesses `nixpkgs#<name>.meta.*` then
  `github.com/<pkg>/<pkg>`, which misses Python sub-packages, local derivations,
  date-tagged repos and upstreams with no releases. Look for null metadata in the
  on-disk cache and add an explicit `KNOWN_URLS` entry — that is the override
  point, and it has to stay in sync with both version files and the tests.
- **Test it through the flake environment, not the host Python.** Run the edited
  source from the flake's `python3.withPackages` (or with
  `PYTHONPATH="$PWD:$PYTHONPATH"` and a temporary cache): the system interpreter
  lacks the package's dependencies, so a plain `python3 tool.py` fails for
  reasons unrelated to the change.

## Working on this

- **Run the suite:** `bash ~/.config/nix/nr-pins-tests.sh` — 203 stubbed cases
  in ~1 min, never touches the real flake. Run it after *any* edit to `nr-pins`,
  its tests, or a hook: a collapsed line once merged `revert_overlay`'s
  `local dir=…` into a comment, and only the suite caught it.
- **Commit or stash real work in progress before `nr --update`.** It commits
  `flake.lock`, `flake-pins.json`, `nr-pins`, `nr-pins-tests.sh` and every
  overlay it bumped, under one fixed message. `5824dcd` is the scar: it captured
  a mid-edit `nr-pins` whose revert path was broken. The update's *own* files are
  recovered automatically (see above); a hand edit is not.
- **Verify a hook by hand** without switching:
  `bash .config/nix/nr-pins verify --all /run/current-system`.
- Manual recovery, when nothing automatic applies: `git revert` the bump
  commit, or restore one file from the checkout with
  `git -C $HOME/.local/share/dotfiles/worktree checkout HEAD -- <path>`
  (a linked worktree, so plain git needs no `--git-dir`/`--work-tree`; `--work-tree`
  does not scope pathspecs, and from the `$HOME` side a path outside that work tree
  is refused as `outside repository`).
