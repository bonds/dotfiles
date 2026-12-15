# dsh's Settings UI writes the same cordis.patch.yml a nix symlink would freeze

**Date:** 2026-12-14

## Symptom

Wanting dsh's model/provider config in the nix dotfiles hits the same wall as pi's `settings.json`: the obvious file to symlink, `~/.dsh/profiles/web/cordis.patch.yml`, is also the file the Settings UI writes, so a read-only symlink would silently break Settings → Models.

## Cause

dsh's Settings UI and a nix-managed config both target `$DSH_HOME/profiles/<profile>/cordis.patch.yml`, the single per-profile user patch layer. A `home.file` symlink would make it read-only and break Settings → Models (and `dsh plugin add`). dsh instead accepts `--patch <path>` (repeatable), documented as "an extra patch-list overlay applied after the profile layer" — a second, additive file that the UI never writes. Credentials live separately in `$DSH_HOME/.credentials.yaml`, and a provider can avoid that file entirely with `apiKeyEnv`.

## Fix / takeaway

Declare a read-only patch file in nix and have the wrapper pass it: `dsh web --patch /nix/store/.../dsh-patch.yml`. Verify composition with `dsh --profile web --patch <file> --dump-config` (note: `--help` does not compose the tree, so it proves nothing). Caveat: a Cordis config override replaces the whole entry config for that plugin id, so a nix patch and the UI both targeting `llm-pi-ai` collide — one owner per plugin.
