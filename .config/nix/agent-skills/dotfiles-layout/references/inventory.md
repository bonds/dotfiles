# Config inventory

### Shell
- `.zshrc` — minimal zsh entry point (sources nix, execs fish)
- `.config/nix/modules/home/bash-profile.sh` — login-shell PATH repair for macOS (restores Nix profile precedence after `path_helper`); linked to `~/.bash_profile` and `~/.profile` on Darwin
- `.config/fish/config.fish` — entry point, delegates to `conf.d/`
- `.config/fish/conf.d/` — organized fish config split by concern:
  - `00-paths.fish` — env vars, PATH
  - `05-editor.fish` — EDITOR selection
  - `10-aliases.fish` — aliases
  - `20-ssh.fish` — SSH_AUTH_SOCK (Secretive on macOS)
  - `25-gcloud.fish` — `GOOGLE_APPLICATION_CREDENTIALS` (ADC for Google client libraries, readonly SA)
  - `30-interactive.fish` — starship, atuin, auto-tmux, fzf opts
  - `35-nix-github-token.fish` — exports `NIX_CONFIG` access-tokens from `gh auth token` (avoids GitHub rate limits during `nr --update`); no secret in the file
  - `36-gh-public-token.fish` — `gh-public` wrapper: injects a Keychain `public_repo` token as `GH_TOKEN` for third-party public repos; no secret in the file
  - `40-lm-studio.fish` — LM Studio CLI PATH (isolated from tracked files)
- `.config/fish/functions/` — autoloaded custom functions (`nr`, `hr`, `e`, `ls`, `tree`, `age`, `myip`, `myweather`, `nix-shell`, …)
- `.config/fish/fish_plugins` — fish plugin list
- `.config/starship/` — prompt configs: `darwin.toml`, `linux.toml`, `openbsd.toml`, `plain.toml` (fallback when no UTF-8)
- `.config/atuin/config.toml` — shell history database config

`$EDITOR` is helix (`hx`). Fish gotchas that have bitten:
- `if count $argv ...` mis-evaluates — `count` consumes the operator and bound as
  extra argv. Assign first: `set -l argc (count $argv)`, then
  `if test $argc -lt 1`.
- A `$VAR` used as a command must be a single token: `$EDITOR file` fails when
  the value is not an atomic command name.
- Use `date`, not `strftime` (not a fish builtin): `(date "+%Y-%m-%d")`.

### Terminal
- `.config/alacritty/alacritty.toml` — Alacritty terminal emulator (font, window size, clipboard)
- `.config/ghostty/config` — Ghostty terminal emulator (font, window size)
- tmux config managed via nix/home-manager (`modules/home/tmux.nix`) — catppuccin frappe theme, truecolor, cpu/ram/battery modules

### Editor
- `.config/helix/config.toml` — Helix editor (soft wrap)
- `.config/helix/languages.toml` — Helix language config

### Git
- `.config/git/config` — **the global git config** (moved here from `~/.gitconfig`, which is gone; tracked in this repo). The bare repo's own config lives inside `~/.local/share/dotfiles/config` (accismus) and is managed via `config config <key> <value>`.
- `.config/git/hooks/pre-commit` — pre-commit hook (fish indent/syntax check, reject `.pyc` files, gitleaks staged secret scan); uses tools from PATH and falls back to the flake devShell when one is missing. The bare repo's `core.hooksPath` points here.
- `.config/git/hooks/pre-push` — pre-push hook (archives the pushed tree and runs `bin/check` there; diffs without `.config/nix/` changes use `--skip-nix`, which still runs docs, fish/shell lint, tests and ruff). Same hooksPath mechanism.
- `.config/git/hooks/post-receive` — post-receive hook (server-side only; on sophrosyne, checks out the work tree after a push to main).

### SSH
- `.config/ssh/config` — SSH client config (Secretive agent on macOS, ControlMaster for `*.ggr.com`/`*.local`, auto-tmux on remote connections, port forwarding)
- `.config/ssh/keys` — authorized SSH keys (content tracked in git)
- `.ssh/authorized_keys` — symlink to `~/.config/ssh/keys`, created by nix activation (not tracked in git)

### Haskell
- `.config/ghc/ghci.conf` — GHCi config
- `.config/ghc/ghci.rio.conf` — GHCi RIO config
- `.config/ghc/rio.options` — RIO options

### Passwords & Secrets
- `.config/passage/` — password store (age-encrypted, via passage)

### Display
- `.local/share/icc/` — monitor ICC color profiles (Mstar, 3x U2718Q)

### Agent harness
- `AGENTS.md` — always-loaded agent instructions for `$HOME` (routing + non-negotiables; detail belongs in a skill)
- `DECISIONS.md` — settled choices and their rationale, so they stop being re-litigated (symlink into `.config/nix/pkgs/pi/decisions.md`)
- `~/.local/share/agents/memory/inbox.md` — **untracked**, written by every harness (pi's capture extensions, the opencode plugin, the hermes hook, `mem inbox add`); drained by `mem distill`
- `~/.local/share/pi/sessions/` — **untracked** JSONL session tree, searchable with the `recall` tool
- `~/.config/pi/` — pi's agent dir (symlinks from `.config/nix/pkgs/pi/`, merged settings); OMP mirrors it under `~/.config/omp/agent/` with data in `~/.local/share/omp/`
- `docs/learnings/` — per-repo lesson notes, written by `/learn` (symptom / cause / takeaway)

### Misc
- `.plan` — finger plan file
- `.config/background` — desktop background
- `.config/angband/` — Angband game config
- `.config/crawl/init.txt` — Dungeon Crawl Stone Soup config
- `.config/easyeffects/` — audio EQ presets
- `.config/another-window-session-manager/` — saved window session
- `LICENSE` — repo license

### Scripts (`bin/`)
Cross-platform utility scripts, organized by OS (every executable under `bin/`
outside `bin/tests/` and `bin/lib/` must appear here; `bin/docs-check` enforces it):
- `bin/` root — general utilities: `athome`, `bench`, `def`, `mylocation`, `rainbow`, `rdemo`, `repo2txt`, `runidris`, `sort_photos`, `wifi_qrcode`, `wol`, `youtube`
- `bin/athome` — check whether the default gateway's MAC matches the home router
- `bin/check` — the single gate (docs-check, local `mem doctor`, `bin/check-devshell` for fish/shell lint + tests + ruff, `nix flake check`, direct host evals); used by the pre-push hook and CI; `--skip-nix` for non-nix diffs
- `bin/check-devshell` — the devShell-side half of `bin/check`: fish syntax/format, shellcheck over every tracked shell script, `bin/tests/run`, and ruff over every Python file
- `bin/tests/run` — run every shell/plugin/extension/nr-pins/hook test suite against this tree (also runs in pre-push and CI)
- `bin/push-both` — run `bin/check` once on archived HEAD, push both remotes with `--no-verify`, verify refs with `rev-parse`
- `bin/bootstrap` — recreate the bare-repo checkout for accismus/sophrosyne/metanoia (`--dry-run` prints commands)
- `bin/restore-check` — verify the local-only restore checklist (Secretive, passage store/YubiKey, gh auth + Keychain token, agenix, host tokens)
- `bin/mem` — memory CLI launcher; the implementation is the `bin/lib/mem/` package (`cli`, `core`, `archive`, `archive_db`, `semantic`, `recall`, `graph`, `doctor`, …)
- `bin/mem-mcp` — single-executable stdio MCP shim for Osaurus/Claude/Cursor (execs `mem mcp`)
- `bin/hm-links` — audit/repair home-manager's symlinks in `$HOME`; see the nix AGENTS.md gotcha. `hm-links` audits, `--fix` repairs, `--scan` also finds orphans the current generation no longer manages.
- `bin/nr-guard` — keep `nr`'s `$HOME` and worktree checkouts in a state it can safely build
- `bin/nr-update-recover` — list/restore the files `nr --update` owns when an interrupted update leaves partial output
- `bin/hermes-brief-hook` — hermes `pre_llm_call` hook that injects `mem brief` once per session
- `bin/hermes-memory-hook` — hermes `post_tool_call` hook that captures real tool failures into the shared inbox
- `bin/metanoia-proxy` — wake-on-LAN helper for metanoia (wakes it locally or through `home.ggr.com`)
- `bin/neocode-release` — build and release a versioned NeoCode DMG and update its flake pin
- `bin/opencode-cache-report` — read-only prompt-cache report for OpenCode sessions
- `bin/photo-export-grant-check` — check that the installed `photo-export.app` still matches its Photos (TCC) grant
- `bin/photos-backup-test` — restart the `photos-backup` launchd agent and print its log
- `bin/runidris` — run/cache an Idris program by source hash (shebang-friendly)
- `bin/sort_photos` — move `.mp4`/`.jpg` files into `YYYY/MM/DD` from media metadata (`--dry-run` prints moves)
- `bin/swival` — PATH wrapper that supplies swival's DeepInfra key from agenix via `OPENAI_API_KEY`
- `bin/darwin/` — macOS-specific: `create_devbox_app_aliases`, `curl` (forwards to the nixpkgs OpenSSL curl), `macos-defaults` (system preference toggles)
- `bin/linux/` — Linux-specific: `idletime`, `maximize_across_multiple_monitors`, `vu1server`, `wear`
- `bin/openbsd/` — OpenBSD-specific: `packages`, `wipe`
- Haskell/Idris source: `rainbow.hs`, `rainbow.idr`

### Untracked scripts
Useful scripts that live in `~/bin/` but are symlinked or copied from elsewhere (not tracked in git):
- `kbdswitch` — macOS keyboard layout switcher (compiled Swift binary from `~/Documents/undated/repos/macos-cli-kbdswitch/`)
- `pnpm` — symlink to `node_modules/pnpm/bin/pnpm.cjs`
- `npx-wrapper.sh` — adds Nix profile paths to PATH before running npx
