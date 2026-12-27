# Decisions

Settled choices and the reasoning behind them. `AGENTS.md` says *what* to do;
this file says *why*, so the question does not get re-litigated every time an
agent notices the setup is unusual.

Rules: one entry per decision, dated, with the alternative that was rejected.
Add an entry when a decision is made; do not edit history to match a later
mood — supersede it with a new entry and a pointer. Agents: read this before
proposing a change to something that looks odd. If a decision is reversed,
reversing it is a new entry here, not a silent edit.

## Dotfiles

**Bare repo at `~/.local/share/dotfiles` with `--work-tree=$HOME`** (2026-10-11,
moved from `~/.config/dotfiles`). Rejected: a normal `~/.git`, because a `.git`
directory in `$HOME` confuses tools that walk up looking for a repository.
Untracked files are hidden (`status.showUntrackedFiles=no`) so `git add` can
never accidentally stage the whole home directory.

**Nested: git dir `~/.local/share/dotfiles/bare`, checkout
`~/.local/share/dotfiles/worktree`, `$HOME` no longer a work tree**
(2026-10-31, supersedes the entry above for accismus). Rejected: leaving the
git dir loose in `~/.local/share/dotfiles` and $HOME as the work tree — it made
every tracked file a potential `$HOME` edit and left no place to check out the
repo without disturbing `$HOME`. Cost, accepted deliberately: nothing refreshes
`$HOME` from the checkout any more, and `nr` still builds `$HOME/.config/nix`,
so that path has to be symlinked to (or kept identical with) the checkout or a
rebuild silently uses a frozen copy. A second, subtler cost: the checkout now
sits *inside* a git repo, so a path-flake built from it is a git flake — nix
uses the committed tree and ignores uncommitted edits, where the old plain
`$HOME/.config/nix` directory did not. Commit before rebuilding.

**Two checkouts: `$HOME` applies, `worktree/` edits** (2026-10-31, corrects the
entry above). `$HOME` is a checkout of `main` that `nr` builds; every edit goes to
a linked worktree at `~/.local/share/dotfiles/worktree`. `nr` applies the
committed tree into `$HOME` itself before building — Scott asked for `nr` alone to
be the workflow — and refuses to apply while `$HOME` holds tracked-file content
that appears nowhere in `main`'s history (an `nr --update` retry's uncommitted
bumps, or a leftover hand-edit); it names those paths and builds what is there
instead of clobbering them. The hand-typed apply is `config checkout main -- :/`
(`:/` is anchored at the top of the work tree, so it does not depend on the
caller's cwd, unlike a bare `.`). Rejected: symlinking `~/.config/nix` into the
checkout, or pointing `nr` at the checkout — both make the live config a git flake
read from the committed tree, and both put the config that is *built* in the tree
that is *edited*; the two jobs want different trees. Consequences, accepted and
guarded: the trees can drift, so every `nr` run warns when the apply side is
behind `main` or edited in place, and when the edit side is behind `main` or
dirty; and `nr --update` stages and commits in **`$HOME`** — the tree the update
scripts wrote and `nh` just verified, so a commit can only ever contain what was
built — which leaves the edit checkout behind `main` until it is synced
(`git -C …/worktree reset --hard main`, printed by the guard). Found while
verifying: the nested repo is no longer the git dir, so `git add -A` from `$HOME`
would stage the whole repo into itself (~474k files); `.gitignore` now excludes
`.local/share/dotfiles/`.

**`config` is a fish-only alias.** It resolves the git dir by existence, so the
same file is correct on every machine and during a move. Rejected: a `bin/`
script on `PATH`, because it would shadow real `git` mistakes less visibly and
agents would have to discover it. Cost: every non-fish caller (Hermes, bash,
scripts) must spell out `git --git-dir=... --work-tree=...`.

**Never force-push.** The sophrosyne bare repo has a `post-receive` hook that
force-checks-out the work tree, so a force-push there destroys uncommitted work
with no recovery. Divergence is reconciled by pulling, not by overwriting.

**`flake.lock` is owned by whoever last updated it.** If sophrosyne updates its
lock and accismus pushes afterwards, accismus wins. Accepted, not a bug.

## Secrets

**Age/agenix and passage, never plaintext in the repo.** The dotfiles repo is
public. Hence: `protected-paths.ts` blocks writes to `secrets/`, `~/.ssh`,
`/run/agenix`, `~/.config/passage`; the pi API key is a `!command` in
`models.json` that reads `/run/agenix/hermes-deepinfra` at request time; SSH
agent is Secretive (TouchID + secure enclave) rather than an on-disk key.

**The passage YubiKeys keep `Touch policy: Never` on purpose.** The guarded
secret is low security by design — both keys are enrolled as "Scott's low
security secrets" — so possession of the key *is* the security boundary, and a
physical touch on every decrypt buys nothing worth the friction. Accepted
consequence: the wrapped identities for both passage keys have been in this
public repo since 2024, so anyone holding either YubiKey can decrypt
`NIX_CONFIG.age` with no PIN and no touch. That is the intended trade, not a
gap to close. It does **not** extend to agenix: those secrets are encrypted to a
third YubiKey (`age1yubikey1qwh2pyyk…`) whose identity is in neither the repo
nor on disk. Rejected: re-enrolling with `--touch-policy cached`, which would
protect a deliberately low-value secret at the cost of a prompt on every read.

**Two GitHub tokens, deliberately separate.** Fine-grained PAT in the `gh`
keyring for Scott's repos; classic `public_repo` token in the Keychain behind
the `gh-public` wrapper for third-party public repos. Rejected: one broad token,
because a token that can push to Scott's repos should not be the one used to
open an issue on someone else's.

## pi

**Config is declarative in `.config/nix/pkgs/pi/`, symlinked read-only.** The
cost: `pi install` and `pi mcp add` cannot persist, so every change is an edit
plus `nr`. Accepted, because the alternative is config that exists only on one
machine and cannot be reviewed in git. `settings.json` is the exception — pi
writes it at runtime, so it is merged with `jq` at activation.

**Deep Infra over a first-party provider.** ~$0.20/$0.60 per million tokens
with a 1M context, versus an order of magnitude more elsewhere. Cost: no pi.dev
catalog entry, so prices live in `models.json` and `reported-cost.ts` overrides
pi's list-price math with Deep Infra's own `usage.estimated_cost` (the model
carries a discount, so list price overstates the bill ~2x).

**Prices in the pi UI are billed, never list.** A list price beside the billed
one is space that does not change the decision, and on the discounted models it
is wrong by 2x. So `model-prices.ts` derives the numbers from `cost` × the
discount — published at session start, then measured from each request — and the
`/prices` picker's three columns are in/out/cache, the rates that actually
differ between models. Nothing is shown until a multiplier is known, rather than
passing list off as billed.

**Skills live in `.config/nix/agent-skills/`, one symlink per skill per
harness.** Rejected: one symlink for the whole directory, because each harness
must be able to keep its own skills. `~/.agents/skills` is the only pi path —
linking `~/.config/pi/skills` as well makes every skill collide at startup.

**`enabledModels: ["deepinfra/**"]`.** `**`, not `*`: model IDs contain a slash
and the glob does not cross it, so `deepinfra/*` matches nothing and `ctrl+p`
becomes a no-op.

**`defaultTools: ["+codemode"]`.** Calling tools from one script beats one
round-trip per tool call; the alternative (default tools only) costs latency
and tokens on every multi-step task.

**`billion-context` (bili) is not installed — measured, then declined.**
(2026-11-21) It is the most-downloaded pi package, and the part I doubted does
work: it hooks `before_provider_request`/`after_provider_response` and spawns a
local proxy on :8787, yet Deep Infra's `usage.estimated_cost` still reaches
`reported-cost.ts` unchanged (billed rate 0.098/M, i.e. 0.49 × list, identical
with and without it) and the prefix stays cacheable. Rejected because the
accounting gap runs the wrong way: its compression calls happen **inside the
proxy**, so pi never sees their usage — the footer would undercount real spend
while `/acp` held the true number, the opposite of what `reported-cost.ts`
exists to guarantee. Also: ~7.4k tokens of fixed prefix per request (its three
`acp_delegate` tools plus an ACP system section), `autoUpdate: true` by
default so it rewrites its own files at runtime, and it seeds
`~/.config/billion-context/` and `~/.local/share/billion-context/sessions/`
outside the repo. Revisit when a long session's compression visibly pays for
that prefix **and** the proxy can report its own spend into pi's usage stream;
the measurement recipe is in `docs/learnings/2026-11-21-verifying-billed-cost-through-a-proxy.md`.

**Context is compacted at a stopping point, not at a threshold.** (2026-11-21;
re-enabled 2026-12-17 after a one-day disable)
`auto-compact.ts` compacts from `agent_settled` — fires only when a run is
fully settled, no retry or queued continuation pending — once the context
passes `max(100k, 10% of window)` (100k on the 1M models). Rejected: setting
`compaction.modelOverrides[…].reserveTokens` to reach 100k, because pi's
threshold check runs *mid-task*, after a tool batch and before the next
assistant response, so a long agentic run would get summarised underneath
itself. The built-in threshold stays at its default (~1.03M here) as a
last-resort net, and `/compact` is unchanged.

The 2026-12-16 disable assumed the rebuild miss outweighed the context saved.
A 30-day audit of both harnesses (pi 3,821 turns / $3.22; OMP 7,257 turns /
$7.22) showed the opposite: pi compaction overhead $0.28 (16 summaries $0.24 +
rebuild misses $0.04) vs $0.65 cache-read saving (net +$0.36); OMP snapcompact
is free locally ($0.09 rebuild misses vs $12.43 saved). Threshold simulation
puts the minimum at ~75–100k for both; disabling raised modeled cost by ~$0.20
(pi) and ~$5.90 (OMP, driven by 3,000-turn sessions). OMP re-enabled at
`thresholdPercent = 10`.

## Nix

**The DaisyDisk overlay is gone; the opencode overlay stays.**
(2026-12-03) The 26.11 bump set off both binary overlays' self-expiry warnings.
I removed only the DaisyDisk one: nixpkgs 26.11 ships DaisyDisk 4.34.2, the
version that overlay pinned, so dropping it (directory, import, tree line)
changes nothing. I kept the opencode overlay: its warning tests only `>= 2.0.0` (the
V1/V2 line boundary), but nixpkgs 26.11 ships opencode 2.3.0 while the overlay pins
2.4.4 - acting on the warning would downgrade the CLI. Remove that half only
when nixpkgs reaches 2.4.4.

**The stable channel is 26.11, and the flake keeps a single nixpkgs.**
(2026-12-03) `nixpkgs` / `nix-darwin` / `home-manager` moved to 26.11 together
rather than re-introducing the pre-`d335194` split (`nixpkgs-stable` +
`home-manager-stable`, NixOS hosts only). Reasons: accismus evaluates cleanly on
26.11 and needs only ~168 derivations built, and 26.05 goes EOL 2026-12-31 — a
split would buy about four weeks of accismus staying put. Costs, all accepted:
the bump drops packages nixpkgs removed upstream, so metanoia's desktop loses
`keeweb` (EOL Electron) and the `gnomeExtensions.pano` extension (unmaintained),
and `nitter` is gone from sophrosyne (`services.nitter` refuses to evaluate on a
package nixpkgs marks broken) — dropped rather than warned past, since X's rate
limiting already made it useless. Rejected: the split (re-litigating a
deliberately collapsed decision for a month of runway).

**opencode tracks the V2 CLI from npm; the desktop app stays on V1.**
(2026-10-22) V2 is a rewrite published only as npm packages (`@opencode/cli` →
payload `@opencode/cli-darwin-arm64`); upstream tags `v2.*` but attaches no
release assets, and `/releases/latest` still points at V1, so the old
`releases/download/…zip` fetch could only ever pin V1. Rejected: `pkgs.opencode`
(that *is* the V1 line), waiting for a V2 release asset (none exists), and
running both lines (same binary name and config dirs, so they cannot coexist).
Cost: the pin is ours to maintain, and `opencode-desktop` is frozen at 1.19.4
until upstream ships a V2 desktop artifact.

**Update (2026-11-04):** upstream shipped V2 desktop assets at v2.2.5, so
`opencode-desktop` moved onto the V2 line and `update.sh` now bumps both halves
from the same tag. The npm-only CLI decision above stands.

**A bad prebuilt-overlay bump is reverted from git, not pinned in the registry.**
(2026-10-23) `nr --update` bumps a version + SRI hash in `modules/overlays/*`
(and the prebuilt `pkgs/*`); those are files, not flake inputs, so the pin
registry cannot express them — it renders input declarations, and `reg_init`
rejects an entry whose input it does not own. So `nr-pins diagnose` matches the
failing derivation's pname against the overlay's `pname` and restores the
directory from git, i.e. the last committed pin. Rejected: registry entries
(wrong layer, breaks the registry's invariants), and leaving it manual — the
status quo that left a dirty work tree for the next `nr` to sweep into a commit.

**Runtime breakage is caught before the switch, by reverting, not by blocking.**
(2026-10-24) A prebuilt release can build and still be broken: won't start,
wrong payload, a code-signature seal broken by our own strip-and-re-sign, a
config the new binary rejects. `nr` therefore runs each overlay's smoke test
against the freshly built store path *before* switching and before the
auto-commit, and undoes a failure with the same git revert. Rejected: checking
after activation (the machine is already running the broken thing), abort-only
(leaves the bad bump dirty, and the next `nr --update` re-attempts it with no
memory of the failure), and verifying every directory on every `nr` (~10 s,
nearly all of it `codesign --deep` on Zen and Orca) — hence `--all` as an
explicit audit instead.

**Overlay smoke-test hooks are platform-suffixed (`verify-darwin.sh`).**
(2026-10-24) `zen-browser` is built on sophrosyne too, where `codesign` and
`PlistBuddy` do not exist. A generic `verify.sh` with a `uname` guard inside
would log "passed" for checks that never ran; a suffixed hook is simply absent
on the other platform, so `nr-pins verify` reports zero packages verified rather
than a success it did not earn.

**DST's controller fix is a macOS wrapper plus an activation-managed Steam
launch option** (2026-12-24). DST statically links SDL 2.0.10 (closed-source
engine), so patching SDL 3 in is not viable (ABI-incompatible with SDL 2).
`modules/home/dst-controller.nix` installs `dst-controller-wrapper`, which
points `SDL_GAMECONTROLLERCONFIG_FILE` at the full, Nix-pinned
`SDL_GameControllerDB` file and execs the game, and `dst-controller-setup`,
which writes Steam's `LaunchOptions` for app 322330 in every account's
`localconfig.vdf` on each `nr` (skipping with a warning while `steam_osx` is
running, because Steam overwrites the file on exit). The wrapper is
forward-compatible: once Klei ships a newer SDL the DB becomes redundant, not
harmful. Linux DST needs neither piece. Rejected: embedding a 16-line Xbox
subset in `SDL_GAMECONTROLLERCONFIG` (covers one controller only), and passing
the full DB through `SDL_GAMECONTROLLERCONFIG` (SDL 2.0.10's env-var loader
does not filter by `platform:` — later non-Mac lines overwrite the 20 Mac GUIDs
— and errors on comments and newer-format fields; only the FILE loader filters
and skips comments).

**DST's controller fix also reconnects a powered-off controller via an
SDL_DYNAPI shim** (2026-12-25). DST opens its joystick once at startup, so
`modules/home/dst-sdl-reconnect.c` wraps joystick open/getters/update/close,
defers SDL's joystick init to DST's input thread so IOKit hotplug callbacks run
on the polling thread, retains the IOHIDDeviceRef SDL 2.0.10 leaks, and reopens
the same controller GUID after SDL marks the old handle detached. If no
controller is connected at startup it presents a ghost joystick (last real
controller's GUID/name/counts saved under
`~/Library/Application Support/dst-sdl-reconnect/controller.state`, or an
Xbox fallback) and binds the real controller when it appears; a GUID mismatch
still binds and updates the saved profile. Its `SDL_Quit` hook neutralizes
SDL's IOHID teardown (clears recDevice deviceRefs and the SDL/HIDAPI IOHID
manager globals found by pattern in DST's binary) because DST joins its input
thread before quitting on the main thread. Rejected: restarting the game,
patching the statically linked SDL 2.0.10 binary, and making the separate SDL2
2.32.10 dylib the primary backend (different HIDAPI GUID/mapping and ObjC
class collision risk; kept only as fallback).

**REA is a local Darwin package with Ghidra as its native provider, wired to
OpenCode only** (2026-12-24). `pkgs/rea` builds tag `rea-agents-7.2.0` with
`buildNpmPackage` + `importNpmLock` and embeds `GHIDRA_INSTALL_DIR` and
`JAVA_HOME` in the installed script; OpenCode's MCP entry calls the Nix-store
`node` and `rea` directly, and the REA skill is linked into OpenCode only.
`mem doctor` exempts that package-bundled skill symlink. Rejected: per-user
`npm -g` installs (not reproducible, not tracked), and wiring REA into every
harness (only OpenCode uses it today).

## Agents

**Agents run the activating rebuild; Osaurus is the exception.** `nr` needs no
password, so agents switch the system themselves when a change needs to take
effect, instead of stopping at `nh darwin build` and waiting for Scott. This
supersedes the earlier "control, not credentials" rule (2026-11-15). Osaurus
cannot: its sandbox blocks the switch, so it asks Scott to run `nr`.

**TouchID is interactive, so a failed push is a hand-off, not a retry loop.**
Secretive signs only after approval and a fresh agent shell usually has no
identities. Rejected: retrying the push, which just burns turns; and using the
`gh` token, which is read-only for push.

**One memory store, shared by every harness** (2026-10-24). The inbox, the
learnings entries and `DECISIONS.md` are plain files, and `mem`
(`~/bin/mem`) is the only interface to them: `inbox add`, `learn`, `distill`,
`recall`. pi's extensions, an opencode plugin and a hermes `post_tool_call`
hook all append to `~/.local/share/agents/memory/inbox.md`, under one `flock`, so a lesson
captured by one harness is promotable from any other. Rejected: per-harness
memory (pi's inbox, hermes' `MEMORY.md`, osaurus' own store) — each is invisible
to the others, so the same mistake is re-learned in every harness. Cost:
osaurus only participates through `~/AGENTS.md` and `mem` in its sandbox (it has
no hooks), and hermes does not read `AGENTS.md` at all, so its context comes
from the `memory` skill. Its shell completions ship for fish and bash only:
zsh and nushell were declined as unused (`mem completions fish|bash`).

**Lessons are recorded where they were learned** (`docs/learnings/` per repo,
the shared inbox for tool failures) rather than only in chat. A lesson
that lives only in a session is lost when the session is compacted away.

**The nightly loop reports; nothing repairs it silently** (2026-11-21). `mem
nightly` writes a report and exits 0 even when `doctor` fails, so the report's
stage headings are the record — and for twenty of its first twenty-six nights
nothing read them. The fix was readers, not automation: `mem brief` names a
broken night job with the command that repairs it, the footer badge carries the
short form, and `mem doctor` fails when the newest report is over two days old,
so a dead launchd agent goes red in `nr` and the pre-push hook. Rejected:
re-running the night job at session start, which spends minutes, may spend money
in `summarize`, races the 04:10 run, and turns a read-only 120 ms brief into a
writer. `mem catchup` (ingest + index + doctor) is the deliberate repair a
session runs by hand; a failing *stage* inside a fresh report only warns,
because doctor reads yesterday's report and failing on it would cascade one bad
night into a red week.
