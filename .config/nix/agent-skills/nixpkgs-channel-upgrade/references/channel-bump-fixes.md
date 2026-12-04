# Channel-bump fallout: the fix catalogue

Each entry is an error class that shows up when a channel moves, and the fix.
Confirm any option or flag name against the channel's own module source or the
tool's help before committing it — names are the easy thing to get wrong.

## Evaluation errors

- **A setting whose type narrowed.** The daemon's experimental-features setting
  became a list of strings. Give it a list, and build the list with the PLURAL
  list helper — the singular one wraps a single element in a list and fails the
  type check with an error that never names the real cause.
- **A package removed from the channel.** Eval fails saying the attribute has been
  removed. Grep the whole tree for the symbol: `rg` without `--hidden` silently
  skips dot-directories, so a search for a file under a dot-directory returns a
  false negative — pass `--hidden` or an explicit path. Then delete the package
  and every list that named it.
- **An initrd/systemd option removed** (the systemd-based initrd switch is one):
  drop the line.
- **Options re-named into a subtree.** Avahi's publish options moved under a
  single `settings.publish` subtree. Read the new names out of the channel's
  module source rather than guessing the old ones.

## Build and check failures

- **A Python package failing in the catch-conflicts phase** with a missing module,
  even though the wheel ships that module and the install succeeds. That phase
  only detects duplicate modules, so it costs a QA check, not correctness. Read
  the hook's own source in the channel's tree for its opt-out flag (a
  `dontUsePython...` flag) and set it on the package; do not guess the name.
  `dontCheckRuntimeDeps` is a different, still-valid flag.
- **A test-only failure that blocks the build.** A test can compare a snapshot
  checked into the source tree against an artefact it fetches over the network;
  when upstream regenerates one and not the other the check fails and everything
  downstream stops. Disable the check with an overlay
  (`<pkg> = prev.<pkg>.overrideAttrs (_: { doCheck = false; })`), commented with
  the upstream issue and a removal signal — the binary itself links fine.
- **A package that hardcodes a build output path.** SwifPM's output directory
  moved with the toolchain: a sandboxed build landed under a `Products/Release`
  path while a local one used a triple-named path, so an install step that copied
  a hardcoded path failed. Locate the artefact (search the build directory for the
  binary by name) and assert the match instead of pinning the path.
- **The deadnix gate rejects an unused lambda argument.** Overlays in this repo are
  written `(final: _prev: {...})`; one that needs only the second argument must be
  written `(_final: prev: {...})`. The leading underscore is what the linter
  accepts.

## After the switch

- Verify the running system: the system link under `/run` should point at the new
  generation's store path, and the version the rebuilt toolchain reports should
  have moved.
- A service that reads a secret through an environment file needs `KEY=value` in
  that file — systemd sets no variable from a bare value, so the service starts
  with the variable unset.
- Rotating a secret does not change the unit, so systemd leaves a running (or
  failed) unit holding the stale value. Key a restart trigger on the secret's
  path so a rotation takes effect; without it the change waits for the next
  unrelated switch. This alone does not fix a stricter validator that rejects the
  value — read the service's journal line, which names the offending setting.
