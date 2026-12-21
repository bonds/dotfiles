---
name: dotfiles-layout
description: "Inventory of the tracked dotfiles: which file under $HOME holds shell (fish, the `config` alias), terminal (alacritty, ghostty, tmux), editor (helix), git, ssh, nix, haskell, password-store, DECISIONS.md and script config. Use when locating an existing config, answering where is X configured or what is in ~/.config, deciding where a new tracked file belongs, editing or applying a tracked file, or untracking a file."
---

Paths are relative to `$HOME` unless absolute. Machine and service details
are in the `machines-and-services` skill.

`~/src/` holds the active code: `~/src/bonds/<name>/` (config, dotfiles, local,
osaurus, polyptych) and `~/src/hihello`. `~/Documents/undated/repos/`
is an **archive** of finished or abandoned work — read-only reference, never a
place to work, and not to be deleted: it holds the only local copy of
`nix-vudials` and `macos-cli-kbdswitch`, so the paths into it in
`.config/nix/AGENTS.md` are intentional, not stale.

### The bare repo and the `config` alias

Tracked files are **edited in the checkout** —
`~/.local/share/dotfiles/worktree/` on accismus — with plain git (it is a linked
worktree of the same repo). That checkout and `$HOME` are two checkouts of one
bare repo with different jobs:

| checkout | role |
|---|---|
| `$HOME` | **apply target** — `nr` brings it to `main` before every build; by hand `config checkout main -- :/` |
| `~/.local/share/dotfiles/worktree` | **edit target** — every edit is made here |

The git dir is `~/.local/share/dotfiles/bare`. Untracked files are hidden from
`git status` (`status.showUntrackedFiles = no` in the bare repo's config), so
`git status` stays readable — but that does **not** make `git add -A` safe: from
`$HOME` it would stage every untracked file there. The nested repo is excluded by
`.gitignore` (`.local/share/dotfiles/`), everything else is not. Stage explicit
paths, and pass `-uall` to `status` when you need to see untracked files.
`--showuntrackedfiles` is **not** a git flag — it exists only as the config key,
so passing it dies with `fatal: unrecognized argument: --showuntrackedfiles`.

An absolute `~/.config/nix/...` path resolves to the **apply** checkout, so an
edit made through it is not in the repo and the next `nr` apply overwrites it.
Prefix every tracked-file path with `~/.local/share/dotfiles/worktree/`; check
with `git -C ~/.local/share/dotfiles/worktree status --short` before moving on.

The `config` alias (`.config/fish/conf.d/10-aliases.fish`) wraps every git
command with the right `--git-dir` and `--work-tree`. It resolves the git dir
by existence, so the same file is correct on every machine and during a move:

```fish
if test -d $HOME/.local/share/dotfiles/bare
    alias config='git --git-dir=$HOME/.local/share/dotfiles/bare --work-tree=$HOME'
else if test -d $HOME/.local/share/dotfiles
    alias config='git --git-dir=$HOME/.local/share/dotfiles/ --work-tree=$HOME'
else
    alias config='git --git-dir=$HOME/.config/dotfiles/ --work-tree=$HOME'
end
```

Everything works like normal git — `config status`, `config log`, `config push`,
`config checkout`. Only the alias changes. Note that `config add`/`config commit`
stage against **`$HOME`**: for edits, use plain git in the checkout (`git -C
$HOME/.local/share/dotfiles/worktree add …`). The two checkouts have separate
indexes (`bare/index` for the `$HOME` side, `bare/worktrees/worktree/index` for the
checkout), so spelling out `--git-dir=…/bare` for an edit stages the wrong side —
observed as "no changes added to commit" right after a successful `git add`.

**`config` is fish-only.** It does not exist in bash/zsh/sh or in Hermes'
`terminal` tool; there it errors with `config: command not found`, and a script
invoking it can silently no-op (as with `nr`). From any other shell use the full
invocation, always from (or with paths inside) the work tree so pathspecs
resolve:

```bash
cd ~
git --git-dir=$HOME/.local/share/dotfiles/bare --work-tree=$HOME status
```

| task | command |
|---|---|
| see tracked files | `config ls-files` |
| start tracking a file | `config add <path>` (no `-f`: respect `.gitignore`) |
| stop tracking, keep on disk | `config rm --cached <path>` |
| verify a push landed on every remote | `for r in main origin/main sophrosyne/main; do git --git-dir=$HOME/.local/share/dotfiles/bare rev-parse --short "$r"; done` — `rev-parse --short` takes exactly one revision, so passing all three exits 128 with `fatal: Needed a single revision` |
| apply `main` where `nr` builds it | `nr` does this itself before every build; by hand: `config checkout main -- :/` — no `cd`, since `:/` is anchored at the top of the work tree and a bare `.` is resolved against the cwd |

That last one is needed because a plain `git checkout main` only prints
"Already on 'main'" and changes nothing.

`nr` guards both trees before it builds (in ~30 ms), so most of the above is
automatic:

- **`$HOME` is behind `main`** → `nr` applies it and says
  `nr: applying <rev> to $HOME`. Nothing to do.
- **`$HOME` holds local edits** (tracked-file content that appears nowhere in
  `main`'s history) → `nr` refuses to apply, prints the paths, and builds what is
  there. That state is either a leftover hand-edit to look at or an `nr --update`
  retry's uncommitted bumps, which must survive; clearing it is
  `config checkout main -- :/`.
- **the worktree is dirty or behind** → commit the edits, or sync the tree after a
  bump was committed from `$HOME`: `git -C ~/.local/share/dotfiles/worktree
  reset --hard main`.
- **`nr` from a non-interactive shell detaches** into tmux session `nr-build` and
  returns immediately, so its exit code is the *launcher's*, not the build's:
  `exit=0` proves nothing. Poll `tmux has-session -t nr-build` (gone = finished)
  and read the result off the apply checkout (`git log -1 main`, the
  `~/DECISIONS.md` symlink target), or use `fish -i -c nr` when you need to wait
  for the status.
- **a change to `nr` itself is applied by the run *after* it** — `fish` sources
  `conf.d/` (where the `nr` function lives) before `nr` applies `main`, so the
  code that runs is the old one. Re-run to exercise the edit.

A third checkout, `live`, at `~/.local/share/dotfiles/live` was removed on
2026-10-19 because it had drifted to 69 staged files behind `main`, so an agent
editing it would have committed reverts. The 2026-10-31 layout recreates that
position deliberately, which is why `worktree/` is the only place edits belong
and why the two guards exist rather than a rule saying "no second checkout".

### Committing and pushing

The checkout is shared — another session may be working in the same worktree and
index — so a bare `git commit` sweeps its staged files into your commit under
your message. Observed 2026-11-19: a docs commit absorbed `flake.lock` and two
overlay bumps. Always scope it:

```bash
git commit -F msg -- <paths>
```

If their changes are already staged, `git reset -- <their paths>` first (the
working tree survives) and add them back afterwards. To stage part of a file —
one line of a shared `README.md` index — `git hash-object -w` plus
`git update-index --cacheinfo 100644,<blob>,<path>`.

A push is slower than it looks: `.config/git/hooks/pre-push` archives the commit
being pushed and runs `nix flake check --no-build --all-systems` on it — format,
deadnix, gitleaks, the machine evals — plus a per-machine `drvPath` eval, so it
takes **2–5 minutes**. A tool timeout kills the hook mid-flight and the push
simply does not happen, with nothing in the output saying so: give the call a
long timeout and confirm with `rev-parse` rather than an exit code. (The hook
documents `git push --no-verify`; a timeout is the usual reason to reach for it,
and the honest fix is a longer timeout.) The status variable differs by shell too
(fish `$pipestatus`, bash `${PIPESTATUS[0]}`), which is why the recipe above
reads the ref instead of trusting a pipeline.

Rehearse an unfamiliar git recipe — reflog, gc, a remote rewrite — in a
throwaway `/tmp` repo first: the dotfiles repo is live and shared, and a bad
step there is not undone by a retry.

### Shell
- `.zshrc` — minimal zsh entry point (sources nix, execs fish)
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
- `.config/git/hooks/pre-commit` — pre-commit hook (fish indent/syntax check, reject `.pyc` files). The bare repo's `core.hooksPath` points here.
- `.config/git/hooks/pre-push` — pre-push hook (runs `bin/docs-check`, `bin/tests/run`, the Nix checks, and direct host evals). Same hooksPath mechanism.
- `.config/git/hooks/post-receive` — post-receive hook (server-side only; on sophrosyne, checks out the work tree after a push to main).

### SSH
- `.config/ssh/config` — SSH client config (Secretive agent on macOS, ControlMaster for `*.ggr.com`/`*.local`, auto-tmux on remote connections, port forwarding)
- `.config/ssh/keys` — authorized SSH keys (content tracked in git)
- `.ssh/authorized_keys` — symlink to `~/.config/ssh/keys`, created by nix activation (not tracked in git)

### Nix
- `.config/nix/` — **full nix flake for all machines** (see `.config/nix/AGENTS.md` for detailed docs)
  - Flake for: laptop (accismus/darwin), server (sophrosyne/NixOS), workstation (metanoia/NixOS)
  - `nr` fish function wraps `nh` for rebuilds
- `.config/nix/agent-skills/` — canonical agent skills (`<name>/SKILL.md`), symlinked per skill into every harness by `modules/home/pi.nix`; see the `pi-harness` skill
- `.config/nix/pkgs/pi/` — pi's declarative config: `extensions/`, `prompts/`, `keybindings.json`, `decisions.md` (→ `~/DECISIONS.md`), `evals/`
- `.config/nix/pkgs/nix-what-changed/` — **`what-changed` tool** — Ported from fish to Python (v0.22.0).
  - Lives at `pkgs/nix-what-changed/` inside the dotfiles flake.
  - Also publishable as a standalone flake: `github:bonds/dotfiles?dir=.config/nix/pkgs/nix-what-changed`.
  - Shows LLM-summarized changelogs after `nr` via `what-changed <old-closure> <new-closure>`.
  - Model: `qwen2.5-7b` via llama.cpp on sophrosyne (`http://sophrosyne.taileafac.ts.net:8080`). Config at `~/.config/what-changed/config.toml`.
- Benchmark: `what-changed --benchmark [--models m1,m2]` compares speed, quality, bullet accuracy, and word merges. Run before switching default model.
  - Supports ollama + OpenAI-compatible backends. Caches results in `~/.cache/what-changed/`.
  - NixOS/darwin module: `programs.what-changed.enable`.
  - `nix flake check` runs the alejandra (format), deadnix, statix, and gitleaks (secrets) checks plus the `what-changed-test` pytest suite (166 tests), which mirrors the standalone sub-flake's own `pytest` check.
- `.config/nix/pkgs/swival/` — **`swival` coding agent** (version pinned in `sources.nix`; 1.9.8 at the time of writing) — CLI agent for local/small models (`swival.dev`), installed system-wide via `modules/packages/dev.nix`.
  - Vendored wheels, not nixpkgs python deps: `sources.nix` (generated) pins 132 wheels across `aarch64-darwin` + `x86_64-linux`, resolved from upstream's `uv.lock`; `default.nix` unzips them with pip into `$out/lib/swival` and wraps `python313`.
  - `update.sh` bumps it (from `nr --update`, next to `pkgs/pi`), regenerating **both** platforms from one host; `generate.py` does the pip resolution with constraints pinned to the lock. `dontStrip = true` is load-bearing — see `docs/learnings/2026-11-14-macos-strip-inflates-non-macho-files.md`.
  - A bad bump is **not** auto-reverted by `nr-pins` (the diff changes wheel URLs, not just version/hash); `git checkout HEAD -- .config/nix/pkgs/swival` and bump by hand.
  - **The key comes from agenix via `bin/swival`, not from its config.** `~/bin` precedes `/run/current-system/sw/bin`, so `bin/swival` shadows the package: it `cat`s `/run/agenix/swival-deepinfra` (bare key) into `OPENAI_API_KEY` and execs the real binary. swival's TOML has no `{file:...}`/`!command` indirection for `api_key`, so a key in `~/.config/swival/config.toml` would be plaintext on disk — keep it out; that dir is gitignored and unmanaged (onboarding must be able to rewrite it). Env rather than `--api-key` on purpose: a CLI flag would override another profile's provider key, whereas only `generic`/`google` read `OPENAI_API_KEY` and a profile `api_key` still wins over it.
  - **The only harness here with an OS-enforced sandbox**: `--sandbox nono` (network `full`/`provider-only`/`none`, rollback snapshots, domain allowlists, credential injection) against the default `builtin` app-layer path guards; plus `--files {none,some,all}`, `--commands {all,none,ask,whitelist}`, `--command-middleware` (JSON in/out, fail-open). It also does `--subagents`, A2A, MCP, metaskills, `--proactive-summaries`, `--model-routing` via a decision model, and reads `AGENTS.md` + `~/.agents/skills`.
- `.config/nix/pkgs/reel-summarize/` — **`reel-summarize` tool** (v0.2.0) — Local Instagram Reel summarizer (shared pipeline/CLI).
  - Pipeline: yt-dlp download → ffmpeg frames+audio → transcribe-cpp (whisper `whisper-small-Q5_K_M.gguf`) → per-frame vision OCR → LLM final summary.
  - Runtime deps: `yt-dlp`+`ffmpeg` via nix, llama.cpp OpenAI-compatible API (text `qwen2.5-7b` @ `:8080`, vision @ `:8081`), whisper via `transcribe-cpp` (`TRANSCRIBE_LIBRARY`).
  - CLI: `reel-summarize <url>` — concise prose summary to stdout. Nix-managed on accismus via home-manager: `programs.reel-summarize.enable`.
  - Config at `~/.config/reel-summarize/config.toml` (backend, host/vision_host, model, fps, max_frames, timeout). Backend defaults to `openai` (llama.cpp); `ollama`/`osaurus` also supported.
  - `nix flake check` runs format check, python syntax check, pytest suite.
  - **Source overrides (without nix rebuild):** `PYTHONPATH="/Users/scott/.config/nix/pkgs/reel-summarize:$PYTHONPATH" reel-summarize <url>` picks up uncommitted source changes.
- `.config/nix/pkgs/reel-summarize-mcp/` — **`reel-summarize-mcp` server** (v0.1.0) — MCP wrapper exposing the pipeline to the Osaurus agent.
  - Wraps `reel-summarize` (locally `callPackage`d, plus `transcribe-cpp`) with `mcp`/`httpx`/`starlette`/`uvicorn`; streamable HTTP at `/sse` (default port 8892), optional bearer token via `REEL_SUMMARIZE_MCP_TOKEN`.
  - Runs on **sophrosyne** as `systemd.services.reel-summarize-mcp` (see `hosts/sophrosyne/configuration.nix`), as user `llamacpp` with `StateDirectory=reel-summarize-mcp`. Binds `0.0.0.0` — reached from accismus over **Tailscale** (firewall opens 8892 on `tailscale0` only, not LAN/public).
  - Models: text `qwen2.5-7b` @ `127.0.0.1:8080`, vision **Qwen3-VL-2B** @ `127.0.0.1:8081` via `llamacpp-vision-server` (KV cache `q8_0`). IG cookies from agenix: `REEL_SUMMARIZE_COOKIES=/run/agenix/reel-ig-cookies`.
  - Full spec + remaining steps in `reel-summarize-mcp/SPEC.md`.
- `.config/nix/pkgs/photokit-export/` — **`photo-export` package + Swift CLI** (v0.2.5) — PhotoKit-native photo export, sole exporter for the nightly backup. Replaced osxphotos entirely (broken `--download-missing` AppleScript path since 2026-07-26; osxphotos overlay removed).
  - **How it works**: Swift against the system SDK (Xcode-only; Photos.framework isn't in nixpkgs), bundled in `.app` with `NSPhotoLibraryUsageDescription`, ad-hoc signed `com.ggr.photo-export`. Exports ALL assets (local + iCloud-only) via `PHImageManager.requestImageDataAndOrientation` + writes a basic XMP sidecar (description + dates) — no AppleScript, no osxphotos.
  - **Config is source of truth**: `~/Library/Application Support/photo-export/config.toml` (dest, limit, manifest) — `open --args` doesn't reliably forward args to LaunchServices-registered apps. Args (when they arrive) override config. Home-manager `programs.photo-export.enable` writes the config.
  - **Safety guard**: refuses to export when dest is the SMB mount path but not actually mounted (prevents silent local writes — this dumped 139GB once). Logic in `photoexport_core.swift`, unit-tested.
  - **Robustness:** SMB mount via NetFS, mount probe, atomic `.part`+rename writes, 3× retry, resumable manifest `~/.cache/photo-export-manifest.txt`, `yyyy/mm` dirs.
  - **First-run / grant-time:** one-time "Allow" click for Photos access (see `FIRST-RUN.md`). Must launch via `open` (direct exec = denied). Binary byte change (Swift / nix rebuild) re-grants — click again.
  - **Transport is SFTP** (primary; SMB/netFS is the legacy fallback):
    `photo-export` streams each original in-memory over SSH/SFTP as
    `photo-backup` (owner of `/dragon/media/photos`) using
    `~/.ssh/id_photo_rsync` (deployed to `/home/photo-backup/.ssh/authorized_keys`
    with `command=sftp-server -d /dragon/media/photos`). No local temp copies
    (no SSD wear), works over LAN or tailnet. `~/bin/photos-backup` is the nightly
    wrapper (launches the app; the SFTP transport needs no mount).
  - **Tests:** pure logic in `photoexport_core.swift` (single source of truth) + 39 unit tests in `test_core.swift`; wired into `nix flake check` as `photo-export-test` (runs in sandbox via Xcode toolchain). Run manually: copy `test_core.swift` → `main.swift`, `swiftc photoexport_core.swift main.swift`. End-to-end smoke test planned but not implemented: `INTEGRATION_TEST_PLAN.md`.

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
Cross-platform utility scripts, organized by OS:
- `bin/` root — general utilities: `bench`, `def`, `hm-links`, `mylocation`, `rainbow`, `rdemo`, `repo2txt`, `sort_photos`, `wifi_qrcode`, `wol`, `youtube`
- `bin/tests/run` — run every shell/plugin/hook test suite against this tree (also runs in pre-push and CI)
- `bin/mem` — memory CLI launcher; the implementation is the `bin/lib/mem/` package (`cli`, `core`, `archive`, `archive_db`, `semantic`, `recall`, `graph`, `doctor`, …)
  - `hm-links` — audit/repair home-manager's symlinks in `$HOME`; see the nix
    AGENTS.md gotcha. `hm-links` audits, `--fix` repairs, `--scan` also finds
    orphans the current generation no longer manages.
- `bin/darwin/` — macOS-specific: `create_devbox_app_aliases`, `macos-defaults` (system preference toggles)
- `bin/linux/` — Linux-specific: `idletime`, `maximize_across_multiple_monitors`, `vu1server`, `wear`
- `bin/openbsd/` — OpenBSD-specific: `packages`, `wipe`
- Haskell/Idris source: `rainbow.hs`, `rainbow.idr`

### Untracked scripts
Useful scripts that live in `~/bin/` but are symlinked or copied from elsewhere (not tracked in git):
- `kbdswitch` — macOS keyboard layout switcher (compiled Swift binary from `~/Documents/undated/repos/macos-cli-kbdswitch/`)
- `pnpm` — symlink to `node_modules/pnpm/bin/pnpm.cjs`
- `npx-wrapper.sh` — adds Nix profile paths to PATH before running npx
