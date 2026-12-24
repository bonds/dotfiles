# Learnings

A running log of surprises and hard-won platform quirks in this dotfiles repo —
git behaviour, nix-managed paths, tooling traps. The point is to stop
re-discovering the same things every session.

Domain knowledge lives here, next to the config it concerns. Agent *conduct*
rules are different: those go to `~/.local/share/agents/memory/inbox.md` (`mem inbox add`,
or a harness hook) and get promoted via `/distill` (see `AGENTS.md` →
Compounding).

## Adding an entry

Create `docs/learnings/YYYY-MM-DD-short-slug.md` and link it below. One lesson
per file, with:

- **Symptom** — what you observed, including the exact error text.
- **Cause** — the underlying reason: platform quirk, API change, wrong
  assumption.
- **Fix** — what to do next time, with the command that works.

Keep it short and concrete. Supersede an entry rather than deleting it — a
lesson that was true once is still a lesson about why it changed.

## Entries

- [2026-10-19 — `git gc --prune=now` does not reclaim garbage held by reflogs](2026-10-19-git-gc-reflog-blocks-prune.md)
- [2026-10-19 — `status.showUntrackedFiles=no` hides files in *every* worktree](2026-10-19-showuntrackedfiles-hides-worktree-files.md)
- [2026-10-19 — Secretive/TouchID failures don't only look like `Permission denied (publickey)`](2026-10-19-secretive-touchid-closes-the-connection.md)
- [2026-10-19 — Piping a command to `tail` reports success, and hides the failure from capture](2026-10-19-pipe-masks-exit-code.md)
- [2026-10-19 — `~/DECISIONS.md` is a read-only nix store symlink](2026-10-19-decisions-md-is-a-store-symlink.md)
- [2026-10-19 — `rg -r` is `--replace`, not recursive](2026-10-19-ripgrep-r-is-replace.md)
- [2026-10-21 — `nr` commits its own dependency bumps, sweeping in pending overlay edits](2026-10-21-nr-auto-commits-dependency-bumps.md)
- [2026-10-21 — LibreSSL's `openssl verify` ignores aux trust, so it reports OK for a rejected root](2026-10-21-libressl-verify-ignores-aux-trust.md)
- [2026-10-21 — `security.pki` does not reach the bundle nix OpenSSL tools fall back to](2026-10-21-pki-blacklist-misses-profile-bundle.md)
- [2026-10-22 — OpenCode V2 ships only through npm, so a GitHub-release overlay cannot find it](2026-10-22-opencode-v2-is-npm-only.md)
- [2026-10-22 — OpenCode V2 commands silently spawn a background service on a fixed port](2026-10-22-opencode-v2-managed-service.md)
- [2026-10-23 — `git --work-tree=X` does not make pathspecs relative to X](2026-10-23-work-tree-does-not-scope-pathspecs.md)
- [2026-10-23 — `age` is not installed; encrypt with `rage`, piped from an unnamed hx buffer](2026-10-23-rage-not-age.md)
- [2026-10-23 — OpenCode V2 silently drops model references under the legacy `agent` key](2026-10-23-opencode-agent-singular-is-legacy.md)
- [2026-10-23 — OpenCode's cost is the model's configured price, not the provider's bill](2026-10-23-opencode-cost-is-model-price.md)
- [2026-10-23 — OpenCode requests a step budget, not the model's output limit](2026-10-23-opencode-output-token-ceiling.md)
- [2026-10-24 — A dead opencode plugin reload poisons the server's provider registry](2026-10-24-opencode-plugin-reload-breaks-provider-registry.md)
- [2026-10-25 — OpenCode remembers a variant per model, and `default_agent` emits no selection](2026-10-25-opencode-remembers-variant-per-model.md)
- [2026-10-25 — `new URL(path, origin)` turns a leading `//` into a different host](2026-10-25-url-relative-path-becomes-host.md)
- [2026-10-25 — Osaurus `shell_run` dies when `/workspace` cannot be snapshotted](2026-10-25-osaurus-shell-run-needs-a-small-workspace.md)
- [2026-10-25 — opencode plan mode rejects writes to its own plan directory](2026-10-25-opencode-plan-dir-guard.md)
- [2026-10-26 — Osaurus launches a stdio MCP provider as one executable, with no arguments](2026-10-26-osaurus-mcp-stdio-single-executable.md)
- [2026-10-26 — Osaurus spawns MCP servers with `cwd=/` and a minimal environment](2026-10-26-osaurus-mcp-spawn-environment.md)
- [2026-10-26 — Osaurus keeps its own memory, and it is not where ours belongs](2026-10-26-osaurus-has-its-own-memory.md)
- [2026-10-27 — A live SQLite database reports "database is locked" to readers](2026-10-27-sqlite-busy-timeout.md)
- [2026-11-04 — OpenCode V2 started shipping a desktop zip at v2.2.5, so the frozen V1 pin had to move](2026-11-04-opencode-v2-desktop-assets-exist.md)
- [2026-11-04 — Piping a large listing into `grep -q` fails under `pipefail`](2026-11-04-pipefail-grep-q-sigpipe.md)
- [2026-11-04 — `nh darwin build ~/.config/nix` verifies the apply checkout, not your edits](2026-11-04-nh-builds-the-apply-checkout.md)
- [2026-11-04 — Web search and status pages: which endpoints actually return data](2026-11-04-web-search-that-returns-data.md)
- [2026-11-11 — A nightly photo backup that logs "backup complete" may never have connected](2026-11-11-photo-backup-silent-no-op.md)
- [2026-11-13 — Zoom's "sign in again to renew your session" is an account policy, not a broken install](2026-11-13-zoom-session-expired-is-an-account-policy.md)
- [2026-11-13 — Lix wraps the dry-run build list in ANSI escapes even when stdout is a pipe](2026-11-13-lix-dry-run-list-is-ansi-wrapped.md)
- [2026-11-14 — macOS `strip` inflates non-Mach-O files in a nix build](2026-11-14-macos-strip-inflates-non-macho-files.md)
- [2026-11-14 — `nr --update` commits the apply tree's index, so it can revert an unapplied commit](2026-11-14-nr-update-commits-the-apply-index.md)
- [2026-11-14 — `nr`'s checkout guards now live in `bin/nr-guard`](2026-11-14-nr-guard-extraction.md)
- [2026-11-15 — sleepwatcher's wake hook can remount a drive across a sleep it never hears about](2026-11-15-sleepwatcher-display-sleep-hooks.md)
- [2026-11-15 — A `$HOME`-side commit leaves the edit worktree's index looking like a staged revert](2026-11-15-worktree-index-stale-after-home-commit.md)
- [2026-11-17 — Hermes prices Deep Infra at list, and a `$HERMES_HOME` provider plugin is where you fix it](2026-11-17-hermes-cost-is-list-price.md)
- [2026-11-18 — An ad-hoc signature keys the Photos TCC grant to the cdhash, so every rebuild needs a re-grant](2026-11-18-adhoc-signature-keys-tcc-grant-to-cdhash.md)
- [2026-11-21 — `config checkout main -- :/` never deletes, so a dropped package stays built](2026-11-21-apply-checkout-never-deletes.md)
- [2026-11-21 — `nix flake check --no-build` evaluates the checks and runs none of them](2026-11-21-no-build-never-runs-the-checks.md)
- [2026-11-21 — A git-backed flake ignores files git does not know about](2026-11-21-flakes-ignore-untracked-files.md)
- [2026-11-21 — pi.dev/packages lists download counts only in the HTML, sorted by most downloads](2026-11-21-pi-package-gallery-download-counts.md)
- [2026-11-21 — Verify billed cost survives a proxy by comparing effective rates per message](2026-11-21-verifying-billed-cost-through-a-proxy.md)
- [2026-11-21 — pi's cost seam is `message_end`, and a third-party footer inherits the rewrite for free](2026-11-21-pi-cost-seam-is-message-end.md)
- [2026-11-21 — bge-m3 embeddings are not bitwise deterministic, so compare recall scores with a tolerance](2026-11-21-embedding-scores-jitter-between-calls.md)
- [2026-11-22 — A `~/…` token in a skill is a claim that the path exists, and `mem doctor` checks it](2026-11-22-skill-path-tokens-are-claims.md)
- [2026-11-22 — Cloning a macOS .app for a second Dock identity: re-sign the outer bundle only](2026-11-22-cloned-app-resign-outer-bundle-only.md)
- [2026-11-22 — Pi-Harness is a well-built Electron workbench around the pi SDK, and it will fight a nix-managed `~/.pi/agent`](2026-11-22-pi-harness-desktop-superset.md)
- [2026-11-22 — `mem index` reads the apply checkout, so a new learnings entry is invisible until `nr` runs](2026-11-22-mem-index-reads-the-apply-checkout.md)
- [2026-11-24 — A fish function is snapshotted at shell start, so an edited `nr` keeps running the old one](2026-11-24-fish-function-frozen-at-shell-start.md)
- [2026-11-26 — Deep Infra answers a burst of summary calls with a transient 429, and one 429 used to end the stage](2026-11-26-deepinfra-429-is-transient.md)
- [2026-11-26 — ~/bin/mem is a copy, so ~/bin/tests/mem-test.sh tests the applied code and not your edit](2026-11-26-mem-tests-must-run-from-the-worktree.md)
- [2026-11-26 — A background server started inside $(...) keeps the substitution open forever](2026-11-26-backgrounded-server-hangs-cmdsub.md)
- [2026-11-26 — A stale edit-tree index shows as staged reverts of the last nr --update commit, not as pending bumps](2026-11-26-stale-edit-index-looks-like-pending-bumps.md)
- [2026-11-27 — `pi: v1.7.0 -> fb0fe82` prints the new tag then its rev, so it reads as a no-op when the version actually moved](2026-11-27-pi-pin-line-is-tag-then-rev.md)
- [2026-12-01 — A backtick in a double-quoted git commit -m runs the command, so the message lands corrupted](2026-12-01-backtick-in-commit-message-runs-commands.md)
- [2026-12-03 — hermes sends post_tool_call status=ok for a success, so scanning the result text captures successes](2026-12-03-hermes-post-tool-call-status-is-authoritative.md)
- [2026-12-03 — nr exits 0 when the build fails, because its last statement is an if block with no else](2026-12-03-nr-exits-zero-on-a-failed-build.md)
- [2026-12-03 — rg from the worktree root skips .config/, so 'no reference anywhere in the flake' can be false](2026-12-03-rg-skips-the-hidden-config-dir.md)
- [2026-12-04 — An emitted command can carry a corrupted token, so a typo-shaped 127 is the model, not the shell](2026-12-04-emitted-commands-can-carry-corrupted-tokens.md)
- [2026-12-04 — mcp 2.x deleted `@server.list_tools()`, so handlers go to the `Server` constructor](2026-12-04-mcp-2-removed-server-decorators.md)
- [2026-12-04 — `doas` applies the LAST matching rule, and `doas -C` names the winner](2026-12-04-doas-uses-the-last-matching-rule.md)
- [2026-12-04 — `garnix.io` still answers but `cache.garnix.io` is NXDOMAIN, so the cache is gone](2026-12-04-garnix-cache-subdomain-is-gone.md)
- [2026-12-04 — `nr --update` on sophrosyne can lose its flake.lock to the next `post-receive` checkout](2026-12-04-nr-update-on-sophrosyne-can-lose-its-lock.md)
- [2026-12-04 — llama.cpp 0.9.0's tools/MCP security gate fails at random, and its advice names a flag that does not exist](2026-12-04-llamacpp-tools-security-gate-is-flaky.md)
- [2026-12-04 — Naming your own tmux session `nr-build` makes `nr` refuse to run, and the session dies with no output](2026-12-04-naming-your-tmux-session-nr-build-makes-nr-refuse.md)
- [2026-12-05 — HN's Algolia items API puts comment bodies in `text`, and a null `gsub` kills the whole jq pipeline](2026-12-05-hn-algolia-items-text-field.md)
- [2026-12-05 — MEM_DOCS relabels curated docs, so indexing a fixture adds duplicate rows to the shared index](2026-12-05-mem-docs-override-relabels-index-rows.md)
- [2026-12-05 — swival has no `{file:…}` / `!command` for `api_key` — use a PATH wrapper, and env beats a CLI flag](2026-12-05-swival-key-has-no-file-indirection.md)
- [2026-12-05 — mitmproxy 12 has no `done` hook, so a streamed tee must flush at the protocol terminator](2026-12-05-mitmproxy-stream-tee-needs-terminator.md)
- [2026-12-05 — A redaction regex must capture the prefix, not the token — otherwise it logs the secret and labels it redacted](2026-12-05-redaction-regex-capture-prefix-not-token.md)
- [2026-12-05 — OMP is a pi fork with two different extension event shapes](2026-12-05-omp-pi-fork-extension-event-shapes.md)
- [2026-12-05 — OMP's Deep Infra catalog already applies the discount; a cost override defeats it](2026-12-05-omp-catalog-applies-deepinfra-discount.md)
- [2026-12-05 — pi exits 0 when the model call fails; the error lives only in the JSONL](2026-12-05-pi-exits-zero-on-model-error.md)
- [2026-12-05 — Hermes desktop chat runs the agent in the dashboard process, so a plugin loads once at its boot](2026-12-05-hermes-desktop-chat-runs-in-the-dashboard-process.md)
- [2026-12-05 — Drive a real Hermes session over the /api/ws sidecar to prove a plugin hook fires end to end](2026-12-05-hermes-ws-sidecar-drives-a-real-session.md)
- [2026-12-05 — nr builds a stale $HOME when a new tracked file already exists there byte-identical](2026-12-05-nr-guard-identical-home-files-read-as-local-edits.md)
- [2026-12-06 — No flock holds a file across processes on macOS, and launchd's PATH hides what the shell found](2026-12-06-flock-missing-under-launchd.md)
- [2026-12-06 — The minecraft server is a rootless podman user unit, and a stopped one stays stopped across an activation](2026-12-06-stopped-user-unit-not-restarted.md)
- [2026-12-06 — The memory inbox is one file with several writers — append under a lock](2026-12-06-inbox-append-under-lock.md)
- [2026-12-06 — nr-guard skipped the whole apply when one tracked path held a local edit, so ~/bin/mem went stale](2026-12-06-nr-guard-apply-all-or-nothing-freezes-every-path.md)
- [2026-12-06 — fish and bash completion scripts fail in ways only an interactive shell shows](2026-12-06-completion-scripts-quote-and-test-interactively.md)
- [2026-12-14 — DeepSeek Harness refuses every nixpkgs node; the nodejs.org tarball boots](2026-12-14-dsh-needs-the-nodejs-org-tarball.md)
- [2026-12-14 — dsh's Settings UI writes the same cordis.patch.yml a nix symlink would freeze](2026-12-14-dsh-patch-is-the-read-only-seam.md)
- [2026-12-14 — dsh has no TUI app; the terminal UI is a third-party plugin, and only one works on rc.2](2026-12-14-dsh-tui-is-a-third-party-plugin.md)
- [2026-12-15 — The nix-darwin system python3 has no Pillow, and nix-shell has no nixpkgs in its search path](2026-12-15-pillow-not-in-the-system-python.md)
- [2026-12-15 — The routing evals are one model sample per case, so a lone FAIL is noise, not a regression](2026-12-15-routing-evals-are-single-sample.md)
- [2026-12-15 — mem dies with an f-string SyntaxError in the agent's bash shell](2026-12-15-mem-fails-under-bash-tool-shell.md)
- [2026-12-15 — macOS curl fails with 'cert already in hash table' against some TLS hosts](2026-12-15-curl-tls-cert-already-in-hash-table.md)
- [2026-12-16 — TCC and Login Items blame the launchd job's root executable, not the script](2026-12-16-tcc-login-items-blame-launchd-root-executable.md)
- [2026-12-16 — Login Items names legacy daemons from the executable basename and its file icon; BTM caches the path per label](2026-12-16-login-items-legacy-name-icon-and-btm-path-cache.md)
- [2026-12-18 — App Management denies in-place writes from the sync app's rsync; swap whole bundles instead](2026-12-18-app-management-denies-child-rsync.md)
- [2026-12-18 — Swift JSONEncoder dictionary key order breaks provider prompt caches](2026-12-18-swift-jsonencoder-key-order-breaks-prompt-cache.md)
- [2026-12-18 — Safari 27 removed Develop → Disable JavaScript](2026-12-18-safari-27-javascript-toggle.md)
- [2026-12-20 — Deep Infra's prompt cache is keyed by reasoning_effort](2026-12-20-deepinfra-cache-keyed-by-reasoning-effort.md)
- [2026-12-20 — OpenCode compaction requests need plugins on both context and compaction hooks](2026-12-20-opencode-compaction-needs-both-hooks.md)
- [2026-12-20 — BSD stat is shadowed by GNU stat on PATH; use /usr/bin/stat](2026-12-20-bsd-stat-shadowed-by-gnu-coreutils.md)
- [2026-12-20 — config is a fish alias; bash and zsh need git --git-dir/--work-tree](2026-12-20-config-alias-is-fish-only.md)
- [2026-12-20 — A pre-push hook exports GIT_DIR, so tests that call git can clobber the real repo](2026-12-20-pre-push-hook-exports-git-dir.md)
- [2026-12-21 — Deep Infra's prompt cache is keyed by max_tokens too](2026-12-21-deepinfra-cache-keyed-by-max-tokens.md)
- [2026-12-21 — OpenCode's session.generate runs only the generate hook, not context](2026-12-21-opencode-generate-has-its-own-hook.md)
- [2026-12-21 — OpenCode Desktop trusts GUI plugins by content hash, so edits need a restart and a trust prompt](2026-12-21-opencode-desktop-plugin-trust-content-hash.md)
- [2026-12-21 — gitleaks 8.30.1's `protect --staged` alias scans nothing](2026-12-21-gitleaks-protect-staged-scans-nothing.md)
- [2026-12-22 — macOS path_helper puts /usr/bin ahead of Nix profiles in login bash](2026-12-22-login-shell-path-helper-nix-paths.md)
- [2026-12-22 — fish 4.9 waits for background compound commands, and `$$` is not its pid](2026-12-22-fish-background-compound-jobs-wait.md)
- [2026-12-24 — DST on macOS needs an SDL mapping and a Steam launch-option wrapper](2026-12-24-dst-mac-controller-sdl-mapping.md)
