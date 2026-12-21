# Per-harness wiring

| Harness | Reads | Captures | Answers a failure |
|---|---|---|---|
| pi | AGENTS.md + skills | `learnings-capture.ts`, `corrections-capture.ts` (both write the shared inbox) | `failure-hint.ts` at `turn_end` |
| omp | AGENTS.md + skills (same files as pi) | the same capture extensions, linked into `~/.config/omp/agent/extensions` by `omp.nix` (OMP's config root is `PI_CONFIG_DIR=.config/omp`, not `~/.omp`); `mem brief` is injected and its sessions are ingested as source `omp` | `failure-hint.ts` as `additionalContext`, before the next request |
| opencode | AGENTS.md from the working directory upward, `instructions:` in `opencode.jsonc`, skills, and `mem brief` via `~/.config/opencode/plugins/memory-brief/index.ts` (a per-session system-prompt snapshot, unchanged for the session's life) | `~/.config/opencode/plugins/memory-capture.js` | `~/.config/opencode/plugins/failure-hint.js`: `tool.execute.after` sees the failure, `session.hook("context")` appends the hint as a final user message (end of the cached prefix, not the system prompt) |
| hermes | skills (`~/.hermes/skills/dotfiles/`); it does **not** read AGENTS.md — `SOUL.md` and `~/.hermes/memories/` are its own | shell hook in `~/.hermes/config.yaml` (`post_tool_call`) | the `memory-hint` plugin (`transform_tool_result`), linked in by `modules/home/hermes.nix` and enabled by `services.hermes-agent.settings.plugins.enabled` in `hosts/accismus/configuration.nix` |
| osaurus | `~/AGENTS.md` | no hooks; a custom agent can run `mem` in its sandbox | no hook; a custom agent can run `mem prior` |

Two of those answer through a different mechanism than pi and omp, and the
mechanism is the whole reason the code differs:

- **opencode** has no hook that rewrites a tool result. It has two that together
  are the same thing: `tool.execute.after` (a shell command that exits non-zero
  *completes* in V2, with the code in `result.metadata.exit`) and
  `session.hook("context")`, which appends a user message at the end of
  `event.messages`. Append to `messages`, never to `system`: the system prompt
  is the cached prefix, and changing it re-bills the whole context as uncached
  input on the next request (measured 2026-12-19: one hint at 158k context
  cost $0.0157; the same one-shot flip Pi's `turn_end` custom message avoids).
  The hint is computed in the first and attached in the second, once.
- **hermes** has exactly one: `transform_tool_result` runs after
  `post_tool_call` and before the result enters context, and a plugin may
  replace the result string. A shell hook cannot use it — `post_tool_call`'s
  stdout JSON is parsed and then dropped, and `transform_tool_result` takes only
  a `str` return. So the plugin (`pkgs/hermes/plugins/memory-hint`, symlinked
  into `~/.hermes/plugins/` by `modules/home/hermes.nix`) appends the hint to
  the result itself. Enablement is nix-owned: activation deep-merges
  `services.hermes-agent.settings` into `~/.hermes/config.yaml` and a list
  **replaces** the list on disk, so `settings.plugins.enabled` in
  `hosts/accismus/configuration.nix` is the only place to add a plugin — a
  hand-edited entry is dropped at the next switch (and `hermes plugins enable`
  refuses outright: the install carries the `.managed` marker). Discovery runs
  once per process and the dashboard backend is long-lived, so the module also
  kickstarts it from `home.activation.hermesPluginRestart` — every switch
  restarts the backend, which is how a new plugin reaches desktop sessions.

The hermes hook lives in hermes' own (untracked) config, so it is machine-local
and has to be re-added elsewhere:

```yaml
# ~/.hermes/config.yaml
hooks:
  post_tool_call:
    - command: ~/bin/hermes-memory-hook   # reads the payload on stdin, exits 0 always
      timeout: 5
```

It must be approved once (`~/.hermes/shell-hooks-allowlist.json`, or the TTY
prompt, or `--accept-hooks`); `hermes hooks list` shows `✓ allowed`, and
`hermes hooks test post_tool_call --payload-file <json>` fires it by hand.

Skills are written in this repo, never through hermes' `skill_manage` tool: it
refuses a description over **60 characters** (`SKILL_PROMPT_DESC_LIMIT`, in
`agent/skill_utils.py`) and truncates longer ones in its index, which destroys
the routing signal our descriptions exist for — and it only sees
profile-scoped skills, so a shared one is "not found in active profile".

**A capture hook must key on the structured failure signal, never on the result
text.** hermes sends `status` (it already ran its own detector) plus
`error_message`; pi sends `isError`. Scanning the *output* for words like "exit
code" or "no such file" files successes as failures — our own docs are full of
those phrases, so a `read_file` of an AGENTS.md became a candidate. That is how
one session filed 26 lines, 11 of them successes. The hook may fall back to the
text scan only for a payload with no structured status at all
(`docs/learnings/2026-12-03-hermes-post-tool-call-status-is-authoritative.md`).

Concurrency: the inbox is one file with several writers, so `mem` takes an
exclusive `flock` around every append. Write it through `mem`, not with `>>`.
Tests: `bash ~/bin/tests/mem-test.sh` (fixtures under /tmp; never touches the
real inbox), and `bash ~/bin/tests/capture-test.sh` for the capture
heuristics — which lines are worth recording, which messages count as a
correction, and which hermes payloads are failures at all
(`hermes-hook-test.py`).
