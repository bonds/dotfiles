# DST on macOS needs an SDL mapping and a Steam launch-option wrapper

**Date:** 2026-12-24

## Symptom

Don't Starve Together for Mac logs `...not supported, no mapping available`
for the Bluetooth Xbox Wireless Controller (`045e:0b13`, firmware 5.22) and
leaves Input Device greyed out. Setting Steam's LaunchOptions by editing
`localconfig.vdf` while Steam is open also disappears.

## Cause

DST bundles SDL 2.0.10, whose controller database predates the Bluetooth Xbox
Series controller GUID `030000005e040000130b000022050000`, so
`SDL_GameControllerMappingForGUID()` returns NULL. Separately, macOS Steam
runs as `steam_osx` (not `Steam`) and rewrites
`~/Library/Application Support/Steam/userdata/<id>/config/localconfig.vdf` on
exit, discarding edits made while it was running.

## Fix

`modules/home/dst-controller.nix` installs `dst-controller-wrapper` (sets
`SDL_GAMECONTROLLERCONFIG_FILE` to the pinned full SDL_GameControllerDB
database and execs the game; SDL 2.0.10 filters the file by platform at load
time and skips comments) and `dst-controller-setup`, which patches
`UserLocalConfigStore/Software/Valve/Steam/apps/322330/LaunchOptions` in each
Steam account's `localconfig.vdf`. Home-manager activation runs the helper on
every `nr`; it skips with a warning while `steam_osx` is running, so quit Steam
and rerun `dst-controller-setup` if activation reports a skip. Linux DST does
not need this.

Do not pass the database through `SDL_GAMECONTROLLERCONFIG` instead: SDL
2.0.10's env-var loader does not filter by `platform:` (later non-Mac lines
overwrite macOS GUIDs) and errors on comments and newer 2.0.16-format fields.
The full DB is pinned via `fetchurl` from `mdqinc/SDL_GameControllerDB` commit
`3fcd764d7663159540146fc2840e044938581c1e`.
