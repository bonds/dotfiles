# Dispatcher for Don't Starve Together launched from Steam.
#
# Steam runs this with `%command%` as the target. When exactly the three
# physical displays polyptych is configured for are connected, launch the
# polyptych game relay in the foreground; otherwise fall back to the plain
# single-display wrapper.
#
# The default wrapper and display-matcher paths are substituted with Nix store
# paths when the package is built. The DST_* overrides are for tests and
# manual diagnostics.

wrapper="${DST_CONTROLLER_WRAPPER:-@WRAPPER@}"
matcher="${DST_DISPLAY_MATCH:-@MATCHER@}"
open_bin="${DST_OPEN:-/usr/bin/open}"
log_file="${DST_LAUNCH_LOG:-/tmp/dst-launch.log}"

log() {
    printf '%s dst-launch: %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$log_file" 2>/dev/null || true
}

if [ "$#" -lt 1 ] || [ -z "$1" ]; then
    echo "dst-launch: no command to run (use %command% in Steam launch options)" >&2
    exit 1
fi

if ! "$matcher" >/dev/null 2>&1; then
    log "displays do not match polyptych three-monitor set; plain borderless"
    exec "$wrapper" "$@"
fi

target="$1"
shift
orig_args=("$@")

resolve_target() {
    local target="$1"
    if [ -d "$target" ] && [[ "$target" == *.app ]]; then
        local exe
        exe=$(/usr/bin/defaults read "$target/Contents/Info" CFBundleExecutable 2>/dev/null || true)
        if [ -n "$exe" ] && [ -x "$target/Contents/MacOS/$exe" ]; then
            printf '%s\n' "$target/Contents/MacOS/$exe"
            return 0
        fi
    fi
    printf '%s\n' "$target"
}

exe=$(resolve_target "$target")

# Prefer the stably signed local bundle: macOS TCC remembers Screen Recording
# and Local Network grants for that identity/path, while the ad-hoc-signed Nix
# store bundle changes path on every rebuild.
app="${DST_POLYPTYCH_APP:-$HOME/src/bonds/polyptych/.build/polyptych.app}"

relay_args=(game)
if [ -x "$exe" ]; then
    relay_args+=(--dst-path "$exe")
fi
for arg in "${orig_args[@]}"; do
    relay_args+=(--dst-arg "$arg")
done

if [ -d "$app" ]; then
    open_args=(-n -W -a "$app")
    # LaunchServices starts the app with the launchd environment, not Steam's.
    # Preserve Steam's DYLD injection so the relay's DST child keeps it too.
    for var in DYLD_INSERT_LIBRARIES STEAM_DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH; do
        if [ -n "${!var-}" ]; then
            open_args+=(--env "$var=${!var}")
        fi
    done
    log "three-monitor match; relay via $app target=$exe args=${orig_args[*]:-}"
    exec "$open_bin" "${open_args[@]}" --args "${relay_args[@]}"
fi

if command -v polyptych >/dev/null 2>&1; then
    log "three-monitor match; relay via polyptych on PATH target=$exe args=${orig_args[*]:-}"
    exec polyptych "${relay_args[@]}"
fi

echo "dst-launch: three-monitor match but no polyptych app at $app and no polyptych on PATH" >&2
exit 1
