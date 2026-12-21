# OMP (oh-my-pi)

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
