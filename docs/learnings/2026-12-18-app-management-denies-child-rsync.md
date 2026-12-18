# App Management denies in-place writes from the sync app's rsync; swap whole bundles instead

**Date:** 2026-12-18

## Symptom

`org.nixos.nix-apps` failed on every login after a nixpkgs bump rebuilt
Osaurus:

```
rsync: [receiver] mkstemp ".../Applications/Home Manager Apps/Osaurus.app/Contents/Resources/zh-Hans.lproj/.InfoPlist.strings.cOG8ub" failed: Operation not permitted (1)
rsync error: some files/attrs were not transferred (see errors) (code 23)
```

The sync script had `set -e`, so the failed rsync aborted before its own
`Nix Apps.app` copy and after `--delete` had already removed the staging app
from `~/Applications/Home Manager Apps`. The launchd agent then exited 78
(exec path gone), no further syncs ran, and new apps (e.g. Palimpsest) were
never staged.

## Cause

macOS App Management (`kTCCServiceSystemPolicyAppBundles`) protects
Developer-ID-signed bundles (Osaurus.app, Zen.app) from in-place modification.
The TCC client is the child process doing the write (`rsync` from the nix
store), not the launchd root app, so granting `Nix Apps.app` App Management does
not help — `sandboxd` logs `kTCCServiceSystemPolicyAppBundles denied by TCC for
rsync`.

Creating a fresh bundle, renaming an existing bundle, and deleting a renamed
bundle are all allowed without the grant. Writing into a bundle after it is
copied is allowed too, as long as it has not been protected by an in-place
write.

## Fix

Do not rsync into an existing bundle. In `modules/darwin-apps.nix`'s
`nix-apps-sync`:

1. Compare source vs target with a read-only `rsync -n -i --recursive --links
   --checksum --exclude='Icon?'`. The `--links` matters: without it rsync prints
   `skipping non-regular file` on **stdout** for every framework symlink, so the
   non-empty output marks every Electron/Sparkle app as changed and re-copies
   multi-GB bundles on every login.
2. If changed, `ditto` the resolved source bundle into
   `$target/.nix-apps-tmp/<name>`, `chmod -R u+w`, preserve the old bundle's
   `Icon\r` file and bundle-level `com.apple.FinderInfo` xattr, then
   `mv` the old bundle to `$target/.nix-apps-old/<name>`, `mv` the new one
   into place, and `rm -rf` the old one.
3. Remove stale apps the same way (mv then rm), skipping `Nix Apps.app` so a
   failed run can never delete the staging agent itself.
4. Treat each app failure as `failed=1` and keep syncing the rest; exit 1 at
   the end with a message instead of aborting mid-run.

Note `osaurus.app` vs `Osaurus.app`: APFS is case-insensitive, so the
`setOsaurusIcon` osascript still matches the real bundle and succeeds (it is
Apple-signed, not blocked by App Management).
