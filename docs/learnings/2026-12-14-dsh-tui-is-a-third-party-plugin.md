# dsh has no TUI app; the terminal UI is a third-party plugin, and only one works on rc.2

**Date:** 2026-12-14

## Symptom

`dsh tui` fails with `dsh: profile "tui" does not exist; create it with 'dsh plugin --profile tui add <package>'`, and `dsh --profile tui --from-default-profile tui` fails with `unknown default profile "tui"; expected one of "acp", "cua-mcp", "headless", "sdk", "sdk-minimal", "sdk-preset", "web"`.

After installing `@aiwayds/dsh-tui-pi` (peer range `>=0.3.0-rc.1 <0.4.0`, so it installs on 0.3.0-rc.2) the profile boots but draws only a header:

```
─ 📁 ~/src/bonds/palimpsest ─────────────────────────
────────────────────────────────────────────────────
hello
```

Typing renders, Enter does nothing, `/` opens no menu. `stty -a < /dev/ttysNNN` on the pane shows `icanon` and `echo` still set: the app never entered raw mode, so the characters are tty echo and no input loop ever mounted.

## Cause

dsh ships only `cli`, `web`, `desktop` and `desktop-host` apps — there is no `apps/tui` in the repo, no `@deepseek-ai/dsh-tui` package, and no `tui` template, even though `dsh --help` still shows `dsh --profile tui` examples. A TUI is a third-party app plugin installed into a `tui` profile.

Two independent failure modes then apply:

1. **Version gate.** dsh enforces each plugin's declared peer range against the runtime. `@deepseek-harness-tui/dsh-tui@0.21.2` caps at `0.3.0-rc.1` and `dsh-oc-tui` at `<0.3.0-0`, so both are refused on `0.3.0-rc.2` until an exact-version exemption is granted.
2. **Host closure resolution.** A third-party plugin that imports `@deepseek-ai/dsh-*` directly (rather than through the host's import map) cannot resolve them from `<profile>/node_modules`, because the host lives in the npx cache at `~/.npm/_npx/<hash>/node_modules` — off Node's walk-up path from the profile. `dsh-app-boot` supports this via `linkedProfileRoots()` (external symlinks under the profile's `node_modules` become resolution roots), but nothing creates them for an npx-hosted install.

`@aiwayds/dsh-tui-pi` hits (2): its own launcher reports `not resolvable from the mounted plugin at all` for eleven host packages. Symlinking the npx `@deepseek-ai/*` closure into the profile satisfies the preflight, but the app still mounts no editor — the raw-mode evidence above.

## Fix

Use `@deepseek-harness-tui/dsh-tui` (the most downloaded of the three) and grant the exemption dsh asks for:

```sh
dsh plugin --profile tui allow-version @deepseek-harness-tui/dsh-tui@0.21.2 \
  --dsh-version 0.3.0-rc.2 --accept-risk
dsh plugin --profile tui add @deepseek-harness-tui/dsh-tui
dsh tui
```

It boots with raw mode on and answers through the `--patch`-injected Deep Infra route; the footer confirms `deepseek-ai/DeepSeek-V4.1-Flash-1017`. First launch shows a four-step onboarding wizard that looks for `DEEPSEEK_API_KEY` and the DSH credential store — `Esc` skips it, and the provider declared in the nix patch is already in use.

It warns that the engine (rc.2) is newer than the rc.1 it was validated against. Downgrade with `npm i -g @deepseek-ai/dsh@0.3.0-rc.1` if that matters.

Verify a TUI is actually live, not just drawn: `stty -a < <pane tty>` must show `-icanon -echo`.
