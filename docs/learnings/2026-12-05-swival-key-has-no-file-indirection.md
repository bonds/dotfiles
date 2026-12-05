# swival has no `{file:…}` / `!command` for `api_key` — use a PATH wrapper, and env beats a CLI flag

## Symptom

`~/.config/swival/config.toml` (written by swival's first-run onboarding) held a
live Deep Infra key in plaintext:

```toml
[profiles.default]
provider = "generic"
model = "deepseek-ai/DeepSeek-V4.1-Flash-1017"
base_url = "https://api.deepinfra.com/"
api_key = "sk-di-…"          # plaintext, in an unmanaged, non-ignored directory
```

Every other harness here keeps its key out of its own config — opencode via
`settings.apiKey: "{file:/run/agenix/opencode-deepinfra}"`, pi via
`apiKey = "!/usr/bin/sed -n … /run/agenix/hermes-deepinfra"` — so the obvious
move was to copy that pattern. swival supports neither form.

## Cause

In swival's TOML, `api_key` is a plain string with **no indirection**: no
`{file:…}`, no `!command`, no `${ENV}` expansion (`config.py` validates it as
`str` and passes it straight through). The only alternative source is the
provider's environment variable, and which one depends on the provider:

```python
# agent.py, provider == "generic"
resolved_key = api_key or os.environ.get("OPENAI_API_KEY")
# provider == "google": GEMINI_API_KEY, then OPENAI_API_KEY
```

Two precedence rules decide the shape of the fix (`config.py`):

- `apply_config_to_args()` only fills a value the CLI left `_UNSET` — **CLI flags
  override config**, and they override *all* profiles.
- `_overlay_profile()`: a profile that omits `api_key` inherits the top-level
  one; an `api_key` present in a profile beats the env var.

So `--api-key` is the wrong lever: the wrapper would inject a Deep Infra key into
whatever profile is active, including a future `[profiles.openrouter]`. The env
var is right — only `generic`/`google` consult it, and a profile's own `api_key`
still wins over it.

## Fix

`bin/swival` — a `#!/bin/sh` PATH wrapper (`~/bin` precedes
`/run/current-system/sw/bin`) that exports `OPENAI_API_KEY` from the agenix
secret and execs the real binary:

```sh
KEY_FILE=/run/agenix/swival-deepinfra
if [ -z "${OPENAI_API_KEY:-}" ] && [ -r "$KEY_FILE" ]; then
    OPENAI_API_KEY=$(cat "$KEY_FILE"); export OPENAI_API_KEY
fi
exec "$real" "$@"
```

with the secret added like any other (`secrets.nix` recipients → `age.secrets` in
`hosts/accismus/configuration.nix` → `nr`). The secret holds the **bare** key
(the wrapper `cat`s it), so nothing needs to parse an env line.

- Keep `api_key` out of `config.toml`, and `.config/swival/` in `.gitignore`:
  onboarding rewrites that file, so it cannot be a read-only store symlink.
- The wrapper stays silent when the secret is absent, so it is harmless on a
  host that does not declare it.
- Cost: `OPENAI_API_KEY` is inherited by the subprocesses swival spawns (shell
  commands, MCP servers). Accepted trade — the alternative puts the key on disk
  permanently.
