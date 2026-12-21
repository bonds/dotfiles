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

## References

- [Models and cost](references/models-and-cost.md) — `models.json`, billed vs list prices, `/prices`, the API key and `mcp.json`.
- [OMP (`oh-my-pi`)](references/omp.md) — the fork's paths, config split, model roles, shared extensions and costs.
- [The learning loop](references/learning-loop.md) — capture, distill, verify, recall, and the `/learn` repo trap.
- [Testing without a rebuild](references/testing.md) — pointing pi at repo copies, scratch trees, extension type-checking and tests.
