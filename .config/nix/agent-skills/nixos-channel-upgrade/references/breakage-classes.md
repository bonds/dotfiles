# Classes of channel-bump breakage

Each entry: what the eval or build says, how to confirm the cause, and the fix.
The classes recur every release; the examples are the shape of the thing.

## Option removed outright

**Symptom:** eval fails naming a file and line, on an option that no longer exists.
**Confirm:** grep the channel's source for the option name; if the declaration is
simply gone, it was removed rather than renamed.
**Fix:** delete the assignment. If the removed option carried real behaviour,
find what replaced it in the release notes or in the module that used to read it.

## Option renamed or moved

**Symptom:** eval fails on an unknown option, but the feature still exists.
**Confirm:** read the option's declaration in the new channel's source — that
gives the new attribute path and its type.
**Fix:** rewrite the assignment. **Watch for inverted polarity**: a positive
`enable` replaced by a negative `disable-*` (or vice versa) needs the boolean
flipped, not just renamed.

## Type narrowed

**Symptom:** eval fails with a type error where the old value was accepted.
**Confirm:** read the option's `type` in the channel.
**Fix:** match the new type exactly — a string that became a list of strings needs
a list, and the list-taking helper (`lib.optionals`, plural) rather than the
single-value one, which nests a list inside the list and fails one layer later.

## Package dropped from nixpkgs

**Symptom:** eval fails on a missing attribute.
**Confirm:** the attribute is absent from the new channel's package set; a search
of the repo finds the reference only because `rg` was run without `--hidden` (see
the SKILL.md rule).
**Fix:** drop it from the package list **and** remove any enablement of it in the
desktop/session config — a dangling extension id or config key fails separately.

## A dependency's own test fails on the new channel

**Symptom:** a long build dies late, in a check or install-check phase, on a test
unrelated to how the package is used.
**Confirm:** read the failing derivation's log. A test that compares a snapshot
in-tree against a model or fixture it fetches is the usual shape: upstream's data
and the test's expectation drifted apart, so it fails on any channel that builds
it from source.
**Fix:** overlay the package with the check disabled, and comment the upstream
issue plus a removal signal (the binary builds and links fine — only the check
fails).

## A Python build hook starts failing on an installed package

**Symptom:** a Python package fails after a successful install, in a hook phase,
with a module-not-found error for the package itself even though the wheel ships
that module and the installer reported success.
**Confirm:** read the hook's script in the channel's source. Its disable variable
is the one its own `if` tests.
**Fix:** set that variable in the package (`<flag> = true;`) with a comment saying
what regressed and when to remove it. A hook that only detects duplicate modules
costs a QA check, not correctness.

## Stricter validation of a generated config

**Symptom:** a service fails to start after the upgrade with a schema or type
error about a value that used to be accepted.
**Confirm:** establish what the process actually received before changing
anything — the source file's shape and ownership, whether the variable is in the
unit's environment at all, and what the generated config holds for that key. A
value that reads as empty or null usually means whatever was supposed to fill it
is not reaching the consumer: a secret file holding a bare value where an
`KEY=value` line is expected, an env var that is no longer expanded, or a key
that moved. **Find the governing module first** — search the store for a string
the unit itself sets (its `Environment=` settings path, say) with a `*.nix` file
glob; that module declares the mechanism, and reading it beats guessing at the
file.
**Fix:** supply the value in the form the new version wants (for an
`environmentFile`, a `KEY=value` line — a bare value is a variable *name* with no
value, which is exactly why the consumer sees null). That is necessary but not
always sufficent: if the error survives a correctly-shaped source, the remaining
fault is in how the consumer expands or reads it, and the answer is in its own
settings loader in the channel's source — not in another guess at the file.
**Then:** make the *generating* unit re-run when that source changes, with a
trigger whose value is content-addressed. Two ways to get this wrong, both
silent: (1) triggering the consumer service instead of the unit that expands the
source — an `envsubst` step in a `RemainAfterExit` oneshot is already active, so
nothing re-runs it and the consumer only re-reads the same stale file; (2)
triggering on `age.secrets.<n>.path`, a plain string that hashes identically
forever. nixpkgs content-addresses only a *path* value, so trigger on the
encrypted file itself. Then compare the generated file's mtime with the rotation:
an unchanged file is the tell that the trigger never fired.

## An overlay's self-expiring threshold is wrong

**Symptom:** a warning (or a smoke test) about an overlay pin, or the package is
silently older than expected.
**Confirm:** compare the channel's version of the package with the overlay's pin.
**Fix:** if the channel ships the same or newer, the overlay is dead weight and
can be deleted; if the pin is *ahead*, deleting it downgrades the package — fix
the threshold instead.

## Version drift that looks like a clean tree

**Symptom:** the built derivation reports an older version than the source says.
**Confirm:** read the version out of the evaluated derivation (or its build log),
not the working tree.
**Fix:** a rebase or reformat step reverted the version string; land it as a
follow-up commit (never amend or force-push something already pushed) and bump
the consuming lock again.
