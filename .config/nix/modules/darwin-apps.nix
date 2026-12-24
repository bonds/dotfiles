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

  # Login Items renders a legacy daemon's icon from the executable file's own
  # icon (NSWorkspace iconForFile on the executable — not the enclosing bundle),
  # and labels it by the executable's basename.  Nix strips xattrs from the
  # store, so the custom icon is applied to the *copies* in ~/Applications
  # (user agents, via the sync app) and /usr/local/libexec/NixServices (system
  # daemons, via activation).
  mkIconRf = name: icns:
    pkgs.runCommand "icon-rf-${lib.replaceStrings [" " "."] ["-" ""] name}" {
      nativeBuildInputs = [pkgs.python3];
    } ''
      ${pkgs.python3}/bin/python3 ${../pkgs/launcher/mk-rf.py} ${icns} $out
    '';
  setIconScript = ../pkgs/launcher/set-icon-xattr.py;

  # Launcher apps staged into ~/Applications/Home Manager Apps by the sync app.
  userApps = {
    "Mem.app" = {
      exec = "Mem";
      icon = ./overlays/icons/mem-icon.icns;
    };
    "Photos Backup.app" = {
      exec = "Photos Backup";
      icon = ./overlays/icons/photos-backup-icon.icns;
    };
    "Nix Prune Generations.app" = {
      exec = "Nix Prune Generations";
      icon = ./overlays/icons/prune-icon.icns;
    };
    "Hermes Backend.app" = {
      exec = "Hermes Backend";
      icon = ./overlays/hermes-icon.icns;
    };
    "VU Client.app" = {
      exec = "VU Client";
      icon = ./overlays/icons/vu-icon.icns;
    };
    "VU Server.app" = {
      exec = "VU Server";
      icon = ./overlays/icons/vu-icon.icns;
    };
    "Syncthing.app" = {
      exec = "Syncthing";
      icon = ./overlays/syncthing-icon.icns;
    };
    "Nix Apps.app" = {
      exec = "Nix Apps";
      icon = ./overlays/nix-apps-icon.icns;
    };
  };
  userAppRfs = lib.mapAttrs (_: d: mkIconRf "user-${d.exec}" d.icon) userApps;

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
    changed=0
    failed=0
    tmpRoot="$target/.nix-apps-tmp"
    oldRoot="$target/.nix-apps-old"
    rm -rf "$tmpRoot" "$oldRoot"
    mkdir -p "$tmpRoot" "$oldRoot"

    # Replace an app bundle by copying it fresh and swapping it into place,
    # instead of rsync-ing into the existing bundle.  macOS App Management
    # (kTCCServiceSystemPolicyAppBundles) denies in-place writes into
    # Developer-ID-signed bundles (Osaurus.app, Zen.app) with "Operation not
    # permitted" on mkstemp, and TCC attributes the write to the child binary
    # (rsync), not to Nix Apps.app, so granting the staging app does not help.
    # Creating a bundle and renaming/deleting whole bundles is allowed, so
    # build the new copy under tmpRoot and swap it in.  Also never let one
    # failed app abort the rest of the sync or delete Nix Apps.app itself.
    sync_app() {
      name="$1"
      src="$2"
      dst="$target/$name"
      if [ -d "$dst" ] && [ -z "$(${pkgs.rsync}/bin/rsync -n -i --recursive --links --checksum --exclude='Icon?' "$src/" "$dst/")" ]; then
        return 0
      fi
      tmp="$tmpRoot/$name"
      old="$oldRoot/$name"
      rm -rf "$tmp"
      /usr/bin/ditto "$src" "$tmp" || return 1
      /bin/chmod -R u+w "$tmp"
      # Preserve the Finder custom-icon file (Icon\r) and the bundle-level
      # FinderInfo xattr: setIcon writes them inside the bundle, which for a
      # notarized app would need the App Management grant on every update.
      if [ -e "$dst/Icon"$'\r' ]; then
        /bin/cp "$dst/Icon"$'\r' "$tmp/Icon"$'\r' || true
      fi
      if /usr/bin/xattr -p com.apple.FinderInfo "$dst" >/dev/null 2>&1; then
        /usr/bin/xattr -wx com.apple.FinderInfo \
          "$(/usr/bin/xattr -px com.apple.FinderInfo "$dst" | tr -d ' \n')" "$tmp" || true
      fi
      if [ -e "$dst" ]; then
        /bin/mv "$dst" "$old" || return 1
      fi
      if ! /bin/mv "$tmp" "$dst"; then
        [ -e "$old" ] && /bin/mv "$old" "$dst" || true
        return 1
      fi
      /bin/rm -rf "$old"
      changed=1
      return 0
    }

    for link in "$appsEnv/Applications"/*.app; do
      [ -e "$link" ] || continue
      name="$(basename "$link")"
      [ "$name" = "Nix Apps.app" ] && continue
      sync_app "$name" "$(${pkgs.coreutils}/bin/readlink -f "$link")" || failed=1
    done
    sync_app "Nix Apps.app" "$selfApp" || failed=1

    # Remove apps no longer in the home-manager apps env.
    for entry in "$target"/*.app; do
      [ -e "$entry" ] || continue
      name="$(basename "$entry")"
      [ "$name" = "Nix Apps.app" ] && continue
      if [ ! -e "$appsEnv/Applications/$name" ]; then
        if /bin/mv "$entry" "$oldRoot/$name" 2>/dev/null && /bin/rm -rf "$oldRoot/$name"; then
          changed=1
        else
          failed=1
        fi
      fi
    done
    rm -rf "$tmpRoot" "$oldRoot"

    # Custom icon on each launcher executable (Login Items uses the executable's
    # own icon, not the enclosing bundle's).
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: d: ''
        exec_path="$target/${name}/Contents/MacOS/${d.exec}"
        if [ -e "$exec_path" ] && ! /usr/bin/xattr -p com.apple.ResourceFork "$exec_path" >/dev/null 2>&1; then
          ${pkgs.python3}/bin/python3 ${setIconScript} ${userAppRfs.${name}} "$exec_path" \
            || echo "nix-apps-sync: icon not applied to $exec_path" >&2
        fi
      '')
      userApps)}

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

    # Steam is Valve's bootstrapper, which downloads the real client into
    # ~/Library/Application Support/Steam and can update itself in place. A
    # read-only store copy can't self-update, and the Home Manager sync would
    # overwrite the self-updated copy whenever checksums differ — so, like
    # Secretive, it lives as a real copy in /Applications and is refreshed only
    # when the pinned store path changes.
    steamStoreApp="${pkgs.steam}/Applications/Steam.app"
    steamApp="/Applications/Steam.app"
    steamMarker="$stateDir/steam-source"
    if [ -d "$steamStoreApp" ] \
      && { [ ! -d "$steamApp" ] || [ "$(cat "$steamMarker" 2>/dev/null || true)" != "$steamStoreApp" ]; }; then
      if [ -e "$steamApp" ]; then
        /bin/chmod -R u+w "$steamApp" || true
        /bin/rm -rf "$steamApp" || true
      fi
      if /usr/bin/ditto "$steamStoreApp" "$steamApp"; then
        # ditto preserves the read-only store mode; Steam updates itself in place.
        /bin/chmod -R u+w "$steamApp" || true
        echo "$steamStoreApp" > "$steamMarker"
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$steamApp" || true
      else
        echo "steam: could not copy $steamStoreApp to $steamApp" >&2
      fi
    fi

    # The user agents now point at these stable ~/Applications copies; restart
    # the long-running ones when an app actually changed so an update takes
    # effect without a logout.
    if [ "$changed" = "1" ]; then
      for agent in org.nixos.syncthing org.nixos.hermes org.nixos.vu-client org.nixos.vu-server; do
        /bin/launchctl bootout "gui/$UID/$agent" >/dev/null 2>&1 || true
        /bin/sleep 1
        /bin/launchctl bootstrap "gui/$UID" "$HOME/Library/LaunchAgents/$agent.plist" >/dev/null 2>&1 || true
      done
    fi

    if [ "$failed" != 0 ]; then
      echo "nix-apps-sync: one or more app copies failed (App Management grant missing for Nix Apps.app?)" >&2
      exit 1
    fi
  '';

  activateSystemScript = config.launchd.daemons.activate-system.command;
  activateAgenixScript = config.launchd.daemons.activate-agenix.command;

  # Only the keychain-unlock pipeline still needs a shell script; every other
  # daemon points the launcher app straight at its store-path binary (the
  # launcher's own wait-for-target loop replaces /bin/wait4path).
  helperScripts = {
    nix-store-unlock = pkgs.writeScript "nix-store-unlock" ''
      #!/bin/sh
      /usr/bin/security find-generic-password -a "Nix Store" -s "Nix Store" -w \
        | /usr/sbin/diskutil apfs unlockVolume "Nix Store" -mountpoint "/nix" -stdinpassphrase
    '';
  };
  helperDir = "/usr/local/libexec";
  # System daemons must run before /nix is mounted, so their launcher apps live
  # outside the nix store (installed by activation; not an Applications dir, so
  # writing them triggers no App Management prompt).
  servicesDir = "/usr/local/libexec/NixServices";
  systemAppDefs = {
    "Nix Daemon.app" = {
      app = pkgs.nix-daemon-app;
      exec = "Nix Daemon";
      icon = ./overlays/icons/nix-daemon-icon.icns;
    };
    "Nix GC.app" = {
      app = pkgs.nix-gc-app;
      exec = "Nix GC";
      icon = ./overlays/icons/nix-gc-icon.icns;
    };
    "Nix Activate.app" = {
      app = pkgs.nix-activate-system-app;
      exec = "Nix Activate";
      icon = ./overlays/icons/nix-activate-icon.icns;
    };
    "Nix Secrets.app" = {
      app = pkgs.nix-activate-agenix-app;
      exec = "Nix Secrets";
      icon = ./overlays/icons/nix-secrets-icon.icns;
    };
    "Nix Store Unlock.app" = {
      app = pkgs.nix-store-unlock-app;
      exec = "Nix Store Unlock";
      icon = ./overlays/icons/nix-unlock-icon.icns;
    };
    "Lix Hook.app" = {
      app = pkgs.nix-lix-hook-app;
      exec = "Lix Hook";
      icon = ./overlays/icons/lix-hook-icon.icns;
    };
  };
  systemAppRfs = lib.mapAttrs (_: d: mkIconRf "sys-${d.exec}" d.icon) systemAppDefs;
  gcOptions = lib.optionals (config.nix.gc.options != "") (lib.filter (s: s != "") (lib.splitString " " config.nix.gc.options));
in {
  # --- system daemons: launcher apps, no /bin/sh wrapper ----------------------
  launchd.daemons.nix-daemon = {
    command = lib.mkForce "";
    serviceConfig.ProgramArguments = lib.mkForce [
      "${servicesDir}/Nix Daemon.app/Contents/MacOS/Nix Daemon"
      "${config.nix.package}/bin/nix-daemon"
    ];
  };
  launchd.daemons.nix-gc = {
    command = lib.mkForce "";
    serviceConfig.ProgramArguments = lib.mkForce (
      [
        "${servicesDir}/Nix GC.app/Contents/MacOS/Nix GC"
        "${config.nix.package}/bin/nix-collect-garbage"
      ]
      ++ gcOptions
    );
  };
  launchd.daemons.activate-system = {
    serviceConfig.ProgramArguments = lib.mkForce [
      "${servicesDir}/Nix Activate.app/Contents/MacOS/Nix Activate"
      "${activateSystemScript}"
    ];
  };
  launchd.daemons.activate-agenix = {
    serviceConfig.ProgramArguments = lib.mkForce [
      "${servicesDir}/Nix Secrets.app/Contents/MacOS/Nix Secrets"
      "${activateAgenixScript}"
    ];
  };

  # Install the helpers and launcher apps before the launchd activation section
  # (extraActivation runs before launchd in activation-scripts.nix) and rewrite
  # the two installer-owned daemons (darwin-store, lix nix-hook) that nix-darwin
  # does not manage.
  system.activationScripts.extraActivation.text = lib.mkAfter ''
    mkdir -p ${helperDir} ${servicesDir}
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: script: ''
        install -m755 ${script} ${helperDir}/${name}
      '')
      helperScripts)}
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: d: ''
        target=${servicesDir}/"${name}"
        if [ -e "$target" ]; then
          /bin/chmod -R u+w "$target" || true
          /bin/rm -rf "$target" || true
        fi
        /usr/bin/ditto "${d.app}/Applications/${name}" "$target"
        ${pkgs.python3}/bin/python3 ${setIconScript} ${systemAppRfs.${name}} \
          "$target/Contents/MacOS/${d.exec}" || true
      '')
      systemAppDefs)}
  '';

  system.activationScripts.postActivation.text = lib.mkAfter ''
    # nix-darwin does not delete LaunchAgents removed from the config; drop the
    # old mem-nightly/mem-recheck plists now that they share one mem agent.
    scott_uid=$(id -u -- scott)
    for stale in org.nixos.mem-nightly org.nixos.mem-recheck org.nixos.hermes-backend org.nixos.photos-backup org.nixos.prune-generations org.nixos.vuclient org.nixos.vuserver org.nixos.nix-apps-sync; do
      if [ -f "${userHome}/Library/LaunchAgents/$stale.plist" ]; then
        launchctl asuser "$scott_uid" sudo --user=scott -- \
          launchctl unload "${userHome}/Library/LaunchAgents/$stale.plist" 2>/dev/null || true
        sudo --user=scott -- rm -f "${userHome}/Library/LaunchAgents/$stale.plist" || true
      fi
    done

    # The installer-created daemons are not managed by nix-darwin's launchd
    # module; rewrite their ProgramArguments so Login Items names them instead
    # of "sh".  Effective on next boot.
    if [ -f /Library/LaunchDaemons/org.nixos.darwin-store.plist ]; then
      /usr/libexec/PlistBuddy -c "Delete :ProgramArguments" \
        /Library/LaunchDaemons/org.nixos.darwin-store.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments array" \
        /Library/LaunchDaemons/org.nixos.darwin-store.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments:0 string ${servicesDir}/Nix Store Unlock.app/Contents/MacOS/Nix Store Unlock" \
        /Library/LaunchDaemons/org.nixos.darwin-store.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments:1 string ${helperDir}/nix-store-unlock" \
        /Library/LaunchDaemons/org.nixos.darwin-store.plist >/dev/null 2>&1 || true
    fi
    if [ -f /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist ]; then
      /usr/libexec/PlistBuddy -c "Delete :ProgramArguments" \
        /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments array" \
        /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments:0 string ${servicesDir}/Lix Hook.app/Contents/MacOS/Lix Hook" \
        /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments:1 string /nix/lix-installer" \
        /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :ProgramArguments:2 string repair" \
        /Library/LaunchDaemons/systems.lix.nix-installer.nix-hook.plist >/dev/null 2>&1 || true
    fi
  '';

  # --- user agents: stable ~/Applications copies, no /bin/sh ------------------
  launchd.user.agents = {
    syncthing = {
      serviceConfig = {
        Label = "org.nixos.syncthing";
        ProgramArguments = [
          "${userHome}/Applications/Home Manager Apps/Syncthing.app/Contents/MacOS/Syncthing"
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
        Label = "org.nixos.hermes";
        ProgramArguments = ["${userHome}/Applications/Home Manager Apps/Hermes Backend.app/Contents/MacOS/Hermes Backend"] ++ hm.launchd.agents.hermes-backend.config.ProgramArguments;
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
        Label = "org.nixos.nix-apps";
        ProgramArguments = [
          "${userHome}/Applications/Home Manager Apps/Nix Apps.app/Contents/MacOS/Nix Apps"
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
