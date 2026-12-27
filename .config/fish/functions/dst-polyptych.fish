function dst-polyptych --description "Launch Don't Starve Together through polyptych's game relay"
    # Prefer the stably signed local app bundle: macOS TCC (Screen Recording
    # and Local Network) remembers grants for that identity/path, while the
    # ad-hoc-signed Nix store bundle changes path on every rebuild.
    set -l app $HOME/src/bonds/polyptych/.build/polyptych.app
    if test -d "$app"
        open -n -a "$app" --args game $argv
    else if command -q polyptych
        command polyptych game $argv
    else
        echo "dst-polyptych: no signed app at $app and no polyptych on PATH" >&2
        return 1
    end
end
