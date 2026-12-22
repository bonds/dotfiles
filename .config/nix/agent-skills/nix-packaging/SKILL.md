---
name: nix-packaging
description: "Packaging prebuilt macOS .app bundles, DMGs, Python CLIs and verification in the dotfiles flake: Home Manager app paths, code signatures/Gatekeeper, FinderInfo icons, Zen policies, wheel/wrapper traps. Use when adding or updating a prebuilt app or CLI package, debugging a packaged app that won't launch, or touching overlay verify scripts."
---

Packaging detail moved out of `.config/nix/AGENTS.md` so it is loaded only when
the task needs it.

- [Prebuilt macOS apps and signatures](references/macos-apps.md) — DMG
  extraction (`undmg` vs `7zz`), where GUI apps live (`home.packages` /
  `$HOME/Applications/Home Manager Apps`), icon and `FinderInfo` xattr mechanisms,
  the notarized/ad-hoc signature rules, and Zen's managed-preferences history.
- [Python CLI/TUI apps](references/python-cli.md) — release wheels vs sdists,
  `format = "wheel"` naming, wrapper `PYTHONPATH`, dependency overrides.
- [Verification discipline](references/verification.md) — build-green is not
  done; fast checks vs full `bin/check`.

For the flake's general build/tree gotchas, see `.config/nix/AGENTS.md`; for
overlay bump/revert rules, see the `nix-updates` skill.
