# OpenCode Desktop trusts GUI plugins by content hash, so edits need a restart and a trust prompt

**Date:** 2026-12-21

## Symptom

After editing a file under `.config/opencode/plugins/composer-prediction/` and
running `nr`, OpenCode Desktop still behaved like the old plugin was loaded — no
ghost-text predictions from the updated GUI half — even though the server log
showed the plugin entrypoint loading. The Desktop side only picked up the new
code after quitting and reopening the app and accepting a fresh trust prompt.

## Cause

OpenCode Desktop's GUI plugin boot trusts a plugin by a **content hash** of its
whole folder, not by path. The record lives in the `plugin_trust` table
(`id TEXT PRIMARY KEY, sha256 TEXT NOT NULL, trusted_at INTEGER NOT NULL`) of
`~/Library/Application Support/rune-opencode.stable/opencode.sqlite`. The hash
is SHA-256 over the sorted plugin files, each fed as
`relative/path\0file-bytes\0` (relative to the plugin folder, no absolute
directory prefix). Editing any file in the folder — `index.ts`, `init.ts` or
`plugin.toml` — changes the hash, so the old trust record no longer matches.
The release build has no plugin hot reload: the running app keeps the old
trusted code until it restarts, and the new hash needs a new trust prompt.

The server plugin (`index.ts`) loading in the server log (`loading plugin id=…
entrypoint=file://…`) only proves the server half loaded; it says nothing about
whether Desktop trusted the GUI half (`init.ts` + `plugin.toml`).

## Fix

After editing a Desktop GUI plugin, run `nr`, quit and reopen OpenCode Desktop,
and accept the trust prompt. Then verify the trust record matches the current
folder:

```bash
sqlite3 "$HOME/Library/Application Support/rune-opencode.stable/opencode.sqlite" \
  "select id, sha256, trusted_at from plugin_trust;"
python3 - "$HOME/.config/opencode/plugins/composer-prediction" <<'PY'
import hashlib, pathlib, sys
root = pathlib.Path(sys.argv[1])
h = hashlib.sha256()
for p in sorted((q for q in root.rglob("*") if q.is_file()), key=lambda q: q.relative_to(root).as_posix()):
    h.update(p.relative_to(root).as_posix().encode())
    h.update(b"\0")
    h.update(p.read_bytes())
    h.update(b"\0")
print(h.hexdigest())
PY
```

If the hashes differ, Desktop is still running (or trusting) a stale copy:
restart it and accept the prompt. For `composer-prediction`, verify the server
side with the RPC call
(`opencode api post /api/rpc/composer-prediction/predict --param "location[directory]=$HOME" -d '{"input":{"sessionID":"<ses>"}}'`)
and the GUI side by observing ghost text after a clean turn or completed
compaction.
