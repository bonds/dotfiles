{
  config,
  pkgs,
  lib,
  ...
}: let
  userHome = import ../lib/user-home.nix pkgs;
  hm = config.home-manager.users.scott;

  # Home-manager's syncthing module still computes the settings-merge script and
  # the run wrapper; we only replace the launchd jobs so the process identity is
  # the signed Syncthing.app bundle instead of /bin/sh or nix bash.
  syncthingWrapper = builtins.head hm.launchd.agents.syncthing.config.ProgramArguments;
  syncthingMerge = builtins.head hm.launchd.agents.syncthing-init.config.ProgramArguments;

  syncthingRun = pkgs.writeScript "syncthing-run" ''
    #!${pkgs.bash}/bin/bash
    set -e
    mkdir -p "$HOME/Library/Application Support/Syncthing" "$HOME/Library/Logs/Syncthing"
    chmod 700 "$HOME/Library/Application Support/Syncthing"
    # The merge script waits for the API and is idempotent; run it beside
    # syncthing so the separate syncthing-init login item disappears.
    "$2" &
    exec "$1"
  '';

  # All home-manager apps (minus nothing: the sync app itself is not in
  # home.packages) staged into ~/Applications/Home Manager Apps by the signed
  # Nix Apps.app below instead of by home-manager's bash copyApps activation.
  appsEnv = pkgs.buildEnv {
    name = "home-manager-applications";
    paths = hm.home.packages;
    pathsToLink = ["/Applications"];
  };

  syncApp = import ../lib/mkLauncherApp.nix {
    inherit lib;
    inherit (pkgs) mkDarwinPackage;
    name = "Nix Apps";
    bundleId = "com.ggr.nix-apps-sync";
    displayName = "Nix Apps";
    icon = ./overlays/nix-apps-icon.icns;
    description = "Stages nix-managed .app bundles into ~/Applications (App Management holder)";
  };

  # Moved verbatim from modules/home/macos-apps.nix so the App Management grant
  # belongs to Nix Apps.app, not to the activation's bash.
  osaurusIcon = ./overlays/osaurus/osaurus-icon.icns;
  zenIcon = ./zen-icon.icns;
  setOsaurusIconScript = pkgs.writeText "set-osaurus-icon.applescript" ''
    use framework "Cocoa"
    set appPath to "${userHome}/Applications/Home Manager Apps/osaurus.app"
    set iconPath to "${osaurusIcon}"
    set img to (current application's NSImage's alloc()'s initWithContentsOfFile:iconPath)
    current application's NSWorkspace's sharedWorkspace()'s setIcon:img forFile:appPath options:2
  '';
  setZenIconScript = pkgs.writeText "set-zen-icon.applescript" ''
    use framework "Cocoa"
    set appPath to "${userHome}/Applications/Home Manager Apps/Zen.app"
    set iconPath to "${zenIcon}"
    set img to (current application's NSImage's alloc()'s initWithContentsOfFile:iconPath)
    current application's NSWorkspace's sharedWorkspace()'s setIcon:img forFile:appPath options:2
  '';

  syncScript = pkgs.writeScript "nix-apps-sync" ''
    #!${pkgs.bash}/bin/bash
    set -e
    appsEnv="$1"
    selfApp="$2"
    target="$HOME/Applications/Home Manager Apps"
    mkdir -p "$target"

    # Icon? excludes the Finder custom-icon file Icon\r that NSWorkspace
    # setIcon creates inside a bundle; without it rsync --delete strips the
    # custom icon on every run.
    ${pkgs.rsync}/bin/rsync \
      --recursive --checksum --perms --links --copy-unsafe-links \
      --specials --delete --chmod=+w --exclude='Icon?' \
      "$appsEnv/Applications/" "$target/"

    # Keep the staging app itself visible in Applications too (deleted by the
    # rsync --delete above on every run).
    ${pkgs.rsync}/bin/rsync \
      --recursive --checksum --perms --links --copy-unsafe-links \
      --specials --delete --chmod=+w --exclude='Icon?' \
      "$selfApp" "$target/"

    # Only apply the custom icon when the bundle has none yet: setIcon writes
    # inside the app bundle, so repeating it on every login would need the
    # App Management grant every time.
    if [ -d "$target/osaurus.app" ] && [ ! -e "$target/osaurus.app/Icon"$'\r' ]; then
      /usr/bin/osascript "${setOsaurusIconScript}" || true
      [ -e "$target/osaurus.app/Icon"$'\r' ] \
        || echo "nix-apps-sync: osaurus icon not applied (App Management grant missing?)" >&2
    fi
    if [ -d "$target/Zen.app" ] && [ ! -e "$target/Zen.app/Icon"$'\r' ]; then
      /usr/bin/osascript "${setZenIconScript}" || true
      [ -e "$target/Zen.app/Icon"$'\r' ] \
        || echo "nix-apps-sync: Zen icon not applied (App Management grant missing?)" >&2
    fi

    # Secretive refuses to run outside /Applications (upstream #810/#77), so a
    # real copy lives there.  Skip when the marker already matches this store
    # path: rewriting an app bundle on every login would keep asking for App
    # Management.
    secretiveStoreApp="${pkgs.secretive}/Applications/Secretive.app"
    secretiveApp="/Applications/Secretive.app"
    stateDir="$HOME/Library/Application Support/nix-apps-sync"
    marker="$stateDir/secretive-source"
    mkdir -p "$stateDir"
    if [ -d "$secretiveStoreApp" ] \
      && { [ ! -d "$secretiveApp" ] || [ "$(cat "$marker" 2>/dev/null || true)" != "$secretiveStoreApp" ]; }; then
      if [ -e "$secretiveApp" ]; then
        /bin/chmod -R u+w "$secretiveApp" || true
        /bin/rm -rf "$secretiveApp" || true
      fi
      if /usr/bin/ditto "$secretiveStoreApp" "$secretiveApp"; then
        echo "$secretiveStoreApp" > "$marker"
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$secretiveApp" || true
      else
        echo "secretive: could not copy $secretiveStoreApp to $secretiveApp" >&2
      fi
    fi
  '';

  activateSystemScript = config.launchd.daemons.activate-system.command;
  activateAgenixScript = config.launchd.daemons.activate-agenix.command;

  # Stable, descriptive executables for the nix-darwin/lix launch daemons.
  # They must live outside /nix/store: darwin-store mounts /nix and the other
  # boot daemons run before /nix is necessarily mounted, which is why upstream
  # wraps them in `/bin/sh -c "wait4path ... && exec ..."` — the /bin/sh is
  # what shows up as "sh" in Login Items.  A script at /usr/local/libexec
  # keeps the wait4path logic but makes Background Task Management name the
  # job after the script instead of "sh".
  helperScripts = {
    nix-activate-system = pkgs.writeScript "nix-activate-system" ''
      #!/bin/sh
      /bin/wait4path /nix/store && exec ${activateSystemScript}
    '';
    nix-activate-agenix = pkgs.writeScript "nix-activate-agenix" ''
      #!/bin/sh
      /bin/wait4path /nix/store && exec ${activateAgenixScript}
    '';
    nix-daemon = pkgs.writeScript "nix-daemon" ''
      #!/bin/sh
      /bin/wait4path /nix/store && exec ${config.nix.package}/bin/nix-daemon
    '';
    nix-gc = pkgs.writeScript "nix-gc" ''
      #!/bin/sh
      /bin/wait4path /nix/store && exec ${config.nix.package}/bin/nix-collect-garbage ${config.nix.gc.options}
    '';
    nix-store-unlock = pkgs.writeScript "nix-store-unlock" ''
      #!/bin/sh
      /usr/bin/security find-generic-password -a "Nix Store" -s "Nix Store" -w \
        | /usr/sbin/diskutil apfs unlockVolume "Nix Store" -mountpoint "/nix" -stdinpassphrase
    '';
    nix-lix-hook = pkgs.writeScript "nix-lix-hook" ''
      #!/bin/sh
      /bin/wait4path /nix/lix-installer && exec /nix/lix-installer repair
    '';
  };
  helperDir = "/usr/local/libexec";
in {
  # --- system daemons: no /bin/sh wrapper ------------------------------------
  launchd.daemons.nix-daemon = {
    command = lib.mkForce "";
    serviceConfig.ProgramArguments = lib.mkForce ["${helperDir}/nix-daemon"];
  };
  launchd.daemons.nix-gc = {
    command = lib.mkForce "";
    serviceConfig.ProgramArguments = lib.mkForce ["${helperDir}/nix-gc"];
  };
  launchd.daemons.activate-system = {
    serviceConfig.ProgramArguments = lib.mkForce ["${helperDir}/nix-activate-system"];
  };
  launchd.daemons.activate-agenix = {
    serviceConfig.ProgramArguments = lib.mkForce ["${helperDir}/nix-activate-agenix"];
  };

  # Install the helpers before the launchd activation section (extraActivation
  # runs before launchd in activation-scripts.nix) and rewrite the two
  # installer-owned daemons (darwin-store, lix nix-hook) that nix-darwin does
  # not manage.
  system.activationScripts.extraActivation.text = lib.mkAfter ''
    mkdir -p ${helperDir}
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: script: ''
        install -m755 ${script} ${helperDir}/${name}
      '')
      helperScripts)}
  '';

  system.activationScripts.postActivation.text = lib.mkAfter ''
    # The installer-created daemons are not managed by nix-darwin's launchd
    # module; rewrite their ProgramArguments so Login Items names them instead
    # of "sh".  Effective on next boot.
    if [ -f /Library/LaunchDaemons/org.nixos.darwin-store.plist ]; then
      /usr/libexec/PlistBuddy -c "Delete :ProgramArguments" \
        /Library/LaunchDaemons/org.nixos.darwin-store.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments array" \
        /Library/LaunchDaemons/org.nixos.darwin-store.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments:0 string ${helperDir}/nix-store-unlock" \
        /Library/LaunchDaemons/org.nixos.darwin-store.plist >/dev/null 2>&1 || true
    fi
    if [ -f /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist ]; then
      /usr/libexec/PlistBuddy -c "Delete :ProgramArguments" \
        /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments array" \
        /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments:0 string ${helperDir}/nix-lix-hook" \
        /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist >/dev/null 2>&1 || true
    fi
  '';

  # --- user agents: named binaries / app bundles, no /bin/sh ------------------
  launchd.user.agents = {
    syncthing = {
      serviceConfig = {
        Label = "org.nixos.syncthing";
        ProgramArguments = [
          "${pkgs.syncthing-app}/Applications/Syncthing.app/Contents/MacOS/launcher"
          "${syncthingRun}"
          "${syncthingWrapper}"
          "${syncthingMerge}"
        ];
        KeepAlive = {
          Crashed = true;
          SuccessfulExit = false;
        };
        ProcessType = "Background";
        StandardOutPath = "${userHome}/Library/Logs/Syncthing/syncthing-stdout.log";
        StandardErrorPath = "${userHome}/Library/Logs/Syncthing/syncthing-stderr.log";
      };
    };

    hermes-backend = {
      serviceConfig = {
        Label = "org.nixos.hermes-backend";
        ProgramArguments = hm.launchd.agents.hermes-backend.config.ProgramArguments;
        EnvironmentVariables = hm.launchd.agents.hermes-backend.config.EnvironmentVariables;
        KeepAlive = true;
        RunAtLoad = true;
        ProcessType = "Background";
        ThrottleInterval = 5;
        WorkingDirectory = userHome;
        StandardOutPath = "${userHome}/Library/Logs/hermes-backend.log";
        StandardErrorPath = "${userHome}/Library/Logs/hermes-backend.err.log";
      };
    };

    nix-apps-sync = {
      serviceConfig = {
        Label = "org.nixos.nix-apps-sync";
        ProgramArguments = [
          "${syncApp}/Applications/Nix Apps.app/Contents/MacOS/launcher"
          "${syncScript}"
          "${appsEnv}"
          "${syncApp}/Applications/Nix Apps.app"
        ];
        RunAtLoad = true;
        ProcessType = "Background";
        StandardOutPath = "${userHome}/Library/Logs/nix-apps-sync.log";
        StandardErrorPath = "${userHome}/Library/Logs/nix-apps-sync.err.log";
      };
    };
  };

  # nix-darwin's app staging (root bash rsync into /Applications/Nix Apps) and
  # home-manager's copyApps are replaced by Nix Apps.app; disable both so no
  # bash process ever triggers an App Management prompt.
  system.activationScripts.applications.text = lib.mkForce "";
  system.checks.text = lib.mkForce "";
}
