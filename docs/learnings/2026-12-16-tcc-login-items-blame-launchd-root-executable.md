# TCC and Login Items blame the launchd job's root executable, not the script

**Date:** 2026-12-16

## Symptom

Privacy & Security listed dozens of rows named "bash" (nix store bash paths) and "osxphotos" across Photos, Files & Folders and App Management, and Login Items listed 15 background items all named "sh". Each nixpkgs bump of bash added another row.

## Cause

macOS TCC and Background Task Management attribute a process's access to the launchd job's root executable (and home-manager/nix-darwin wrap every `command` in `/bin/sh -c "wait4path /nix/store && exec ..."`). TCC keys the grant to that executable's code identity: for unsigned/nix scripts it is the store path or interpreter, and ad-hoc-signed apps fall back to cdhash unless the requirement is pinned to an identifier. So every store-path change (bash bump, osxphotos overlay bump, photo-export rebuild) created a new row. `tccutil reset <service>` resets a whole service (it rejects path-based clients with OSStatus -10814), so stale rows can only be cleared per service or by editing the user TCC db.

## Fix / takeaway

Wrap TCC-relevant launchd jobs in a signed .app with a tiny fork/exec launcher (pkgs/launcher/launcher.c + lib/mkLauncherApp.nix): launchd starts the app binary, it forks/execs the real script as a child so the app stays the responsible process; sign ad-hoc with `codesign -s - -f --identifier <bundleId> -r '=designated => identifier "<bundleId>"'` so the grant survives rebuilds. For Login Items, set `serviceConfig.ProgramArguments` directly (nix-darwin: leave `command` empty; home-manager: disable its agents and declare them at nix-darwin level) — BTM then names the item after the executable basename instead of "sh". To inspect the current per-service TCC rows without the protected db, open the pane in System Settings and read `log show --predicate 'eventMessage CONTAINS "loadAuthorizationStates"'`. After switching, reset the affected services (`tccutil reset Photos SystemPolicyAppBundles SystemPolicyDesktopFolder ...`) and re-allow the single app rows.
