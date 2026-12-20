# AGENTS.md

> **Also see:** `.config/nix/AGENTS.md` for nix-flake specifics — rebuild
> commands, flake structure, per-machine gotchas — and `~/DECISIONS.md` for the
> *why* behind choices that look odd; read it before proposing to change one.

Personal dotfiles: one repo shared by accismus, sophrosyne and metanoia. On
accismus the git dir is `~/.local/share/dotfiles/bare`, edits are made in the
`~/.local/share/dotfiles/worktree` checkout, and `$HOME` is the apply checkout
`nr` builds; sophrosyne keeps a flat bare repo with work tree `$HOME`;
metanoia's is `~/.config/dotfiles`. Layout, alias mechanics and apply recipes:
the `dotfiles-layout` skill.

## Skills

Canonical skills: `.config/nix/agent-skills/<name>/SKILL.md`, symlinked into
every harness by `modules/home/pi.nix`; a new directory appears on the next
`nr`. **Load the skill named for the task before you debug it** — the
description is the routing signal, and skipping one that already documents the
trap costs the whole arc. Harnesses without skill support can read `SKILL.md`
directly. Detail belongs in skills, not here.

## Repos and credentials

- Two `gh` tokens, neither stored here (this repo is public): a fine-grained PAT
  in the `gh` keyring for Scott's repos, and a classic `public_repo` token in the
  macOS Keychain behind the `gh-public` wrapper for third-party repos. Setup and
  rotation: `gh-credentials` skill.
- Osaurus: `~/src/bonds/osaurus`, feature branches off `main`, pushed to
  `origin` for PRs. Its own `AGENTS.md` has the proof rules; the Xcode/Swift
  build reality is in `osaurus-build`.
- pi's config is declarative in `.config/nix/pkgs/pi/` and symlinked read-only
  into `~/.config/pi/` (only `settings.json` is merged, at activation), so edit
  the repo and `nr` — `pi install` and `pi mcp add` cannot persist. Inventory,
  costs, OMP: `pi-harness` skill.

## Compounding

Agent conduct goes to the inbox (`mem inbox add`, drained by `mem distill`);
domain knowledge goes to `<repo>/docs/learnings/` — one entry per lesson with
Symptom, Cause and Fix (`mem learn <slug> --title … --symptom … --cause …
--fix …`). The rung ladder
(AGENTS.md -> skill -> hook -> automation), `mem recall` across every harness,
and the rest of the shared store are in the `memory` skill.

**AGENTS.md must not grow: every addition is paid for by moving a paragraph into
a skill in the same edit.** `mem doctor` reports the always-loaded budget.

## Conventions

- **Shell commands must be fish-compatible** (fish is the interactive shell):
  `and` not `&&`, `(cmd)` not `$(cmd)`, `set -x` not `export`. **The reverse
  holds for an agent's tool shell:** `bash` runs it, so fish idioms exit 127 —
  write tool commands in bash and shell scripts in fish. Fish gotchas and the
  shell inventory: `dotfiles-layout`.
- **Nix work** — `flake.lock`, version bumps, releasing, packaging — reads
  `.config/nix/AGENTS.md`, which loads automatically in that tree.
- **Remote deploys, rebuild verification and sophrosyne's shell:** the
  `machines-and-services` skill.
- **Prefer `rg`/`fd` over `grep`/`find`.** Never print a large document into the
  transcript: output caps at 256 KiB and a truncated JSON parse fails at
  `char 262144` — select fields (`jq`) or write to a file.
- Before committing, run a code review with the harness's code-review skill and
  ask the user how to proceed.
- After each batch, commit and push both remotes (`config push origin && config
  push sophrosyne`). Never force-push; on divergent history pull or merge first.
- **Rebuilds are agents'; pushes need Scott's TouchID.** Run `nr` yourself,
  including the switch; Osaurus cannot (its sandbox blocks it) and must ask.
  `Permission denied (publickey)`, `Connection closed by … port 22` and a 403
  are an unanswered approval prompt — a hand-off, not a retry loop; once Scott
  is back, `ssh-add -l` plus **one** retry separates an empty agent from an
  unanswered prompt. See
  `docs/learnings/2026-10-19-secretive-touchid-closes-the-connection.md`.
- **Never pipe a state-changing command to `tail`/`rg`/`sed`** — the pipeline
  reports the last command's status, so `git push … | tail` exits 0 after a
  failure. Verify with `rev-parse` (one ref per call) or `pipefail` /
  `$pipestatus[1]`. See `docs/learnings/2026-10-19-pipe-masks-exit-code.md`.
- **Write multi-line code to a file, not inline** — `python3 -c`, SQL in a shell
  string and nested heredocs fail on an empty or misquoted variable. Assert a
  value is non-empty before it lands in generated code.
- **Tool calls:** paths absolute — a relative one resolves against the session
  cwd, not the directory you `cd` into; `~/tmp` is a scratch dir, not a repo;
  `edit` needs a unique `oldText` that differs from `newText`.

## Where tracked files are edited

**Edit tracked files in `~/.local/share/dotfiles/worktree/` with plain git,
never in `$HOME`** — a local edit in the apply checkout makes `nr` refuse to
apply. Edit → commit → push both remotes → `nr`, which applies `main` into
`$HOME` itself before building. `config` stages against `$HOME`, so it is for
applying and repo-level queries, not edits; recipes and `nr`'s guards:
`dotfiles-layout` skill.
