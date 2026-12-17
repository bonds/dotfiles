# Login Items names legacy daemons from the executable basename and its file icon; BTM caches the path per label

**Date:** 2026-12-16

## Symptom

Login Items showed our launchd agents as "launcher", "HermesBackend", "NixGC" with generic exec icons even though the .app bundles had CFBundleDisplayName and CFBundleIconFile; renaming the bundle executable/adding a bundle icon changed nothing for existing entries, and some entries kept pointing at old /nix/store paths after the plist changed.

## Cause

For legacy LaunchAgents/LaunchDaemons (type 0x10008/0x10010) the Login Items extension labels the row with the executable file's basename and resolves the icon with NSWorkspace icon(forFile:) on the executable file itself — not the enclosing .app bundle's icon. Nix strips xattrs from /nix/store files, so a bundle icon in the store never reaches that lookup. Separately, BTM keeps the first-seen executable path for an existing job label: editing the plist's ProgramArguments to a new path (same Label) leaves the Login Items row on the old path (and old basename/icon), even after unload/load or bootout/bootstrap. Renaming the Label creates a fresh BTM record.

## Fix / takeaway

Name the launcher executable after the display name (spaces allowed) and point plists at a stable copy outside the nix store (~/Applications/Home Manager Apps for user agents, /usr/local/libexec/NixServices for system daemons). Apply a custom file icon by writing com.apple.ResourceFork (256-byte header + 'icns' resource + 50-byte map) and com.apple.FinderInfo with kHasCustomIcon (0x0400 at bytes 8-9) — see pkgs/launcher/mk-rf.py + set-icon-xattr.py; NSWorkspace setIcon produces the same xattrs. When changing the executable path of an existing agent, give it a new Label and remove the old plist (nix-darwin does not delete removed user LaunchAgents), otherwise BTM keeps showing the stale path. Also avoid `launchctl kickstart -k` on a job in spawn-failed state (it hangs); bootout + sleep 1 + bootstrap instead.
