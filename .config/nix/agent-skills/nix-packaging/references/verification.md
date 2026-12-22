# Packaging verification discipline

- **Build-green is NOT done.** For GUI apps, prove `spctl -a -vvv -t exec <app>` accepts the bundle; for CLI apps, actually run the binary (`--version`, `--help`, or the failing subcommand) from the built system out-path.
- **Prefer fast checks** (`nix-instantiate --parse`, targeted `nix eval`) over full builds / `nix flake check` — long ones can blow a 30-minute agent time budget. The pre-push hook runs `bin/check` (docs-check, tests, ruff, full `nix flake check` and direct host evals) on push anyway; `bin/check --skip-nix` is the non-nix shortcut.
