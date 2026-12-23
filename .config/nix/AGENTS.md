# AGENTS.md

> **Also see:** `~/AGENTS.md` for the full dotfiles layout — shell config,
> scripts, machine-specific details (syncthing, photos, firesafe), and
> conventions (fish, doas, git workflow).

Personal nix flake for:
- macOS laptop **accismus** (`aarch64-darwin`, nix-darwin, primary `nixos-26.11` stable to avoid cctools ld64 crash)
- NixOS server **sophrosyne** (`x86_64-linux`, `nixos-26.11`, also at `sophrosyne.local` / `home.ggr.com`)
- NixOS workstation **metanoia** (`x86_64-linux`, `nixos-26.11` — currently offline, not plugged in)

## Git repo (accismus)

Accismus dotfiles: **git dir `~/.local/share/dotfiles/bare`**, the **apply checkout `$HOME`** (what `nr` builds — `nr` applies `main` to it itself before building), and a **separate edit checkout** at `~/.local/share/dotfiles/worktree` (a linked worktree of the same repo) — restructured 2026-10-31, when the git dir moved out of `~/.local/share/dotfiles/` itself.

- **Alias:** `config` — resolves the git dir by existence: `git --git-dir=$HOME/.local/share/dotfiles/bare --work-tree=$HOME` on accismus, `git --git-dir=$HOME/.local/share/dotfiles --work-tree=$HOME` on sophrosyne (still flat), `git --git-dir=$HOME/.config/dotfiles --work-tree=$HOME` on metanoia
- Defined in `~/.config/fish/conf.d/10-aliases.fish`
- **Edits:** make them in the edit checkout with plain git (`git -C $HOME/.local/share/dotfiles/worktree …`); `config` stages against `$HOME`, so it is for **applying** (`config checkout main -- :/`, or just let `nr` do it) and for repo-level queries (`config log`, `config push`)
- `nr` applies the committed tree to `$HOME` before every build, and warns when either tree is out of step with `main` (apply side holding local edits — kept, not clobbered; edit side behind or dirty)
- **Remotes:** `origin` (GitHub, `git@github.com:bonds/dotfiles.git`), `sophrosyne` (scott@home.ggr.com:~/.local/share/dotfiles — the server's own flat repo path, unaffected by the accismus move)
- Push both: `config push origin && config push sophrosyne`
- For comparison: sophrosyne's repo is a **bare repo at `~/.local/share/dotfiles/`** with a `post-receive` hook that checks out `main` into its `$HOME` on each push
- **Never `config add -A` from `$HOME`.** The nested repo is excluded by `.gitignore`, but every other untracked file in `$HOME` is not — stage explicit paths. (`status.showUntrackedFiles=no` hides untracked files from `status`; it does not make `add -A` safe.)

## Commands

**Always use `nr` for rebuilds.** The `nr` fish function (in `~/.config/fish/functions/nr.fish`, autoloaded) wraps `nh`, auto-detects the host to pick the right flake target, and handles the split build/activation (nh as user, then exact-path sudo/doas switch). Do not recommend raw `nixos-rebuild` or `darwin-rebuild` commands unless `nr` is broken.

**Agents run `nr` themselves (including the switch); Osaurus asks Scott.** `nr` is passwordless so an agent can activate a change; build-verify with `nh darwin build` first when iterating. The exception is Osaurus, whose sandbox blocks the switch, so it must ask Scott.

From any non-fish shell (agents, scripts, CI), `nr` is a shim installed on the profile PATH by `modules/home/base.nix` (agent bash shells do not get fish's `~/bin`). It execs `fish -c 'nr $argv' -- "$@"`, which re-execs itself inside tmux session `nr-build`. (Interactive fish still resolves the `nr` function before the shim.) The same module installs a `mem` shim that execs `$HOME/bin/mem`, so agents can run `mem` without `~/bin` on PATH.

```bash
# Agent / script use: --wait starts (or joins) the tmux session, waits for it,
# and returns the build's exit status. The worker writes the status to
# ~/.cache/nr/last.rc on every exit path, plus a per-run result file that
# --wait uses so a joined session cannot return an earlier run's status; output
# stays in ~/.cache/nr/last.log (and the tmux pane). The newest 20 result files
# are kept, and a failed run also saves ~/.cache/nr/run.<id>.log (newest 20).
# A missing result file means that run did not finish.
nr --wait

# A plain non-interactive `nr` still detaches and returns 0 immediately; poll
# `tmux has-session -t nr-build` and read ~/.cache/nr/last.rc afterwards.
# Peek at a running build:
tmux capture-pane -e -t nr-build -p | tail -30
# A leftover session blocks the next run: tmux kill-session -t nr-build
```

**Terminal-tool timeout ≠ switch failure.** If a foreground `fish -i -c 'nr'` call times out, the `darwin-rebuild switch` keeps running as root — don't relaunch it. Poll `ps -p <pid>` / `readlink -f /nix/var/nix/profiles/system` until the generation advances (or the process exits). A switch that ends with the generation UNCHANGED is a failure **unless the change cannot reach the system closure** — a docs, README or learnings-only commit leaves the derivation identical, so no new generation is expected and the apply step was the whole job. Tell the two apart: `nix eval --raw .#darwinConfigurations.<host>.system.drvPath`, then `nix-store -q --outputs` on it — if that prints the path `readlink -f /nix/var/nix/profiles/system` already shows, nothing needed building. Otherwise check the tmux pane for the error.

Verify the switch actually landed, don't trust the exit code alone. Confirm the symlink advanced and the new binary/version is present:

```bash
readlink -f /nix/var/nix/profiles/system   # should differ from before the switch
# on accismus, the thing you bumped should report the new version, e.g.:
opencode --version
```

```fish
# Rebuild current machine
nr

# Rebuild and update all flake inputs (commits flake.lock)
nr --update

# Rebuild and update specific input only
nr -U nix-index-database
```

### Per-machine fallbacks (only if `nr` breaks)

**accismus** (laptop):
```bash
# Build only
darwin-rebuild build --flake .#accismus
# Switch
sudo darwin-rebuild switch --flake .#accismus
```

**sophrosyne** (server):
```bash
# Build only
nixos-rebuild build --flake .#sophrosyne
# Switch
sudo nixos-rebuild switch --flake .#sophrosyne
# Deploy from laptop via ssh
nixos-rebuild switch --flake .#sophrosyne --target-host scott@home.ggr.com --use-remote-sudo
```

**metanoia** (workstation):
```bash
# Build only
nixos-rebuild build --flake .#metanoia
# Switch
sudo nixos-rebuild switch --flake .#metanoia
# Deploy from laptop via ssh
nixos-rebuild switch --flake .#metanoia --target-host scott@metanoia.local --use-remote-sudo
```

### Utility commands

```bash
# Format: alejandra (nix fmt is unreliable; prefer alejandra directly)
alejandra <file> ...

# Update flake inputs (commit flake.lock afterward)
nix flake update
```

### `nr-pins` — self-healing `nr --update`

`nr --update` bumps flake inputs, prebuilt overlays and prebuilt `pkgs/*`, and
`nr-pins` undoes any of those that break — pinning an input back to the last rev
that built (self-expiring), reverting an overlay bump from git, or reverting
after a smoke test fails on a successful build. Registry, exit codes, hook
contract and invariants: the `nix-updates` skill
(`.config/nix/agent-skills/nix-updates/SKILL.md`); run
`bash ~/.config/nix/nr-pins-tests.sh` after touching any of it.

## Structure

```
flake.nix          # Inputs + shared module wiring for all machines (no nixConfig — see Gotchas)
lib/
  syncthing-ids.nix  # Centralized Syncthing device IDs (accismus + sophrosyne)
  shared-modules.nix # Module path list shared by all platforms
  mkNixos.nix        # nixosSystem builder
  mkDarwin.nix       # darwinSystem builder
  mkDarwinPackage.nix # Binary overlay helper (exposed via callPackage)
  user-home.nix      # Platform-aware home directory resolver
hosts/
  accismus/        # Laptop nix-darwin config
    configuration.nix
  metanoia/        # Workstation NixOS config
    configuration.nix
    desktop.nix
    services.nix
    hardware-configuration.nix
    monitors.xml    #   GDM display config (extracted from configuration.nix)
  sophrosyne/      # Server NixOS config
    configuration.nix
    hardware-configuration.nix
    networking.nix
    security.nix
    services.nix
    storage.nix
modules/           # Shared modules
  overlays/          # Binary package overlays (mostly darwin; zen-browser is dual-platform)
    darwin.nix       #   Master list of darwin overlays (includes vudials)
    zen-browser/     #   Pinned zen-browser binary + update.sh (darwin .dmg + linux tarball, dual-platform)
    opencode/        #   Pinned opencode CLI + desktop binaries + update.sh
  home/            # Home-manager modules (all machines)
    base.nix        #   Shared base: stateVersion, tmux, what-changed (reduces per-host duplication)
    direnv.nix      #   direnv configuration
    gnome.nix       #   GNOME dconf, extensions, keybindings (metanoia only)
    hermes-desktop-app.nix # Hermes Desktop .app wrapper (accismus, home.packages)
    macos-apps.nix  #   macOS GUI .app bundles via home.packages (accismus)
    misc.nix        #   WirePlumber, uBlock, fish plugins, ulauncher (metanoia only)
    orca.nix        #   Orca AIDE .app via home.packages (accismus)
    polyptych.nix   #   Polyptych (spanned fullscreen video player)
    pi.nix          #   pi coding agent: models.json + mcp.json (generated), symlinked
                    #   extensions/skills/prompts/keybindings from pkgs/pi/, settings merge
    tmux.nix        #   Catppuccin tmux theme, truecolor, cpu/ram/battery modules
    what-changed.nix #  what-changed LLM changelog summaries
    zen-policies.nix #  Zen browser policies (shared by accismus + metanoia)
  packages/         # Per-machine package lists
    dev.nix         #   Dev tools (shared: editors, languages, SCM)
    utils.nix       #   System utilities (shared: file, network, system tools)
    desktop.nix     #   metanoia workstation packages (GNOME, Steam, etc.)
    macos.nix       #   accismus-specific system packages (CLI tools, binaries)
  nixos-common.nix  # Shared NixOS settings — auto-included by mkNixos.nix (not per-host)
  darwin-agents.nix # accismus launchd user agents (extracted from the host config)
  vudials-uids.nix  # Scott's dial UID defaults (imported by both accismus + metanoia)
  bash-to-fish.nix  # Shell detection: bash → fish exec wrapper
  fish-command-not-found.nix  # nix-locate based command-not-found handler
  prune-generations.nix  # Nix generation pruning (darwin + Linux)
  ssh-authorized-keys.nix  # Symlink ~/.config/ssh/keys → ~/.ssh/authorized_keys
  ...[service modules: minecraft-bedrock, dst-server, firesafe-backup, etc.]
```

## Gotchas

- **home-manager does not remove a directory symlink when a managed path becomes per-file links.** HM re-links every managed file on each activation, but `cleanOldGen` only removes leaves. So if a path changes from one whole-dir `home.file` symlink to per-file entries (e.g. `~/.pi/agent/skills` → `~/.pi/agent/skills/<name>`), the old directory symlink survives and keeps resolving into an OLD generation — and dangles once that generation is collected. Observed 2026-10-18 as pi's `[Skill conflicts]`: every skill was visible twice, once through the stale dir symlink. `bin/hm-links` audits (`hm-links`), repairs (`--fix`), and finds leftovers the current generation no longer manages (`--scan`); `modules/home/base.nix` runs `hm-links --fix --quiet --generation "$newGenPath"` after `linkGeneration` on every activation, so this self-heals. **Pass `$newGenPath`, never the gcroot:** home-manager only re-points `~/.local/state/home-manager/gcroots/current-home` at the very end of activation (`nix-store --add-root`, near the end of the script), so reading it mid-activation resolves to the PREVIOUS generation — a "repair" there relinks every file backwards and silently undoes `linkNewGen` (observed: 40 links reverted to the old generation, while the new generation was correct). Gotchas in writing it: `home-files` is itself a symlink to `<hash>-home-manager-files`, so resolve it before comparing targets; and BSD `find -lname` does not let `*` cross `/`, so `-lname '*/home-manager-files/*'` matches nothing while `'*home-manager-files*'` works.
- **`inputs.nixpkgs.follows` can break things on stable channels.** Letting an input follow your nixpkgs can cause build failures if the input expects newer nixpkgs APIs than the stable channel provides. If an input fails to build on a stable channel, remove its follows so it uses its own pinned nixpkgs. This has happened with home-manager and arion in the past.
- **`nix flake check` works on darwin** — NixOS configs evaluate fine cross-platform. Cannot cross-build x86_64 from aarch64 though; build directly on the target machine or deploy via `--target-host`. Runs `format-check` (alejandra), `deadnix-check`, `statix-check`, `secrets-check` (gitleaks), and the two pytest suites from the root flake's `checks`: `what-changed-test` (nix-what-changed) and `reel-summarize-test` (reel-summarize). The non-hermetic `photo-export-test` (host Xcode) is NOT a check — it lives under `packages` and is built explicitly with `nix build .#photo-export-test` on a machine that has Xcode, because `nix flake check` builds every check and would fail without that exact Xcode.
- **Re-signing icon-baked bundles (`codesign --force --deep --sign -`).** Any overlay that rewrites a signed macOS bundle — Hermes' Info.plist+icon, opencode-desktop's `app-update.yml` removal, NeoCode — must re-sign ad-hoc as the last install step, or the broken seal makes macOS report the app as "damaged". Verify with `codesign --verify --deep --strict <app>` on the built out-path. Two traps: (1) a symlink pointing outside the bundle is an "invalid destination for symbolic link in bundle" — Hermes must COPY its `dist`/`package.json`, not symlink them, before signing; (2) osaurus is deliberately NOT re-signed and does NOT bake its icon (its bundle is notarized — see the `nix-packaging` skill). **Zen is deliberately NOT in this list any more** — its bundle is a pristine `undmg` extraction and keeps Mozilla's original signature (see `nix-packaging` → `references/macos-apps.md`).
- **After changing an app's icon, relaunch the Dock (`killall Dock`) — and usually Finder too.** macOS caches app icons in `iconservices`; replacing the `.icns` in a bundle (or redeploying the bundle) does NOT refresh the Dock tile, Spotlight, or Finder. The bundle can be provably correct (`md5` of `Contents/Resources/<icon>.icns` matches, `CFBundleIconFile` points at it) while the Dock still shows the old icon. Fix: `killall Dock` (and `killall Finder` if Finder/Quick Look is stale). If it still doesn't take, `touch` the `.app` bundle and `killall Dock` again. This bit us after swapping the Raven placeholder icon — the icon was correct on disk the whole time.
- **`statix-check` must NOT use `--config`** — statix silently ignores config files inside `/nix/store` (oppiliappan/statix#71), and flake checks run with cwd = `${self}` which IS a store path. The `statix.toml` at the repo root (disabling `repeated_keys`) is auto-discovered by name, so the check runs plain `statix check .`. Don't run `statix fix` unprompted — the W20 `repeated_keys` lint is intentionally disabled because NixOS modules idiomatically repeat attrset keys (e.g. `boot.loader.*`, multiple `systemd.services.*`).
- **`nixos-rebuild switch` needs sudo.** Remote deploy from laptop uses `--target-host scott@host --use-remote-sudo`. Passwordless sudo (`NOPASSWD` in sudoers) is needed for automated deploys.
- **`flake.lock` is tracked.** Commit it after `nix flake update`.
- **`warn-dirty = false`** is set in `nix.conf` — builds work fine with uncommitted changes.
- **`flake.nix` deliberately has NO `nixConfig` block.** The binary caches are configured in `~/.config/nix/nix.conf` only (the `extra-*` variants, tracked in dotfiles). Do not add a `nixConfig` block to "keep both in sync" — there is nothing to sync. Reasons: (1) Lix defaults `accept-flake-config` to `ask`; run non-interactively (agent/CI/`nr`) it *ignores* the flake's settings with a warning rather than applying them, so the block would be noise, not effect; (2) once a setting is approved, `ConfigFile::apply` calls `globalConfig.set(name, value)`, which sets the value *globally* rather than appending `extra-*` after the daemon's list — a surprising override for a setting that already works at user level; (3) it is a privileged surface (Lix's own warning: "may allow the flake to gain root"). If you are ever tempted to add restricted settings to the flake, add them to the user `nix.conf` instead.
- **Uses `pkgs.lix`** as the nix package on all machines, not the default `pkgs.nix`.
- **`allowUnfree = true`** — required for `helvetica-neue-lt-std` font on laptop.
- **All machines use two nixpkgs:** `nixos-26.11` (stable) for most packages, `nixpkgs-unstable` for select packages (passed via `pkgs-unstable` specialArg).
- **`nix-index-database`** replaces the old `~/bin/nix-command-not-found` hand-rolled script with the upstream module.
- **`nix fmt` is unreliable.** It sometimes fails on stdin ("unexpected end of file"). When it does, run alejandra directly on the changed files instead: `alejandra <file> <file>...`.
- **Run alejandra after every nix file change.** Before building or deploying, always format any modified `.nix` files: `alejandra <file> <file>...` (from both `~/.config/nix` and `~/Documents/undated/repos/nix-vudials`).
- **NEVER commit secrets to the repo.** All secrets (passwords, API tokens, private keys) must live outside git as local-only files on the target machine. The repo only references their paths. **Exception:** agenix-encrypted `.age` blobs are safe to track (encryption makes them non-secret; that's the agenix model).
- **Secrets scanning runs via `nix flake check`** (not at build time). The `secrets-check` derivation lives in `flake/checks.nix` and runs `gitleaks detect`. Both the pre-push hook (`.config/git/hooks/pre-push`) and CI run `bin/check`, which runs `bin/docs-check`, local `mem doctor`, `bin/tests/run`, `ruff check` (pinned in the flake devShell), `nix flake check` (building every check for this system, including the two pytest suites) and the direct host evals. To run gitleaks alone: `nix build .#checks.aarch64-darwin.secrets-check`.
- **Local-only secrets on the server must have a `warn_missing` check.** If a service reads a secret file that lives outside the repo (e.g. `/etc/ddns-token`, `/etc/email-pass`), add a corresponding `warn_missing` check in `system.activationScripts.checkSecrets` in `hosts/sophrosyne/configuration.nix`. This prints a clear warning at activation time telling the admin what the secret is for and where to find it (e.g. Bitwarden).
- **After every nix file change, always run the build step to catch errors before attempting a switch.** The switch step requires `sudo` which may fail remotely; the build step catches evaluation and compilation errors first. Do not commit and push changes to sophrosyne or metanoia without first building remotely to verify they compile clean.
- **When changes require a reboot to take effect (kernel params, boot config), tell the user explicitly.** After a successful switch, check whether any changes need a reboot — `boot.kernelParams` changes always do, as do filesystem changes and some systemd settings. Say "reboot needed" rather than just "run nr".
- **After each batch of changes, commit and push to all remotes** (`git push origin && git push sophrosyne`).
- **Hooks are in `.config/git/hooks/` (tracked in git, `hooksPath = .config/git/hooks` in repo git config).** Currently: `pre-commit` (rejects `.pyc` files, checks fish formatting/syntax, scans staged changes with gitleaks) and `pre-push` (archives the pushed tree and runs `bin/check` there; diffs that do not touch `.config/nix/` pass `--skip-nix`, while docs-check, fish/shell lint, tests and ruff still run). Bypass the pre-push hook with `git push --no-verify`. The flake checks cover only `.config/nix`; `bin/docs-check` covers the repo-root docs (`README.md`, `AGENTS.md`).
- **Pushing to a checked-out branch on a remote** requires the remote repo to have `receive.denyCurrentBranch = updateInstead`. This does **not** apply to sophrosyne — its dotfiles repo is bare (see below), so pushes land on a branch that is not checked out and no `denyCurrentBranch` config is needed.
- **Sophrosyne's dotfiles repo is a BARE repo at `~/.local/share/dotfiles/`**, not a normal clone. Verified 2026-10-11: `git --git-dir=$HOME/.local/share/dotfiles config --get core.bare` → `true`, `git --git-dir=$HOME/.local/share/dotfiles worktree list` → `/home/scott/.local/share/dotfiles (bare)`, and `~/.git` does not exist. A `post-receive` hook (via `core.hooksPath` → `~/.config/git/hooks`) checks out `main` into `$HOME` on each push to `main`. Do NOT set `core.bare = false`. `.ssh/authorized_keys` is not tracked in git; each machine's nix activation script creates the symlink to `~/.config/ssh/keys` with the correct OS-specific path.
- **Accismus dotfiles: git dir `~/.local/share/dotfiles/bare`, apply checkout `$HOME`, edit checkout `~/.local/share/dotfiles/worktree` (restructured 2026-10-31).**  
  The `config` alias (`alias config='git --git-dir=$HOME/.local/share/dotfiles/bare --work-tree=$HOME'` on accismus; `~/.local/share/dotfiles` + work tree `$HOME` on sophrosyne; `~/.config/dotfiles` on metanoia) wraps git for this repo. Edit in the checkout with plain git, commit, push both remotes, then run `nr` — it applies the committed tree into `$HOME` itself before building (refusing if `$HOME` holds local edits, and naming them). By hand the apply is `config checkout main -- :/`. Remotes: `origin` (GitHub, `git@github.com:bonds/dotfiles.git`) and `sophrosyne` (`scott@home.ggr.com:~/.local/share/dotfiles`). Use `config` from `$HOME` so pathspecs resolve.
- **When renaming a host**, keep old hostnames in SSH config during the transition. After the first rebuild with the new hostname, clean up old references in ssh config and known_hosts.
- **The `dragon` pool on sophrosyne is intentionally degraded.** One drive (`nvme-JAJP600M4TB_C2525C6C11301647512`) is kept offline on purpose. Don't panic if `zpool status` shows DEGRADED — this is expected.
- **Fish `$` escaping over `ssh 'bash -c \"…\"'` bites every time.** Machines default to fish. In an `ssh host 'bash -c "…$VAR…"'` the fish layer mangles `$`/`$?` before bash sees it; always use a temp script file (`ssh host 'bash -s' < script.sh`) for anything with shell variables or `$()`. Also `$?` doesn't work in fish (use `$status`) — an easy false-"auth failed" during doas/rebuild diagnostics.
- **Nix `''…''` string interpolation traps.** In a nix `''…''` block, `$VAR` and `${VAR}` are nix interpolations. Shell variables must be written `''$VAR` to stay literal for the emitted script, while nix-package paths use `${pkgs...}` (interpolated). Getting the two mixed caused repeated "undefined variable" eval errors and activation-segment failures (e.g. `SFTP_CMD` in `photoRsyncKey`). When in doubt, `nix eval --raw` the rendered content to confirm what the script actually contains before relying on it.
- **NixOS activation snippets are wrapped in a `trap ERR` that aborts the whole switch on any non-zero step.** Any `chown`/`install`/`chmod` in an `activationScripts` snippet that returns non-zero on a re-run (already-applied state) makes the switch fail with `Activation script snippet 'X' failed` + `Failed to run activate script` (exit 2). Make snippet steps idempotent with `|| true` and end with `:` so a re-run never aborts activation. Reproduced with the `photoRsyncKey` snippet; fixed by guarding every step.

- **VU dials live in a separate flake** at `~/Documents/undated/repos/nix-vudials` (`github:bonds/nix-vudials`). It exports `overlays.default` (vuserver + vuclient packages), `nixosModules.default`, and `darwinModules.default`. Dial UIDs are configured in `modules/vudials-uids.nix` in this repo (shared by accismus + metanoia).
- **Launchd agents auto-restart on `darwin-rebuild switch`** via an activation script that detects package hash changes. To manually bounce them: `launchctl kickstart -k gui/501/org.nixos.vuserver && launchctl kickstart -k gui/501/org.nixos.vuclient`.
- **The disk dial reads Finder-consistent "available" (free + purgeable), not `df` used.** `get_disk()` in `~/Documents/undated/repos/nix-vudials/pkgs/vuclient/default.nix` shells out to `apfs_free` (a 27-line Swift tool from `luckman212/apfs-free`, installed at `/usr/local/bin/apfs_free`, **not in nixpkgs**) which calls Apple's public `URLResourceKey.volumeAvailableCapacityForImportantUsageKey` — the same number Finder/DaisyDisk show. It returns percent **used** (100 − available) to keep the dial's 0-100 used convention; falls back to `shutil.disk_usage("/")` on Linux. `df`/`diskutil` cannot report purgeable — it's a CacheDelete-computed value exposed only via that API. `apfs_free` runs in ~25ms, fine for the 1s poll.
- **Deploying a change to a github-pinned flake input from an agent:** edit `flake.nix` to `git+file:///Users/scott/Documents/undated/repos/<repo>`, run `nix flake update <input>`, `nr`, verify, commit+push the repo, revert `flake.nix` to the github URL, `nix flake update <input>` again (same rev → narHash matches, **no rebuild needed**), commit `flake.lock`, push both remotes. Note: `nix build --expr` with `--override-input` does **not** propagate through `builtins.getFlake` — the URL edit + lock update is the reliable path.
- **VU dials require the FTDI VCP driver (dext)** installed once manually from [ftdichip.com/drivers/vcp-drivers/](https://ftdichip.com/drivers/vcp-drivers/). On darwin the device path is `/dev/cu.usbserial-DQ0164KM`; on NixOS it's `/dev/vuserver-DQ0164KM` (managed by udev rules in the vudials module).

- **The opencode overlay on accismus (`modules/overlays/opencode/default.nix`) pins the V2 line on purpose.** V2 is a rewrite: the CLI is published only on npm (`@opencode/cli` → payload `@opencode/cli-darwin-arm64`), so `update.sh` walks the `v2.*` git tags instead of `releases/latest` (which still points at the V1 line), exits early when already current, and otherwise pins the CLI to npm's `sha512` `dist.integrity`; `verify-darwin.sh` checks the built payload's `--version` and config. nixpkgs' `opencode` is the V1 line — do not substitute it. V1 and V2 share the `opencode` binary name and config dirs, so they cannot coexist: roll back with `git revert` of the bump commit + `nr`.
  - **`opencode-desktop` follows the same V2 tag since v2.2.5**, the first V2 release with Electron assets (`opencode-desktop-mac-arm64.zip`, 756 MB unpacked — every bump adds ~320 MiB to the store). `update.sh` bumps it from that tag using GitHub's published asset digest (falling back to a download cross-checked against `SHA256SUMS`), and leaves the pin alone (warning, not a `die`) on a tag that ships no desktop asset. Bundle layout is unchanged from V1: strip `Contents/Resources/app-update.yml` to kill the built-in auto-updater, re-sign ad-hoc, `dontFixup = true`.
- **`nr --update` on darwin uses `update.sh` scripts, not `nix-update`.** Binary overlays under `modules/overlays/<pkg>/` are updated by their own `update.sh` scripts (called from `nr --update`), not by `nix-update`. `nix-update` doesn't work here because the packages live under `modules/overlays/` (not `pkgs/`) and use the `mkDarwinPackage` wrapper instead of `stdenv.mkDerivation`. The `update.sh` scripts handle both version bumps and SRI hash recomputation. If you add a new binary overlay, write an `update.sh` for it and wire it into `nr` — don't add it to a `nix-update` loop.

## Packaging apps

Prebuilt macOS `.app` bundles, Python CLIs and their verification rules are in
the `nix-packaging` skill
(`.config/nix/agent-skills/nix-packaging/SKILL.md`) — load it before adding or
updating one. Keep this file for build/tree gotchas, not packaging detail.

## Repo workflow

Moved out of the always-loaded `~/AGENTS.md` so it costs nothing until you are
working in this repo:

- **Tag and release when you bump a version.** A Git tag is not a GitHub release — create the release too, with notes built from `git log` since the previous tag (auto-generated notes are empty on repos with no PRs): `gh release create <tag> --notes-file <file>`. Creating releases needs `Contents: write`; the fine-grained `gh` PAT may lack it (HTTP 403) — the classic `public_repo` token in the `gh-public-token` Keychain item works for public repos. Worked example: `~/src/bonds/polyptych/AGENTS.md` → Releasing.
- **Version bump policy for `what-changed`:** Bump the minor version (e.g. `0.4.0` → `0.5.0`) whenever user-facing features, behavior, or dependencies change. Bug fixes and internal refactors get a patch if there's a prior tagged release, otherwise batch into the next minor. Keep `default.nix` and `pyproject.toml` in sync.
- **`config add` WITHOUT `-f` for `nix-what-changed`:** The directory has a `.gitignore` that excludes `__pycache__/`. Using `config add -f` overrides it and tracks `.pyc` files, which then need a cleanup commit. Use plain `config add .config/nix/pkgs/nix-what-changed/what_changed/<file>.py` for individual files, or `config add .config/nix/pkgs/nix-what-changed/` (without `-f`) to respect the gitignore. A pre-commit hook (`.config/git/hooks/pre-commit`) rejects `.pyc` files automatically if you forget.
- **`flake.lock` changes:** When a commit includes a `flake.lock` update (e.g. after `nr --update`), push both remotes normally (`config push origin && config push sophrosyne`). The sophrosyne post-receive hook does a force checkout so there is no "dirty work tree" rejection. If sophrosyne independently updated its flake.lock (via `nr --update` on the server), the next push from accismus will overwrite it — this is intentional. If you need sophrosyne to pull changes without accismus pushing:
