---
name: pi-harness
description: "How this machine's pi coding agent is configured: the extensions (safety guards, cost reporting, learnings capture, session recall), the prompt templates (/review /ship /nr /learn /distill), models.json and Deep Infra pricing, mcp.json, settings.json merging, the skills wiring for every harness, and the OMP (oh-my-pi) fork installed alongside pi. Use when editing pi config, adding an extension, skill or prompt, debugging a missing tool or wrong cost, or asking how pi learns from past sessions."
---

Everything is declared in `.config/nix/pkgs/pi/` and symlinked read-only into
`~/.config/pi/` by `modules/home/pi.nix` (accismus only); sessions are JSONL
under `~/.local/share/pi/sessions`. pi has no XDG support, so both paths come
from the `pi` wrapper in `modules/packages/macos.nix` (`PI_CODING_AGENT_DIR` /
`PI_CODING_AGENT_SESSION_DIR`) — never set those globally, OMP reads the agent
dir variable too. So: **edit the repo, then `nr`**. `pi install` / `pi mcp add`
cannot persist — they write into nix-store symlinks, and `settings.json` is
re-merged on every activation, so an installed package that is not in the
`piSettings` jq list is dropped by the next `nr`. Declare it there instead:
`pi-fast-tui`, `pi-tidy-tools`, and `i-have-adhd` (git, unpinned:
`/i-have-adhd` toggles ADHD-friendly output for a session; the every-session
flag `~/.config/pi/.i-have-adhd-always` is absent until you `touch` it, and
`pi --adhd` needs no flag).
The package's skill carries `disable-model-invocation: true`, so it is absent
from `<available_skills>` by design — that is not a discovery failure.

| Repo path | Lands at | Contents |
|---|---|---|
| `pkgs/pi/extensions/` | `~/.config/pi/extensions` | the extensions below |
| `pkgs/pi/prompts/` | `~/.config/pi/prompts` | `/review`, `/ship`, `/nr`, `/learn`, `/distill` |
| `pkgs/pi/keybindings.json` | `~/.config/pi/keybindings.json` | `ctrl+shift+n` new, `+r` resume, `+t` tree |
| `pkgs/pi/APPEND_SYSTEM.md` | `~/.config/pi/APPEND_SYSTEM.md` | appended to pi's system prompt every turn: the "act, don't ask" rule |
| `pkgs/pi/decisions.md` | `~/DECISIONS.md` | settled choices and their rationale |
| `pkgs/pi/evals/` | not linked | routing evals, run from the repo |
| `agent-skills/` | per-skill symlinks | shared with every harness |

`settings.json` is the exception: pi writes it at runtime
(`lastChangelogVersion`), so `home.activation.piSettings` merges our keys with
`jq` instead of symlinking. Add new defaults there, never by hand.

## Extensions

| File | Does |
|---|---|
| `protected-paths.ts` | blocks `write`/`edit` to secrets, `.git`, `node_modules`, `~/.ssh`, agenix, `auth.json` |
| `permission-gate.ts` | confirms `rm -rf`, `sudo`/`doas`, force-push and disk ops — activating rebuilds are allowed |
| `git-checkpoint.ts` | `git stash create` per turn; offers restore on fork |
| `dirty-repo-guard.ts` | warns when edits land on a dirty tree |
| `reported-cost.ts` | replaces pi's list-price cost with Deep Infra's `usage.estimated_cost` |
| `model-prices.ts` | `/prices` (and `ctrl+shift+l`): picker with aligned billed in/out/cache columns; also appends `· billed $in/$out/$cache` to each `deepinfra` model name for `/model` |
| `notify.ts` | OSC 777 desktop notification on `agent_settled` |
| `custom-footer.ts` | `/footer` toggles branch + tokens + cost |
| `plan-mode/` | read-only `/plan` mode, `ctrl+alt+p` |
| `learnings-capture.ts` | appends tool failures to the shared inbox at `~/.local/share/agents/memory/inbox.md` |
| `corrections-capture.ts` | appends user corrections and stated rules to the same inbox, with the action being corrected |
| `record-learning.ts` | `learning` tool: writes + indexes `<repo>/docs/learnings/` |
| `auto-compact.ts` | ENABLED (re-enabled 2026-12-17; see decisions.md): compacts at `agent_settled` once context passes max(100k, 10% of window), capped at 80% of it — silent, and never mid-task. pi `compaction.enabled=true` (built-in threshold ~1.03M stays as the last-resort net); OMP uses its own `compaction.thresholdPercent = 10` and does not link this extension |
| `session-recall.ts` | `recall` tool: search past session JSONL |
| `memory-brief.ts` | injects `mem brief` as a `<memory>` prompt section at session start; footer badge shows `nightly 5d · inbox N · M clash` (absent when both are clear) |
| `memory-recall.ts` | gated per-prompt recall: past-tense questions get 2 archive hits as an invisible message, capped at 1.6 s |
| `learning-nudge.ts` | one invisible line at `turn_end` when a failure was fixed by a retry with different arguments |
| `failure-hint.ts` | on a failed tool call, asks `mem prior` whether the archive already knows this failure class and injects the fix |
| `learnings-by-path.ts` | when a file is read or edited, names up to three `docs/learnings` entries whose text already mentions that path (once per entry per session, invisible) |

Rules that keep these safe: no model calls, never throw into the run (wrap
file I/O in `try`), guard terminal-only behavior with `ctx.hasUI` /
`ctx.mode === "tui"`, and keep `tool_call` handlers fail-safe (a throwing
handler blocks the tool). The footer is full: a new status segment must be
conditional (absent when it has nothing to say) or replace an existing one —
never add a line.

Change behavior at the seam — the repo file, an extension, a provider profile —
never inside a `/nix/store` path, where the edit vanishes on the next bump.

## Models and cost

`models.json` is generated (read-only symlink) and is the **only** price
source: `deepinfra` has no pi.dev catalog entry, and pi prices a request as
`tokens x model.cost`, ignoring whatever cost the provider reports. Five models
for the `ctrl+p` cycle: `DeepSeek-V4.1-Flash-1214` (default, vision, 1M) plus
`Qwen3.8-27B`, `Qwen3.8-Flash`, `GLM-5.3-Flash` and `MiMo-V2.6-Flash`. All are
vision-capable except `Qwen3.8-Flash` (text-only); GLM, Qwen3.8-Flash and MiMo
are 1M, Qwen3.8-27B is 256k. Model IDs and list prices come from
`curl api.deepinfra.com/v1/openai/models` → `metadata.pricing`.

Each model's `name` in `models.json` is a plain label — `DeepSeek V4.1 Flash 1214`,
no price. `model-prices.ts` appends `· billed $in/$out/$cache` at runtime, which
is what the built-in `/model` selector prints for the highlighted model
(`Model Name: <name>`; its rows are `id` + `[provider]` only). Prices are **billed,
not list**: list price is in `cost`, the discount is per model, and this file is
static, so a price written here would be wrong within a week.

`/prices` is the comparison view, because the built-in selector cannot show a
per-row column: it renders `item.id` and nothing else, and it cannot be replaced
— `app.model.select` is in `RESERVED_KEYBINDINGS_FOR_EXTENSION_CONFLICTS`, and a
command named `model` is skipped in favour of the built-in
(`getBuiltInCommandConflictDiagnostics`). The picker pins
`minPrimaryColumnWidth == maxPrimaryColumnWidth == 32` so every description
starts at column 34, which is what makes the price columns line up; a header
`Text` padded by that same amount sits above the list.

The billed numbers come from two sources: Deep Infra's catalogue
`metadata.discount` at `session_start` (one GET, key resolved through the
registry, so the `!command` → agenix path is reused), then per turn the measured
ratio `usage.estimated_cost ÷ pi's list-price total`, which outranks the
published number and corrects an expired promo. Nothing is shown until one of
them answers — no list price passed off as billed. Names are applied by
re-registering the provider (`pi.registerProvider`): the registry rebuilds its
snapshot from `models.json` on every refresh, so in-place mutation of a `Model`
is lost. Only `name` changes; every other field is copied from the live model.

The API key is not stored — it is a `!command` reading
`/run/agenix/hermes-deepinfra` at request time. `models.json` keeps list prices
because pi needs `cost` for its own math, and `reported-cost.ts` rewrites each
finished message's `usage.cost` from the provider's own `estimated_cost`
(rescaled across input/output/cache components); without it the footer and
`/session` overstate the bill — 2x on the 1214 (discount 0.51), 1.3x on Qwen,
~1.05x on MiMo. If Deep Infra stops reporting a cost, update `models.json`
instead of debugging the extension.

`mcp.json` declares `reel-summarize` → `http://sophrosyne.taileafac.ts.net:8892/sse`
(streamable HTTP; `/sse` is only a path). Tailscale only.

`start_summarize_reel` is two-phase: it returns author + caption in ~2s, then
runs download → transcribe → vision → summary in the background, which takes
**~15 minutes** on a 2-minute reel. So report the caption straight away, then
wait (a long `sleep` in bash — codemode has no timers) before polling
`get_reel_summary`; tight polling only burns tokens on `running` statuses.

## OMP (`oh-my-pi`)

`omp` is can1357's fork of pi (Stencil Labs, omp.sh), installed **alongside** pi
on accismus by `modules/home/omp.nix`. Same provider, same default model, own
config tree — it does not read or write pi's.

| Path | What |
|---|---|
| `pkgs/omp/` | the PREBUILT release binary, bumped by `nr --update` via its `update.sh` (version + SRI from the release's `SHA256SUMS.txt`) |
| `~/.config/omp/agent/models.yml` | read-only symlink, generated from `lib/deepinfra-models.nix` |
| `~/.config/omp/agent/config.yml` | copied at activation (`install`), never symlinked |
| `~/.local/share/omp/` | sessions, `agent.db`, `history.db`, `models.db`, `blobs` |
| `~/.local/state/omp/` | logs, terminal sessions, run state |
| `~/.cache/omp/` | natives and caches |

The split needs the `omp` wrapper: OMP's config root is `$HOME/$PI_CONFIG_DIR`
(here `.config/omp`) and its data/state/cache subdirs only leave the config
root when `XDG_DATA_HOME` / `XDG_STATE_HOME` / `XDG_CACHE_HOME` are set **and**
`<dir>/omp` exists. Setting `PI_CODING_AGENT_DIR` would disable the split, and
OMP also sets `PI_CONFIG_DIR` in subprocess environments — do not move these
into the global shell.

Not upstream's `packages.omp`: that builds bun + ~80k lines of Rust through
crane with no substituter, i.e. a long local build on every bump. The prebuilt
asset is a single self-contained bun executable, and `dontStrip`/`dontFixup` in
`pkgs/omp/default.nix` are load-bearing — stripping a signed Mach-O invalidates
its signature and the kernel kills it on exec.

`lib/deepinfra-models.nix` is the single source of truth for the Deep Infra
block; `pi.nix` and `omp.nix` both consume it, so models, list prices and the
`!command` API-key reference cannot drift. OMP ships its own `deepinfra`
catalog slice — our five ids override it (verified: the 1214 keeps our 1M
`maxTokens` and list prices).

Model choice is `modelRoles` (`default`/`smol`/`slow`/`plan`), **not** a
defaultModel key. Set `smol`/`slow`/`plan` explicitly: an unset role resolves
against OMP's built-in provider priorities (anthropic/openai/…), which have no
credentials here. `config.yml` must stay a writable regular file — OMP takes an
advisory lock on it and rewrites it at runtime (`/settings`, the `/models`
roles view, onboarding), and a `/nix/store` symlink breaks every launch with
EACCES. `startup.checkUpdate` is off (nix pins the binary); `autolearn` is off
by default, so OMP never writes skills of its own. `startup.setupWizard` is
also off: activation replaces the file wholesale, which drops the
`setupVersion` OMP writes when its onboarding wizard completes, so without the
flag the wizard (sign in / model / theme / composer / updates) reruns after
every `nr`. The declared flag is version-proof; do not "fix" it by pinning a
setupVersion number.

Skills need no setting: OMP's default `agents` provider reads
`~/.agents/skills`. Its `~/.local/share/omp/skill-descriptions.db` cache fills one
batch per session, so a skill missing from that table after the first run is
not a discovery bug — run once more before debugging.

The memory extensions are shared rather than duplicated: `omp.nix` symlinks
`memory-brief`, `memory-recall`, `learnings-capture`, `corrections-capture`,
`learning-nudge`, `learnings-by-path` and `record-learning` into
`~/.config/omp/agent/extensions`, which OMP's native discovery scans. OMP is a pi fork
and loads them unchanged, but two event shapes differ and the files branch on
the shape, not on a config flag:

- `before_agent_start` receives the prompt as a `systemPrompt` **section array**
  and expects the replacement array back (`memory-brief`); pi receives a
  rendered string plus mutable `systemPromptOptions.sections`.
- `turn_end` has no entry-append result, so `learning-nudge` and
  `learnings-by-path` deliver through `tool_result.additionalContext` instead
  of returning `entries` (verified: the model sees the context on the next
  request).
- `agent_settled` does not exist; the run-end event is `agent_end`. Anything
  that clears footer status at settle must register `agent_end` on OMP, or the
  badge (`recall N`) stays in the footer after the turn.

Costs: the shared block carries Deep Infra LIST prices for pi, whose
`reported-cost.ts` rescales them from the provider's `usage.estimated_cost`.
`omp.nix` deliberately drops `cost` from OMP's `models.yml`: OMP's own Deep
Infra discovery prices a model at `pricing * (1 - discount)` (the billed rate),
and an explicit `cost` overrides it — the 1214 then overstates ~2x (discount
0.51), while stale static prices understate GLM/MiMo. Do not re-add `cost`
there; if discovery fails the cost falls back to 0, not a wrong number.

Context maintenance is OMP's own, not the extension: `compaction.thresholdPercent
= 10` (104,857 tokens on the 1M models) and `midTurnEnabled = false` in
`config.yml`. OMP's default is 85% of the window — 891,290 tokens — which let a
single long turn carry 382k tokens of context and pay for them on every request
(2026-12-05: 176k context/request vs pi's 78k, $0.50 vs $0.30 for the same
request count, 63% of it cache-read). `auto-compact.ts` is NOT symlinked into
`~/.config/omp/agent/extensions`: it is pi-only (pi's built-in threshold is a
last-resort net at ~1.03M), and on OMP it never fired — it can only act at
`agent_end`, which is how that 382k turn slipped through. `midTurnEnabled =
false` keeps that same settle-only contract on purpose: a compaction never
lands mid-task, at the price of letting one very long turn outgrow the
threshold until the next settle. `COMPACT_WINDOW_FRACTION` /
`COMPACT_MIN_THRESHOLD` are pi-only knobs.

OMP's own `retain`/`recall`/`learn`/`reflect` tools (off by default) are a
separate long-term store inside OMP's XDG data/state dirs; they do not replace `mem`, and the
memory extensions deliberately use the shared store. `mem ingest omp` reads
OMP's v3 session JSONL (same shape as pi's) into `archive/sessions/omp`, so
`mem recall --source omp` and the nightly index cover it.

Test without touching the real agent dir by pointing it at a scratch one:

```bash
PI_CODING_AGENT_DIR=/tmp/omptest/agent omp models find MiMo
PI_CODING_AGENT_DIR=/tmp/omptest/agent omp -p "reply with exactly: ok"
```

## Skills wiring

Canonical skills: `.config/nix/agent-skills/<name>/SKILL.md`. One symlink per
skill, per harness, so each harness keeps its own directory real:

| Harness | Directory |
|---|---|
| pi / Agent Skills standard | `~/.agents/skills/` (pi reads it natively — do **not** also link `~/.config/pi/skills`, the duplicate makes every skill collide) |
| OMP | `~/.agents/skills/` too — its default `agents` provider, no config needed |
| Claude Code | `~/.claude/skills/` |
| opencode | `~/.config/opencode/skills/` |
| Hermes | `~/.hermes/skills/dotfiles/` (category dir + `DESCRIPTION.md`) |

Adding a skill is just a new directory there, then `nr`. The `description` is
the router: state what it does **and** when to use it, in the words the user
actually types, and quote it (an unquoted `key: value` is invalid YAML and the
harness skips the skill silently). Keep it under 1024 characters.

## The learning loop

Two stores, because there are two kinds of lesson. Agent *conduct* goes to the
inbox and climbs the ladder; *domain knowledge* (a platform quirk, an API
lifetime rule) stays in the repo next to the code, indexed, and never climbs
anything.

1. **Capture** — `learnings-capture.ts` writes one line per distinct failure
   signature to the shared inbox at `~/.local/share/agents/memory/inbox.md` (immediately for policy/permission
   failures, on the second occurrence otherwise); `corrections-capture.ts`
   writes one line per correction or stated rule, tagged `correction`/`policy`,
   quoting the sentence and recording what it was correcting ("no" after
   `git push` is the lesson; "no" alone is not). Neither makes a model call.
2. **Distill** — `/distill` clusters the inbox and promotes each item up the
   ladder: `AGENTS.md` line → skill → hook/extension → automation. Seen twice
   means rung 3; `AGENTS.md` must not grow.
3. **Verify** — `pkgs/pi/evals/run.sh` runs the `pi --print` cases in
   `cases.txt` (one per routing fact) and checks
   the context still routes to the right files (`MODEL=` and case-name filters
   supported; scratch dirs under `~/.cache/pi-evals` because context files only
   load from the cwd downward, so running from `/tmp` would test bare pi).
   `PI_EVAL_ARGS="--no-skills --skill $HOME/.config/nix/agent-skills"` tests the
   repo copies before a rebuild. Two traps already handled there: pi reads stdin
   in print mode (a case loop must redirect it from `/dev/null`), and macOS
   bash 3.2 cannot expand an empty array under `set -u`. A single failure is not
   a regression — the case is answered by a model, and the observed flake is an
   answer truncated mid-sentence (the `domain-learnings` case stopped at "three
   sections: 1. **", missing all three). Re-run that case before editing
   anything; `run.sh cases.txt domain-learnings` takes seconds.
4. **Recall** — the `recall` tool searches session JSONL for earlier work on
   the same problem. Codemode exposure, so it costs nothing per request.

`learning` (tool) and `/learn` (prompt) handle domain knowledge: entry in
`<repo>/docs/learnings/YYYY-MM-DD-slug.md`, index line in its `README.md`,
README scaffolded on first use.

Trap: the tool decides "am I in a repo?" with `git rev-parse` against the cwd,
and the dotfiles work tree has **no `.git` in `$HOME`** (the git dir is bare at
`~/.local/share/dotfiles/bare`, and the checkout is
`~/.local/share/dotfiles/worktree`). So from `~` it refuses — "not inside a git
repository, so there is nowhere for this to live" — even though the lesson
belongs in `~/docs/learnings/`. That is a false negative, not a signal to
redirect the lesson: write the file and the index line by hand, in the same
format the tool would have produced.

## Testing without a rebuild

From `~`, point pi at the repo copies directly:

```fish
pi -e .config/nix/pkgs/pi/extensions/protected-paths.ts \
   --skill .config/nix/agent-skills \
   --prompt-template .config/nix/pkgs/pi/prompts
```

Or point it at a scratch tree with `XDG_CONFIG_HOME=/tmp/pi-scratch`: the `pi`
wrapper re-exports `PI_CODING_AGENT_DIR="$XDG_CONFIG_HOME/pi"`, so a bare
`env PI_CODING_AGENT_DIR=… pi` is silently ignored (set `XDG_DATA_HOME` too for
sessions, or exec the store's `bin/pi` directly). A failed model call does not
fail the process — `pi` exits 0 after `stopReason:"error"` — so gate on the
JSONL, not rc (`docs/learnings/2026-12-05-pi-exits-zero-on-model-error.md`).
`nh darwin build .` from `.config/nix` shows the `hm_*` files a rebuild would
install.

`nr` never typechecks an extension — a syntax or type error only surfaces when
pi loads it. Nor does anything test one: `bun pkgs/pi/extensions/tests/
extensions-test.ts` drives the memory extensions through a fake `pi` (handlers
in, results out) and covers the decisions that fail silently — a nudge for a
retry that did not fix anything, a recall that fires on an ordinary prompt. `tsc` can, if it is pointed at pi's own bundled types, which are
not on any default search path:

```fish
set -l pi (dirname (readlink -f (command -v pi)))/../lib/pi/node_modules
printf '{"compilerOptions":{"noEmit":true,"strict":true,"target":"ES2022","module":"ESNext","moduleResolution":"bundler","skipLibCheck":true,"typeRoots":["%s/@types"],"baseUrl":".","paths":{"@earendil-works/*":["%s/@earendil-works/*"],"typebox":["%s/typebox"]}},"include":["%s/*.ts"]}' $pi $pi $pi (pwd) > /tmp/tsconfig.ext.json
tsc -p /tmp/tsconfig.ext.json
```

Run it from `pkgs/pi/extensions/`. The store puts `pi` in `bin/` and its
dependencies in `lib/pi/node_modules`, so the path needs that `../lib/pi` hop.
`--typeRoots` alone is not enough either: the `paths` mapping is what resolves
`@earendil-works/pi-coding-agent`, and without it every import is an error.

None of that proves a hook or hint *fires*: type-checking and a fake-`pi` test
show the handler is correct, not that the harness emits the event in a real
turn. Before calling a harness feature deployed, drive one live session and
observe the hint/event itself.
