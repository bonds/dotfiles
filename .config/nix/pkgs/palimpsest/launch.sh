#!/bin/bash
# Palimpsest launcher. Started by LaunchServices as the app bundle's
# CFBundleExecutable: make sure a PalEngine is listening on the socket, then
# exec the SwiftUI app so the process stays inside this bundle (and keeps its
# icon and identity in the Dock).
set -u

MACOS_DIR="$(cd "$(dirname "$0")" && pwd)"
export PATH="$HOME/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

SOCKET="${PAL_ENGINE_SOCKET:-/tmp/palimpsest.sock}"
export PAL_ENGINE_SOCKET="$SOCKET"

# DeepInfra key from agenix when the caller did not choose one. The engine
# falls back to its local probe when no key is readable.
if [ -z "${PAL_MODEL_KEY_FILE:-}" ]; then
  for candidate in /run/agenix/opencode-deepinfra /run/agenix/hermes-deepinfra; do
    if [ -r "$candidate" ]; then
      export PAL_MODEL_KEY_FILE="$candidate"
      break
    fi
  done
fi

# Exa web-search key: environment wins; otherwise the Pal-specific Keychain
# item, then the key Osaurus saved, so search works without a tunnel or a
# plaintext key in the repo.
if [ -z "${PAL_EXA_API_KEY:-}" ]; then
  for item in "dev.bonds.palimpsest.exa.api_key:exa" "ai.osaurus.search:exa.api_key"; do
    service="${item%%:*}"
    account="${item#*:}"
    if key="$(/usr/bin/security find-generic-password -s "$service" -a "$account" -w 2>/dev/null)" && [ -n "$key" ]; then
      export PAL_EXA_API_KEY="$key"
      break
    fi
  done
fi

if [ ! -S "$SOCKET" ]; then
  LOGDIR="$HOME/Library/Logs/Palimpsest"
  mkdir -p "$LOGDIR"
  ROOT="${PAL_ROOT:-$HOME}"
  nohup "$MACOS_DIR/PalEngine" --socket "$SOCKET" --root "$ROOT" \
    >>"$LOGDIR/engine.log" 2>&1 &
  for _ in $(seq 1 50); do
    [ -S "$SOCKET" ] && break
    sleep 0.1
  done
fi

exec "$MACOS_DIR/PalApp"
