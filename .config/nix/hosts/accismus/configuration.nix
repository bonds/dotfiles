{
  pkgs,
  lib,
  inputs,
  vuserver,
  vuclient,
  ...
}: let
  userHome = import ../../lib/user-home.nix pkgs;
in {
  imports = [
    ../../modules/packages/macos.nix
    ../../modules/darwin-agents.nix
    ../../modules/darwin-apps.nix
  ];

  # vudials' module wraps these in `/bin/sh -c wait4path && exec ...`, which
  # Login Items lists as "sh"; run the binaries directly instead.
  launchd.user.agents.vuserver = {
    command = lib.mkForce "";
    serviceConfig.Label = lib.mkForce "org.nixos.vu-server";
    serviceConfig.ProgramArguments = lib.mkForce [
      "${userHome}/Applications/Home Manager Apps/VU Server.app/Contents/MacOS/VU Server"
      "${vuserver}/bin/vuserver"
    ];
  };
  launchd.user.agents.vuclient = {
    command = lib.mkForce "";
    serviceConfig.Label = lib.mkForce "org.nixos.vu-client";
    serviceConfig.ProgramArguments = lib.mkForce [
      "${userHome}/Applications/Home Manager Apps/VU Client.app/Contents/MacOS/VU Client"
      "${vuclient}/bin/vuclient"
    ];
  };

  security.pam.services.sudo_local.touchIdAuth = true;
  security.pam.services.sudo_local.reattach = false;

  # Passwordless sudo for scott on the rebuild tool — lets `nr` run unattended
  # (no sudo password prompt / no TouchID). Mirrors the NOPASSWD pattern on
  # sophrosyne via doas. `nr` calls `sudo darwin-rebuild switch` directly
  # (deliberately NOT nh: nh wraps elevated commands in `sudo env … <cmd>`,
  # which cannot be scoped by sudoers to anything narrower than full root).
  # darwin-rebuild must run as root to update /nix/var/nix/profiles/system.
  security.sudo.extraConfig = ''
    scott ALL = NOPASSWD: /run/current-system/sw/bin/darwin-rebuild
  '';

  age.identityPaths = ["/etc/age/identity"];

  age.secrets = {
    osaurus-api-key = {
      file = ../../secrets/osaurus-api-key.age;
      owner = "scott";
      group = "staff";
      mode = "0400";
    };
    # OpenRouter API key for Hermes Agent. Content is the OpenRouter key
    # line (`OPENROUTER_API_KEY=<key>`), which Hermes loads via
    # services.hermes-agent.environmentFiles into $HERMES_HOME/.env.
    hermes-openrouter = {
      file = ../../secrets/hermes-openrouter.age;
      owner = "scott";
      group = "staff";
      mode = "0400";
    };
    # DeepInfra API key for Hermes Agent. Content is the env line
    # (`DEEPINFRA_API_KEY=<key>`), merged into $HERMES_HOME/.env alongside the
    # OpenRouter key so the DeepInfra provider plugin (model picker, aux/vision
    # resolution, image-gen/TTS) is available.
    hermes-deepinfra = {
      file = ../../secrets/hermes-deepinfra.age;
      owner = "scott";
      group = "staff";
      mode = "0400";
    };
    # DeepInfra API key for OpenCode's `deepinfra` provider. Content is the BARE
    # key (no `DEEPINFRA_API_KEY=` prefix), read verbatim by opencode's
    # `settings.apiKey: "{file:/run/agenix/opencode-deepinfra}"`.
    opencode-deepinfra = {
      file = ../../secrets/opencode-deepinfra.age;
      owner = "scott";
      group = "staff";
      mode = "0400";
    };
    # Serper web-search key for Raven (tools.web.search.apiKey). Content is the
    # bare key; the postActivation snippet below merges it into
    # ~/.raven/config.json.
    serper-api-key = {
      file = ../../secrets/serper-api-key.age;
      owner = "scott";
      group = "staff";
      mode = "0400";
    };
    # soju bouncer password on sophrosyne. macOS agenix mounts it at
    # /run/agenix/soju-password, which Halloy reads via password_file. Same
    # secret seeds soju's user on sophrosyne (see hosts/sophrosyne).
    soju-password = {
      file = ../../secrets/soju-password.age;
      owner = "scott";
      group = "staff";
      mode = "0400";
    };
    # DeepInfra API key for Swival. Content is the BARE key (no
    # `DEEPINFRA_API_KEY=` prefix); the `bin/swival` PATH wrapper `cat`s it into
    # OPENAI_API_KEY, which is the env fallback swival's `generic` provider
    # reads. Swival's config has no file/command indirection for `api_key`, so
    # the wrapper is the only way to keep the key off disk.
    swival-deepinfra = {
      file = ../../secrets/swival-deepinfra.age;
      owner = "scott";
      group = "staff";
      mode = "0400";
    };
  };

  # nix-darwin 26.05 renders ONLY its built-in activationScripts attr names
  # (preActivation, extraActivation, postActivation, …) into the generated
  # `activate` script; a custom name like `system.activationScripts.foo` (and
  # its `deps`) is silently ignored. So the custom snippets live in
  # extraActivation / postActivation (see the ordering note below for why the
  # Serper merge must use postActivation). Each step is guarded/idempotent so
  # a re-run can never abort activation under `set -e`.
  system.activationScripts.extraActivation.text = lib.mkAfter ''
    # Host identity for agenix. Generated once from the SSH host key; the
    # `/etc/age/identity` file is gitignored local state, not a secret.
    mkdir -p /etc/age
    if [ ! -f /etc/age/identity ]; then
      ${pkgs.ssh-to-age}/bin/ssh-to-age -private-key -i /etc/ssh/ssh_host_ed25519_key > /etc/age/identity
      chmod 600 /etc/age/identity
    fi

    # Reel-summarize reads its osaurus key through this symlink. Depends on
    # the agenix launchd daemon having mounted /run/agenix.
    mkdir -p "${userHome}/.config/reel-summarize"
    ln -sf /run/agenix/osaurus-api-key "${userHome}/.config/reel-summarize/osaurus-api-key"

    KEYFILE="${userHome}/.ssh/id_photo_rsync"
    if [ ! -f "$KEYFILE" ]; then
      echo "photo-rsync: generating key" >&2
      /usr/bin/ssh-keygen -t ed25519 -f "$KEYFILE" -N "" -C "photo-rsync@accismus"
      chown scott:staff "$KEYFILE" "$KEYFILE.pub" 2>/dev/null || true
    fi
    mkdir -p "${userHome}/Documents/.config"
    # A process without TCC Documents access (e.g. an agent-run `nr`) cannot
    # replace this root-owned file; don't let that abort the whole activation.
    cp -f "$KEYFILE".pub "${userHome}/Documents/.config/photo-rsync-key.pub" 2>/dev/null \
      || echo "WARNING: could not update photo-rsync-key.pub (no Documents access?)" >&2

    sudo -u scott defaults write com.daisydiskapp.DaisyDiskStandAlone SUEnableAutomaticChecks -bool false 2>/dev/null || true
    sudo -u scott defaults write com.daisydiskapp.DaisyDiskStandAlone SUAutomaticallyUpdate -bool false 2>/dev/null || true

    # NOTE: ${userHome}, NOT $HOME — this activation runs as root, so $HOME is
    # /var/root and the guard file would never be found (reminder every nr).
    containers_setup="${userHome}/.config/zen/containers-setup"
    if [ ! -f "$containers_setup" ]; then
      echo "REMINDER: Set up Zen browser containers (one-time):" >&2
      echo "  1. Launch Zen, open Settings > Containers" >&2
      echo "  2. Create: Personal (fingerprint/blue), Work (briefcase/orange)," >&2
      echo "     Banking (dollar/green), Shopping (cart/pink)" >&2
      echo "  3. Run: touch $containers_setup" >&2
      echo "  (this reminder won't show again)" >&2
    fi

    # 'Extra Space' is a removable data/backup volume: keep Spotlight off it.
    # mds is a classic Disk Arbitration dissenter, so indexing it can block an
    # unmount, and it is pointless I/O on a drive that gets unplugged. Guarded
    # and idempotent: it only touches the volume while that volume is actually
    # mounted.
    if [ -d "/Volumes/Extra Space" ] &&
      /sbin/mount | /usr/bin/grep -qF " on /Volumes/Extra Space ("; then
      /usr/bin/mdutil -i off "/Volumes/Extra Space" >/dev/null 2>&1 || true
      /usr/bin/touch "/Volumes/Extra Space/.metadata_never_index" 2>/dev/null || true
      echo "extraSpace: Spotlight indexing off for /Volumes/Extra Space"
    fi
  '';

  # Serper-key merge lives in postActivation, NOT extraActivation: nix-darwin
  # renders extraActivation (activation-scripts.nix:118) BEFORE launchd
  # (line 128), and launchd is what (re)loads the agenix daemon. On a switch
  # that changes the secret set the daemon remounts /run/agenix only after
  # extraActivation has run, so a merge there would find no mounted secret and
  # silently do nothing. postActivation (line 139) renders after launchd.
  # The daemon mounts asynchronously, so wait (bounded) for the file rather
  # than assuming launchctl load has finished decrypting. Guard and hand-off
  # are unchanged: preserve all other keys, chown scott:staff, chmod 644,
  # atomic mv; `|| true` steps so a re-run can never abort activation under
  # `set -e`.
  system.activationScripts.postActivation.text = lib.mkAfter ''
    # Merge the decrypted Serper key into Raven's config at
    # tools.web.search.apiKey, preserving all other keys. Raven rewrites this
    # file as scott, so hand it back to scott:staff afterwards.
    serper_wait=0
    while [ ! -f /run/agenix/serper-api-key ] && [ "$serper_wait" -lt 30 ]; do
      sleep 0.5
      serper_wait=$((serper_wait + 1))
    done
    if [ -f /run/agenix/serper-api-key ] && [ -f "${userHome}/.raven/config.json" ]; then
      tmp="$(mktemp "${userHome}/.raven/config.json.XXXXXX")"
      ${pkgs.jq}/bin/jq --arg key "$(cat /run/agenix/serper-api-key)" \
        '.tools.web.search.apiKey = $key' "${userHome}/.raven/config.json" > "$tmp" &&
        chown scott:staff "$tmp" &&
        chmod 644 "$tmp" &&
        mv "$tmp" "${userHome}/.raven/config.json"
    elif [ ! -f /run/agenix/serper-api-key ]; then
      echo "warning: /run/agenix/serper-api-key did not appear within 15s; skipping Serper key merge" >&2
    fi || true
  '';

  # Used for backwards compatibility, please read the changelog before changing.
  # $ darwin-rebuild changelog
  system.stateVersion = 6;

  # The platform the configuration will be used on.
  nixpkgs.hostPlatform = "aarch64-darwin";

  # allowUnfree moved here from modules/nix.nix (shared) — metanoia sets
  # nixpkgs.pkgs externally and the NixOS nixpkgs module asserts nixpkgs.config
  # is empty when pkgs is set.
  nixpkgs.config.allowUnfree = true;

  # /etc/fstab preserves the Lix installer's /nix entry. Written via
  # environment.etc (not fileSystems) because fileSystems mounts the device at
  # activation and would hard-fail whenever a device is absent.
  # NOTE: an earlier noasync entry for the removable "Extra Space" volume was
  # removed — mount_apfs(8) does NOT support sync/[no]async on APFS, so it
  # made the volume fail to mount.
  environment.etc."fstab".text = ''
    #
    # Warning - this file should only be modified with vifs(8)
    #
    # Failure to do so is unsupported and may be destructive.
    #
    UUID=3238bd60-4954-4ea9-87c6-c5d2ceae78eb /nix apfs rw,noatime,noauto,nobrowse,nosuid,owners # Added by the Lix installer
  '';

  networking.hostName = "accismus";
  networking.computerName = "Scott's MacBook Air";

  # add a font so libreoffice docs look the same across mac and linux
  fonts.packages = with pkgs; [
    helvetica-neue-lt-std
    nerd-fonts.jetbrains-mono
  ];

  users.users.scott.home = userHome;
  users.users.scott.shell = pkgs.fish;
  system.primaryUser = "scott";

  home-manager = {
    extraSpecialArgs = {
      inherit inputs;
    };
    users.scott = {pkgs, ...}: let
      syncthingIds = import ../../lib/syncthing-ids.nix;
    in {
      home.homeDirectory = userHome;

      # launchd agents are declared at the nix-darwin level (modules/darwin-
      # agents.nix / darwin-apps.nix) with ProgramArguments set directly, so no
      # job is wrapped in /bin/sh (which Login Items lists as "sh").  App
      # staging moves to Nix Apps.app for the same reason (App Management).
      launchd.enable = false;
      # release-26.11's launchd module still renders enabled agents even with
      # launchd.enable = false, so disable the three agents whose jobs now live
      # at the nix-darwin level (darwin-apps.nix) — otherwise the old
      # org.nix-community.home.* plists get reinstalled and keep the /bin/sh
      # Login Items alive.
      launchd.agents.syncthing.enable = lib.mkForce false;
      launchd.agents.syncthing-init.enable = lib.mkForce false;
      launchd.agents.hermes-backend.enable = lib.mkForce false;
      targets.darwin.copyApps.enable = false;

      imports = [
        ../../modules/home/base.nix
        ../../modules/home/crush.nix
        ../../modules/home/direnv.nix
        ../../modules/home/dsh.nix
        ../../modules/home/dst-controller.nix
        ../../modules/home/fastfetch.nix
        ../../modules/home/halloy.nix
        ../../modules/home/hermes-desktop-app.nix
        ../../modules/home/hermes.nix
        ../../modules/home/launchd-bootout-fix.nix
        ../../modules/home/macos-apps.nix
        ../../modules/home/omp.nix
        ../../modules/home/photo-export.nix
        ../../modules/home/pi.nix
        ../../modules/home/rea.nix
        ../../modules/home/orca.nix
        ../../modules/home/palimpsest.nix
        ../../modules/home/polyptych.nix
        ../../modules/home/reel-summarize.nix
        inputs.hermes-agent.homeManagerModules.default
      ];

      services.syncthing = {
        enable = true;
        settings = {
          devices.sophrosyne = {
            id = syncthingIds.sophrosyne;
            name = "sophrosyne";
            addresses = ["dynamic"];
            compression = "metadata";
          };
          folders.Documents = {
            path = "${userHome}/Documents";
            id = syncthingIds.folders.Documents;
            label = "Documents";
            type = "sendreceive";
            rescanInterval = 3600;
            fsWatcherEnabled = true;
            fsWatcherDelayS = 10;
            devices = ["sophrosyne"];
          };
          folders.Home = {
            path = "${userHome}";
            id = syncthingIds.folders.Home;
            label = "Home";
            type = "sendonly";
            rescanInterval = 3600;
            devices = ["sophrosyne"];
          };
        };
      };

      programs.reel-summarize.enable = true;
      programs.photo-export.enable = true;
      programs.photo-export.settings.selfmount = true;
      # Use SFTP transport: stream originals in-memory to sophrosyne as
      # photo-backup (owner of /dragon/media/photos). Tailscale MagicDNS name
      # first — it resolves both on and off the LAN, whereas sophrosyne.local
      # (mDNS) stopped resolving after the Mac moved to 192.168.19.39. The key
      # has no from= restriction. photo-export also tries .local and the MagicDNS
      # name as fallbacks (sftpHostCandidates in photo-export.swift).
      programs.photo-export.settings.remoteHost = "sophrosyne.taileafac.ts.net";
      programs.photo-export.settings.remoteUser = "photo-backup";
      programs.fish.plugins = with pkgs.fishPlugins; [fzf-fish];

      # Hermes Agent (Nous Research) — OpenRouter provider via agenix secret.
      # The agenix-mount env file (content: OPENROUTER_API_KEY=<key>) is loaded
      # into $HERMES_HOME/.env by services.hermes-agent.environmentFiles.
      programs.hermes-agent.enable = true;
      programs.hermes-agent.desktop.enable = true;
      # BUG-001 workaround (upstream #61443): the desktop's pinned
      # electron-headers hash is stale — see
      # modules/packages/hermes-desktop-fixed.nix (remove with PR #69458).
      programs.hermes-agent.desktop.package = import ../../modules/packages/hermes-desktop-fixed.nix {
        inherit pkgs inputs;
      };
      services.hermes-agent = {
        enable = true;
        # nixpkgs-unstable's python3.12-anyio with its own pytest suite skipped.
        # Anyio is pulled into the closure through hermes-agent-env (see
        # modules/packages/hermes-agent-fixed.nix for the full why-depends
        # chain), and its suite fails on CPython 3.12.15, which used to fail
        # the whole accismus build at every nixpkgs-unstable head that is not
        # yet on a substituter. `programs.hermes-agent.package` follows this,
        # and the desktop below follows it too, so the CLI, the services and
        # the desktop are one patched build.
        package = import ../../modules/packages/hermes-agent-fixed.nix {
          inherit pkgs inputs;
        };
        # browser dashboard at 127.0.0.1:9119 (interactive setup/first-run)
        backend.mode = "dashboard";
        # Provider API keys live in agenix, decrypted to /run/agenix/ on
        # accismus (active generation dir). Hermes merges them into
        # $HERMES_HOME/.env at activation.
        environmentFiles = [
          "/run/agenix/hermes-openrouter"
          "/run/agenix/hermes-deepinfra"
        ];
        # DeepInfra is the default provider. base_url is pinned explicitly and
        # must not be dropped: the module preserves runtime keys, and a stale
        # model.base_url (an OpenRouter URL from the earlier setup) OVERRIDES
        # the provider profile's own endpoint — verified by calling
        # resolve_runtime_provider(), which returns source="explicit" with the
        # config's base_url. Same URL the deepinfra profile defines, so this
        # only neutralises the stale value.
        settings.model.provider = "deepinfra";
        settings.model.default = "deepseek-ai/DeepSeek-V4.1-Flash";
        settings.model.base_url = "https://api.deepinfra.com/v1/openai";
        # Reasoning depth for the default model (DeepInfra maps this onto its
        # top-level `reasoning_effort` field). DeepSeek-V4.x leaves reasoning
        # OFF when the field is absent, so this is what switches it on.
        settings.agent.reasoning_effort = "high";
        # The plugin allow-list. Activation deep-merges `settings` into
        # $HERMES_HOME/config.yaml and a list REPLACES the list on disk, so this
        # line is the single source of truth: a hand-added entry is dropped at
        # the next switch. "session-cost" feeds the desktop status-bar chip;
        # "memory-hint" answers a failed tool call from the archive
        # (modules/home/hermes.nix links the plugin in).
        settings.plugins.enabled = ["session-cost" "memory-hint"];
      };

      home.file.".stignore".text = ''
        # Specific excludes within included dirs
        # accismus: the dotfiles git dir lives at ~/.local/share/dotfiles/bare
        # (nested under the repo root since 2026-10-31, moved from
        # ~/.config/dotfiles on 2026-10-11).
        /.local/share/dotfiles/**
        /.config/opencode/node_modules/**
        /.config/opencode/skills/**

        # Include specific directories (root-level, no traversal)
        !/.config
        !/Desktop
        !/Documents
        !/Downloads
        !/.plan

        # Deny everything else
        *
      '';
    };
  };
}
