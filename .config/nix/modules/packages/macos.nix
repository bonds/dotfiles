{
  pkgs,
  pkgs-unstable,
  inputs,
  ...
}: let
  # pi keeps its whole agent dir (settings, auth, extensions, npm, tmp) in one
  # place and has no XDG support of its own: PI_CODING_AGENT_DIR is the only
  # switch. Sessions are separable via PI_CODING_AGENT_SESSION_DIR, so config
  # goes to XDG_CONFIG_HOME/pi and the JSONL transcripts to
  # XDG_DATA_HOME/pi/sessions.
  #
  # These variables are set HERE, not in the shell environment: OMP is a pi
  # fork and also honours PI_CODING_AGENT_DIR, so a global value would make
  # OMP read pi's config tree (and disable OMP's own XDG data/state/cache
  # split). The wrapper scopes them to pi.
  pi = pkgs.writeShellScriptBin "pi" ''
    export XDG_CONFIG_HOME="''${XDG_CONFIG_HOME:-''$HOME/.config}"
    export XDG_DATA_HOME="''${XDG_DATA_HOME:-''$HOME/.local/share}"
    export PI_CODING_AGENT_DIR="$XDG_CONFIG_HOME/pi"
    export PI_CODING_AGENT_SESSION_DIR="$XDG_DATA_HOME/pi/sessions"
    exec ${inputs.pi.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/pi "$@"
  '';
in {
  environment.systemPackages = with pkgs; [
    age-plugin-yubikey # age encryption with YubiKey support
    angband # best cli game ever
    bun # javascript runtime
    caffeine # don't go to sleep
    clamav # antivirus
    cloc # count lines of code
    coconutbattery # battery health monitor
    colima # docker for mac
    coreutils # for timeout for athome script
    cowsay # cli to print stuff with a pic of a cow saying it
    pkgs-unstable.crush # Charm's terminal coding agent (unstable: nixos-26.05 carries 0.70.0, upstream is 0.99.0)
    delta # git delta syntax highlighter
    docker # docker
    duti # set default file handlers for macOS
    flux # blue light filter for sleep
    fortune # random quotes
    google-cloud-sdk # google cloud CLI and friends
    hugo # blog engine
    ice-bar # menu bar organizer
    idris2Packages.idris2Lsp # language service provider for idris2
    idris2Packages.pack # packages manager for idris2
    inputs.neocode.packages.${pkgs.stdenv.hostPlatform.system}.default # Native macOS SwiftUI client for OpenCode (community, flake, nr --update)
    pi # Pi coding agent (earendil-works/pi, flake input) wrapped for XDG dirs
    inputs.polyptych.packages.${pkgs.stdenv.hostPlatform.system}.default # spanned fullscreen video player
    jujutsu # git alternative
    lagrange # gemini protocol client
    libreoffice-bin # office suite
    lima # vms for mac
    mpv # minimalist media player
    mtr # better traceroute
    nh # nix helper for rebuilds and garbage collection (darwin, no programs.nh module)
    nodejs # needed for hihello development
    opencode # AI coding agent (V2 CLI, npm-tarball overlay, nr --update)
    opencode-desktop # OpenCode desktop app (V2 line since 2.2.5; overlay strips its auto-updater)
    # GUI .app bundles (daisydisk, ghosttile, osaurus, openfang-desktop,
    # zen-browser, orca-ade) are NOT here — they are home.packages entries so
    # nix-darwin's stager does not copy them to /Applications/Nix Apps and
    # re-register stale store paths with LaunchServices (AGENTS.md §B). See
    # modules/home/macos-apps.nix (and modules/home/orca.nix). Hermes Desktop
    # is likewise a home.packages entry in modules/home/hermes-desktop-app.nix.
    pkgs-unstable.openspec # Fission-AI spec-driven development CLI (unstable tracks @latest that the Hermes openspec skills expect)
    openssh # macos ssh doesn't come with resident ssh support
    passage # age-based password manager
    (pkgs.callPackage ../../pkgs/raven {}) # AI-native CLI agent (EverMind-AI Raven)
    (python3.withPackages (p:
      with p; [
        python-kasa # control TP-Link smart home devices
        pillow # image processing for screenshots; the system python3 has no third-party modules otherwise
      ]))
    rage # encryption tool (age alternative)
    rustup # rust installer
    syncthing # peer-to-peer file synchronization
    sleepwatcher # run commands on sleep/wake (sleep-eject + wake-remount hooks)
    tailscale # tailnet CLI
    the-powder-toy # physics simulation game
    typescript # javascript dialect
    utm # virtual machine manager for macOS
    whisper-cpp # cli tool for converting audio to text
    xclip # for copying from terminal to clipboard
    yt-dlp # download videos from YouTube and more
  ];
}
