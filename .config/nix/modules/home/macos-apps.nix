{
  pkgs,
  inputs,
  ...
}: let
  zenPolicies = import ./zen-policies.nix;
in {
  # macOS GUI .app bundles for accismus.
  #
  # These are home.packages (NOT environment.systemPackages).  All app bundles
  # (these plus the ones moved out of modules/packages/macos.nix) are staged
  # into ~/Applications/Home Manager Apps by the signed Nix Apps.app launchd
  # agent in modules/darwin-apps.nix — NOT by home-manager's copyApps (disabled)
  # or nix-darwin's /Applications/Nix Apps staging (disabled), because both run
  # as bash and trigger App Management prompts attributed to "bash".
  #
  # Custom icons for osaurus/Zen and the /Applications/Secretive.app copy also
  # live in Nix Apps.app's script for the same reason.
  home.packages = with pkgs; [
    daisydisk # disk usage visualizer
    (pkgs.callPackage ../../pkgs/ghosttile {}) # hide apps from Dock/Cmd+Tab (local package)
    osaurus # native macOS AI agent harness (binary overlay, nr --update)
    openfang-desktop # OpenFang desktop app (Tauri binary overlay, nr --update)
    zen-browser # firefox fork with vertical tabs (binary overlay, nr --update)
    # Raven: native window for the `raven web` page (Swift wrapper built here,
    # see pkgs/raven-desktop). Icon is baked in — the bundle is ad-hoc signed
    # (nothing notarized to invalidate), so no activation step is needed.
    raven-desktop
    # Signed .app wrapper for the Syncthing launchd agent (TCC/Login Items
    # identity). Also copied into Applications by Nix Apps.app.
    syncthing-app
    # Launcher apps for the other user launchd agents (Mem, Photos Backup,
    # Prune Generations, Hermes, VU Client/Server): proper Login Items names
    # and icons. Not user-launched themselves.
    mem-app
    photos-backup-app
    prune-generations-app
    hermes-backend-app
    vuclient-app
    vuserver-app
    # GUI apps moved out of environment.systemPackages so nix-darwin's
    # /Applications/Nix Apps stager can stay disabled.
    caffeine
    coconutbattery
    ice-bar
    lagrange
    libreoffice-bin
    mpv
    inputs.neocode.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.polyptych.packages.${pkgs.stdenv.hostPlatform.system}.default
    opencode-desktop
    utm
  ];

  # Zen enterprise policies via macOS managed preferences. The supported
  # mechanism is `defaults write app.zen-browser.zen <Key> <value>` (Zen issue
  # #12363: writing the .plist directly does NOT invalidate macOS's preferences
  # cache). home-manager's targets.darwin.defaults writer generates
  # `defaults import <domain> <plist>` from these attrs, which goes through the
  # `defaults` CLI and flushes the cache. `EnterprisePoliciesEnabled = true` is
  # the Firefox-family gate that makes Zen read this domain at all. The policy
  # set itself lives in the shared zen-policies.nix (also consumed by the Linux
  # wrapFirefox branch) — do NOT use programs.firefox here: its profile
  # management would risk taking over the owner's hand-built 2.1 GB profile
  # (AGENTS.md §B.1, "the profile trap").
  targets.darwin.defaults."app.zen-browser.zen" =
    {EnterprisePoliciesEnabled = true;}
    // zenPolicies;
}
