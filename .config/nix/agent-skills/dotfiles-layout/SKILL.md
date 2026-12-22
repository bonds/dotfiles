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
  `exit=0` proves nothing. Use `nr --wait` to wait for the session and return the
  build's status; the worker writes `~/.cache/nr/last.rc` on every exit path
  (and a per-run result file so a joined wait cannot return an earlier run's
  status), so a plain detach leaves the result there once the session ends.
  `fish -i -c nr` also waits and runs in the foreground.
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
being pushed and runs `bin/check` on it — docs-check, fish/shell lint, the test
suites, ruff, `nix flake check` (which builds every check for this system,
including the two pytest suites) and the per-machine `drvPath` evals — so it
takes a few minutes. A diff that does not touch `.config/nix/` runs
`bin/check --skip-nix` instead and skips ruff and the Nix checks (docs, lint and
tests still run). **Prefer `bin/push-both`**: it archives HEAD, runs `bin/check`
once on that tree, pushes both remotes with `--no-verify`, and verifies both
refs with `rev-parse`, instead of paying for the full check twice. A tool timeout
kills the hook mid-flight and the push simply does not happen, with nothing in
the output saying so: give the call a long timeout and confirm with `rev-parse`
rather than an exit code. (The hook documents `git push --no-verify`; a timeout
is the usual reason to reach for it, and the honest fix is a longer timeout.) The
status variable differs by shell too (fish `$pipestatus`, bash
`${PIPESTATUS[0]}`), which is why the recipe above reads the ref instead of
trusting a pipeline.

Rehearse an unfamiliar git recipe — reflog, gc, a remote rewrite — in a
throwaway `/tmp` repo first: the dotfiles repo is live and shared, and a bad
step there is not undone by a retry.

## References

- [Config inventory](references/inventory.md) — shell, terminal, editor, git, ssh, secrets, display, agent harness and `bin/` scripts.
- [Nix packages and tools](references/nix-packages.md) — what lives in `.config/nix/pkgs/` and how each tool is packaged.
