{
  lib,
  pkgs,
  ...
}: let
  # Bash-callable `nr` shim on the profile PATH (which agent tool shells
  # inherit; they do not get fish's ~/bin). Non-interactive fish makes `nr`
  # re-exec into tmux session `nr-build`, same as `fish -c 'nr'`. Interactive
  # fish still resolves the `nr` function first.
  nrShim = pkgs.writeShellScriptBin "nr" ''
    exec ${pkgs.fish}/bin/fish -c 'nr $argv' -- "$@"
  '';

  # `mem` lives in ~/bin, which agent tool shells do not get either; AGENTS.md
  # and the harness prompts tell agents to run it directly.
  memShim = pkgs.writeShellScriptBin "mem" ''
    exec "$HOME/bin/mem" "$@"
  '';
in {
  home.stateVersion = "26.05";

  # Repair home-manager's own links right after each activation.
  #
  # HM re-links every managed path on each run, but it does not remove a
  # DIRECTORY symlink when a path changes from one whole-dir symlink to
  # per-file links. That leaves the path resolving into an old generation (and
  # dangling once it is collected) — it is how pi ended up seeing every skill
  # twice ("[Skill conflicts]"): ~/.pi/agent/skills stayed a symlink after the
  # switch to per-skill links. See bin/hm-links for the full story.
  #
  # Cheap (a few hundred stat calls), idempotent, and only ever repoints a
  # symlink at the current generation. `hm-links` (no args) audits; `--scan`
  # also hunts for orphan links the current generation no longer manages.
  home.activation.hmLinks = lib.hm.dag.entryAfter ["linkGeneration"] ''
    if [ -x "$HOME/bin/hm-links" ]; then
      # $newGenPath, not the current-home gcroot: home-manager re-points the
      # gcroot at the very END of activation (nix-store --add-root), so
      # reading it here would resolve to the PREVIOUS generation and the
      # "repair" would undo linkNewGen.
      ${pkgs.bash}/bin/bash "$HOME/bin/hm-links" --fix --quiet --generation "$newGenPath" || true
    fi
  '';

  imports = [
    ./ghostty.nix
    ./tmux.nix
    ./what-changed.nix
  ];

  # macOS /usr/bin/curl is built against LibreSSL 3.3.6, which aborts with
  # `error:0BFFF065:x509 certificate routines:CRYPTO_internal:cert already in
  # hash table` when a server repeats a cert in its TLS chain (seen on
  # ggr.com). ~/.nix-profile/bin precedes /usr/bin in PATH, so the nixpkgs
  # curl (OpenSSL) shadows it. Linux curl is fine — no override there.
  home.packages = [nrShim memShim] ++ lib.optional pkgs.stdenv.hostPlatform.isDarwin pkgs.curl;

  # fish loads ~/.config/fish/completions/mem.fish by itself; bash needs one
  # line. Linux runs Home Manager's bash 5, which takes programs.bash. On
  # Darwin the interactive `bash` people reach for is Apple's 3.2, and HM's
  # generated .bashrc uses 4.x syntax (`[[ -v ]]`, globstar) that aborts
  # sourcing at the first error — so macOS gets a minimal 3.2-safe file.
  programs.bash = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    enable = true;
    initExtra = ''
      [ -r "$HOME/.config/bash/completions/mem.bash" ] && . "$HOME/.config/bash/completions/mem.bash"
    '';
  };
  home.file.".bashrc" = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
    text = ''
      [ -r "$HOME/.config/bash/completions/mem.bash" ] && . "$HOME/.config/bash/completions/mem.bash"
    '';
  };
  # macOS login shells source /etc/profile, whose path_helper reorders PATH
  # ahead of the Nix profile directories; both bash and sh read these files.
  home.file.".bash_profile" = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
    source = ./bash-profile.sh;
  };
  home.file.".profile" = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
    source = ./bash-profile.sh;
  };

  programs.what-changed = {
    enable = true;
    settings = {
      backend = "openai";
      host = "http://sophrosyne.taileafac.ts.net:8080";
      model = "qwen2.5-7b";
      timeout = 240;
      maxInputBytes = 4000;
    };
  };
}
