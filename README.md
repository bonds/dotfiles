# bonds/dotfiles

Personal dotfiles for three machines, plus the Nix flake that declares all of
them.

| machine | system | role |
|---|---|---|
| **accismus** | macOS (nix-darwin) | laptop |
| **sophrosyne** | NixOS | server |
| **metanoia** | NixOS | workstation |

**This repo is public.** Only encrypted secrets are tracked — age/agenix for
service credentials, [passage](https://github.com/FiloSottile/passage) for the
rest. `DECISIONS.md` records that and the other trade-offs that look odd until
you know why.

## Layout

| path | what |
|---|---|
| `.config/nix/` | the flake: hosts, modules, packages, agent skills |
| `.config/fish/` | shell config; `conf.d/` is split by concern |
| `.config/{helix,git,ssh,starship,alacritty,atuin,passage}/` | tracked config, used in place |
| `bin/` | cross-platform scripts (`photos-backup`, `hm-links`, `wol`, …) |
| `docs/learnings/` | platform traps, as symptom / cause / fix |
| `AGENTS.md` | how agents should work here |
| `DECISIONS.md` | why the deliberate oddities are deliberate (generated at `$HOME` from `.config/nix/pkgs/pi/decisions.md`) |

Config that home-manager *generates* (`tmux`, `ghostty`, `halloy`,
`what-changed`, `reel-summarize`, `direnv`) is a symlink into
`/nix/store`. Edit the module in `.config/nix/modules/home/`, not the file that
appears in `$HOME` — `readlink -f` tells you which you are looking at.

## Managing the dotfiles

A **bare repo** at `~/.local/share/dotfiles/bare`, checked out twice
(restructured 2026-10-31 — before that the git dir sat directly in
`~/.local/share/dotfiles` and `$HOME` alone was the work tree):

| checkout | role |
|---|---|
| `$HOME` | **apply target** — what `nr` builds; `nr` brings it to `main` itself before building |
| `~/.local/share/dotfiles/worktree` | **edit target** — make every edit here |

No `.git` directory clutters `$HOME` and tools that walk up looking for a
repository do not trip over one. Untracked files are hidden
(`status.showUntrackedFiles=no`), which keeps `git status` readable — it is
**not** a guard against `git add -A`, which would stage the whole of `$HOME` (the
nested `~/.local/share/dotfiles/` is excluded by `.gitignore`, everything else is
not). Stage explicit paths. `-uall` shows untracked files when you need them.

Edit in the checkout with plain git — it is a worktree of the same repo, so git
resolves everything itself. `config` is the alias for the **apply** side
(`--work-tree=$HOME`) and for repo-level queries:

```fish
# edit in the checkout, then just run nr — it applies main to $HOME for you
cd $HOME/.local/share/dotfiles/worktree
git add .config/fish; git commit -m "…"
git push origin main; and git push sophrosyne main

nr
```

(`nr` applies the committed tree into `$HOME` before building. The manual form,
if ever needed, is `config read-tree -u --reset main`: it makes the checkout
*equal* main, whereas `checkout main -- :/` only writes the paths main still
has — a path main deleted would stay on disk and in the index. Untracked files
survive either way; `read-tree -u --reset` also discards local edits to tracked
files, which is what the guard already proved it may do.)

Outside fish there is no alias — spell it out, from `$HOME` so pathspecs resolve:

```bash
cd ~ && git --git-dir=$HOME/.local/share/dotfiles/bare --work-tree=$HOME status
```

Two remotes: `origin` (GitHub) and `sophrosyne` (a bare repo on the server whose
`post-receive` hook checks out the work tree). Never force-push: on sophrosyne
that hook would destroy uncommitted work with no recovery.

## Bootstrap

Reconstructing a machine's checkout from GitHub (the bare repo and its config
are not stored anywhere else). Nix must already be installed; on a brand-new
NixOS or nix-darwin host the first activation still uses
`nixos-rebuild switch --flake ~/.config/nix#<host>` or
`nix run nix-darwin -- switch --flake ~/.config/nix#accismus`, because `nr`
wraps `nh` from the profile.

**accismus (nested bare repo + edit worktree):**

```bash
git clone --bare git@github.com:bonds/dotfiles.git ~/.local/share/dotfiles/bare
GD="$HOME/.local/share/dotfiles/bare"
git --git-dir="$GD" config core.hooksPath "$HOME/.config/git/hooks"
git --git-dir="$GD" config status.showUntrackedFiles no
git --git-dir="$GD" remote add sophrosyne scott@home.ggr.com:~/.local/share/dotfiles
git --git-dir="$GD" worktree add "$HOME/.local/share/dotfiles/worktree" main
git --git-dir="$GD" --work-tree="$HOME" checkout main -- :/
```

Then `nr` (or `nr --wait` from a script) builds and switches. The hooks
(`pre-commit`, `pre-push`) live in the tracked `.config/git/hooks/`, so they
arrive with the checkout.

**sophrosyne (flat bare repo with `post-receive` checkout):**

```bash
git clone --bare git@github.com:bonds/dotfiles.git ~/.local/share/dotfiles
git --git-dir="$HOME/.local/share/dotfiles" config core.hooksPath "$HOME/.config/git/hooks"
git --git-dir="$HOME/.local/share/dotfiles" config status.showUntrackedFiles no
git --git-dir="$HOME/.local/share/dotfiles" --work-tree="$HOME" checkout -f main
```

The checkout brings `.config/git/hooks/post-receive`, which checks out `main`
into `$HOME` on every push from accismus.

**metanoia (flat bare repo at `~/.config/dotfiles`):**

```bash
git clone --bare git@github.com:bonds/dotfiles.git ~/.config/dotfiles
git --git-dir="$HOME/.config/dotfiles" config core.hooksPath "$HOME/.config/git/hooks"
git --git-dir="$HOME/.config/dotfiles" config status.showUntrackedFiles no
git --git-dir="$HOME/.config/dotfiles" --work-tree="$HOME" checkout -f main
```

Then the first activation on a fresh metanoia host is
`nixos-rebuild switch --flake ~/.config/nix#metanoia`; after that `nr` takes
over.

### Restore by hand

The repo tracks only encrypted secrets. After the checkout, restore the local
identities and credentials that are deliberately not in git:

- **SSH / Secretive:** create or restore the Secretive Secure Enclave key(s)
  used for GitHub and sophrosyne; `~/.ssh/config` is tracked at
  `.config/ssh/config`, while `~/.local/ssh/known_hosts` is local state.
- **passage:** the store and identities under `.config/passage/` are tracked,
  but the YubiKey(s) named in `.config/passage/identities` are hardware: plug
  one in to decrypt entries. `PASSAGE_DIR` and `PASSAGE_IDENTITIES_FILE` are set
  in `.config/fish/conf.d/00-paths.fish`.
- **GitHub credentials:** sign in with the fine-grained PAT via
  `gh auth login`; store the classic `public_repo` token in the macOS Keychain
  (`security add-generic-password -U -s gh-public-token -a bonds -w …`) — see
  the `gh-credentials` skill.
- **agenix:** `/etc/age/identity` is generated on first activation from the
  host's ed25519 SSH host key (`hosts/accismus/configuration.nix`,
  `hosts/sophrosyne/configuration.nix`). Existing `secrets/*.age` files need
  either that key restored or a rekey with `agenix`; plaintext then mounts under
  `/run/agenix/`.
- **sophrosyne host-local state:** `/etc/ssh/authorized_keys.d/scott` is written
  by activation, but host-local credentials such as the DST cluster token
  (`/var/lib/dst-server/cluster_token.txt`) and the Samba `photo-backup`
  password are not in the repo — see the `machines-and-services` skill.

## The flake

```fish
nr                  # build and switch this machine
nr --wait           # non-interactive: wait for the tmux build, return its status
nh darwin build     # build-verify only, without activating
```

`nr` is a fish function (`functions/nr.fish`, autoloaded), like `config` — it does not
exist in bash. `nh` is the nix helper it wraps; `nh darwin build` is the
build-without-activating form for iterating. Who may run the switch is policy,
owned by `AGENTS.md`: agents run `nr` themselves; Osaurus asks Scott.
Non-interactive runs detach into tmux session `nr-build` and record their exit
status in `~/.cache/nr/last.rc`; `nr --wait` waits for the session and returns
that status, using a per-run result file so a joined wait cannot return an
earlier run's status.

`nix flake check` runs six checks:

| check | what |
|---|---|
| `format-check` | alejandra |
| `deadnix-check` | unused bindings |
| `statix-check` | nix lint |
| `secrets-check` | gitleaks over the tree |
| `what-changed-test` | 166 tests |
| `reel-summarize-test` | 70 tests |

`bin/check` is the single gate for a commit tree: `bin/docs-check`, fish
syntax/format and shellcheck lint, `bin/tests/run` (the shell, plugin and hook
suites), `ruff check` on `bin/mem` and `bin/lib/mem` (all pinned in the flake
devShell), `nix flake check`
(which builds every check for this system, including the two pytest suites),
and direct evals of the three host configs. `.config/git/hooks/pre-push`
archives the commit being pushed and runs it on that tree; a diff that does not
touch `.config/nix/` runs `bin/check --skip-nix` (docs-check, fish/shell lint
and tests still run; ruff and the Nix checks do not). CI runs the same
`bin/check` on macOS and builds the NixOS toplevels on Linux (`main` and
`workflow_dispatch` only).

`bin/docs-check` fails when these docs disagree with the tree — Layout-table
paths, the skills table, and the counts and check names quoted here. Run it
after editing docs; `--fix` regenerates the marked blocks and counts.

## Agent harness

`.config/nix/pkgs/pi/` declares the [pi](https://github.com/earendil-works/pi)
coding agent: 19 extensions (permission gate, protected paths, git checkpoint,
cost reporting, learnings capture, session recall, plan mode), 5 prompt
templates (`/review`, `/ship`, `/nr`, `/learn`, `/distill`), and 19 routing evals that make context edits measurable. It is symlinked read-only into
`~/.config/pi/` at activation, so `pi install` and `pi mcp add` cannot persist —
edit the repo and rebuild.

Skills live once, in `.config/nix/agent-skills/`, and every harness links to
them. This table is generated by `bin/docs-check --fix` from each skill's
description:

<!-- docs-check:skills -->
| skill | use it when |
|---|---|
| `code-review` | Use when the user asks for a review, says check this before I commit, before committing any batch of edits, or when checking a branch, staged diff or PR for problems. |
| `darwin-launchd-agents` | Use when a macOS launchd agent won't start or reload. |
| `dotfiles-layout` | Use when locating an existing config, answering where is X configured or what is in ~/.config, deciding where a new tracked file belongs, editing or applying a tracked file, or untracking a file. |
| `gh-credentials` | Use when filing issues or PRs on someone else's repo, when creating a release (needs Contents: write), or when gh or a push fails with missing scopes, 403, or Permission denied. |
| `harness-cost-accounting` | Use when a harness's reported spend looks wrong, when adding billed-vs-list pricing to a harness, or when you need to find which file computes cost. |
| `machines-and-services` | Use for anything involving those machines, their disks, backups, doas or sudo prompts, or long-running services. |
| `memory` | Use before re-deriving something you may have done before, when something surprised you, a tool failed, the user corrected you or stated a rule, when asked to distill the inbox, or when deciding where a lesson belongs. |
| `nix-packaging` | Use when adding or updating a prebuilt app or CLI package, debugging a packaged app that won't launch, or touching overlay verify scripts. |
| `nix-updates` | Use when a dependency bump fails to build, a pin was added or expired, an overlay release builds but the app is broken, or you are touching nr-pins, flake-pins.json or modules/overlays/*/verify-*.sh. |
| `nixos-channel-upgrade` | Use when upgrading a flake's NixOS release channel. |
| `nixpkgs-channel-upgrade` | Use when bumping every host to a new release channel. |
| `osaurus-build` | Use when working in ~/src/bonds/osaurus, when xcodebuild or swift test fails or hangs, or when a Swift type-checker error needs bisecting. |
| `pi-harness` | Use when editing pi config, adding an extension, skill or prompt, debugging a missing tool or wrong cost, or asking how pi learns from past sessions. |
<!-- /docs-check -->

## Packages

| package | what |
|---|---|
| `nix-what-changed` | LLM-summarized changelogs after a rebuild — see below |
| `reel-summarize` | transcribe + summarize Reels and YouTube with local models |
| `photokit-export` | Swift PhotoKit exporter feeding the photos pipeline |
| `ghosttile`, `raven`, `raven-desktop` | macOS window manager and desktop apps |
| `laya`, `transcribe-cpp` | local inference helpers |
| `bedrock-server`, `dst-server` | game servers for sophrosyne |
| `rsync-tmbackup` | rsync-based Time Machine style snapshots |
| `mcp-fetch`, `mcp-searxng-search`, `reel-summarize-mcp` | MCP servers |

## what-changed

`what-changed` diffs two nix system closures, finds which packages changed,
fetches their changelogs, and summarizes each using a local LLM (llama.cpp's
OpenAI-compatible API by default; ollama is also supported).

Run it manually after a rebuild:

```fish
sudo nixos-rebuild switch          # or: darwin-rebuild switch
what-changed -1                     # compare current vs 1 generation ago
```

Or with explicit store paths:

```fish
what-changed /nix/store/xxx-darwin-system-26.05 /nix/store/yyy-darwin-system-26.11
```

Other usage:

```fish
what-changed -1                      # current vs 1 generation ago
what-changed -1 -50                  # 1 gen ago vs 50 gens ago
what-changed 2026-05-01              # current vs gen after May 1
what-changed 2026-01-01 2025-06-01  # gen after Jan 1 vs gen after Jun 1
what-changed /nix/store/xxx /nix/store/yyy  # explicit store paths
what-changed --benchmark             # test model performance
what-changed --brief                 # compact output, no bullets
what-changed --json                  # machine-readable output
```

### Features

- **Smart changelog discovery** — checks `meta.changelog`, GitHub releases, changelog files, known wiki pages, and GitHub API
- **LLM summarization** — uses `qwen2.5-7b` via a llama.cpp OpenAI-compatible API by default (configurable: `ollama` is also supported)
- **Caching** — metadata, changelogs, and LLM summaries are cached so repeat runs are instant
- **Output formats** — rich terminal output, `--json`, `--brief`
- **Config file** — `~/.config/what-changed/config.toml`
- **Test suite** — 166 tests, run via `nix flake check`

### Installing in your Nix config

Add as a flake input:

```nix
{
  inputs.what-changed.url = "github:bonds/dotfiles?dir=.config/nix/pkgs/nix-what-changed";
}
```

Use the package:

```nix
{ inputs, pkgs, ... }: {
  environment.systemPackages = [ inputs.what-changed.packages.${system}.default ];
}
```

Or use the module (adds the package plus optional config):

```nix
{ inputs, ... }: {
  imports = [ inputs.what-changed.nixosModules.default ];
  programs.what-changed.enable = true;
  programs.what-changed.settings = {
    model = "qwen2.5-7b";
    timeout = 180;
  };
}
```

### Requirements

- A local LLM server. The default config targets a [llama.cpp](https://github.com/ggml-org/llama.cpp) server exposing the OpenAI-compatible API on port 8080 (e.g. `llama-server --port 8080 --model qwen2.5-7b.gguf`). [ollama](https://ollama.com) is also supported: set `backend = "ollama"` and `host = "http://localhost:11434"`.
- Nix (obviously)
- Python 3.10+ (included via nix package)

### Configuration

```toml
# ~/.config/what-changed/config.toml
model = "qwen2.5-7b"
timeout = 180
prompt_style = "curate"    # curate (default), strict, concise, no-hallucinate, numbered
backend = "openai"         # "openai" for llama.cpp / OpenAI-compatible APIs, or "ollama"
host = "http://localhost:8080"
max_bullets = 5
```

## License

CC0 1.0 Universal — see [LICENSE](LICENSE).
