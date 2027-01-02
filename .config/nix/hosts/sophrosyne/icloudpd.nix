{
  lib,
  pkgs,
  ...
}: let
  icloudpd = pkgs.callPackage ../../pkgs/icloudpd {};

  appleId = "scott@ggr.com";
  destDir = "/dragon/media/photos/icloudpd";
  sharedDir = "${destDir}/shared";
  sharedLibrary = "SharedSync-67F0AD92-B33E-4C3D-8C6F-F2AB3FF75BA1";
  stateDir = "/var/lib/icloudpd";
  cookieDir = "${stateDir}/cookies";
  # Change-feed tokens and known burst-frame record names for the BurstFrames
  # album. Group-writable so a seed file can be dropped in before the first
  # run; the service replaces it atomically on each run.
  burstStateDir = "/var/lib/icloudpd-burst";

  # One run walks the personal library and the shared library (each in its own
  # directory), and for each the Hidden album (the whole collection excludes
  # hidden assets), the Bursts smart album (picked/key burst frames) and the
  # patched BurstFrames album (all burst frames via the CloudKit change feed,
  # because iCloud's index leaves out unpicked frames). --file-match-policy
  # name-id7 gives every asset a stable, unique suffix, so the passes per
  # library can share a destination without name collisions and re-runs skip
  # files already there.
  # --ignore-indexing-state: iCloud reports these libraries as RUNNING on every
  # check; without it each run stops after 15 retries without downloading.
  authScript = pkgs.writeShellScriptBin "icloudpd-auth" ''
    exec ${lib.getExe icloudpd} --auth-only --username "${appleId}" --cookie-directory "${cookieDir}" --password-provider console --mfa-provider console "$@"
  '';

  # One-time seed for the BurstFrames album state: the record names of every
  # existing burst frame, taken from the Mac's Photos database, are staged in
  # /dragon/uploads before the first run. The album replaces this file (adding
  # a sync token and any later changes) on its first pass, so the seed is
  # skipped afterwards.
  seedScript = pkgs.writeShellScript "icloudpd-seed-burst-state" ''
    set -eu
    ${pkgs.coreutils}/bin/install -d -o icloudpd -g users -m 0770 "${burstStateDir}"
    for zone in PrimarySync "${sharedLibrary}"; do
      src="/dragon/uploads/burst-seed-$zone.json"
      dst="${burstStateDir}/burst-feed-$zone.json"
      if [ -f "$src" ] && [ ! -f "$dst" ]; then
        ${pkgs.coreutils}/bin/install -m 0644 -o icloudpd -g users "$src" "$dst"
      fi
    done
  '';

  syncScript = pkgs.writeShellScript "icloudpd-sync" ''
    set -u
    export ICLOUDPD_BURST_FRAMES=1
    export ICLOUDPD_BURST_STATE_DIR="${burstStateDir}"
    ICLOUDPD="${lib.getExe icloudpd}"
    DEST="${destDir}"
    SHARED="${sharedDir}"
    SHARED_LIBRARY="${sharedLibrary}"
    COOKIES="${cookieDir}"
    COMMON=(
      --username "${appleId}"
      --cookie-directory "$COOKIES"
      --size original --size adjusted
      --live-photo-size original
      --file-match-policy name-id7
      --folder-structure "{:%Y/%m}"
      --keep-unicode-in-filenames
      --xmp-sidecar
      --no-progress-bar
      --log-level info
      --password-provider console --mfa-provider console
      --ignore-indexing-state
    )

    rc=0
    run_pass() {
      local dir="$1"
      shift
      echo "icloudpd-sync: $dir $*"
      "$ICLOUDPD" "''${COMMON[@]}" --directory "$dir" "$@" || rc=$?
    }

    run_pass "$DEST"
    run_pass "$DEST" --album Hidden
    run_pass "$DEST" --album Bursts
    run_pass "$DEST" --album BurstFrames

    run_pass "$SHARED" --library "$SHARED_LIBRARY"
    run_pass "$SHARED" --library "$SHARED_LIBRARY" --album Hidden
    run_pass "$SHARED" --library "$SHARED_LIBRARY" --album Bursts
    run_pass "$SHARED" --library "$SHARED_LIBRARY" --album BurstFrames

    exit "$rc"
  '';
in {
  users.users.icloudpd = {
    isSystemUser = true;
    group = "users";
    home = stateDir;
    description = "iCloud Photos downloader (icloudpd) service account";
    shell = "/bin/sh";
  };

  # /dragon/media is 0555 owned by nobody (ZFS mountpoint), so tmpfiles refuses
  # to traverse it ("unsafe path transition") and cannot create destDir there.
  # The service's root ExecStartPre creates it instead (see below).
  systemd.tmpfiles.rules = [
    "d ${stateDir} 0700 icloudpd users - -"
    "d ${cookieDir} 0700 icloudpd users - -"
    "d ${burstStateDir} 0770 icloudpd users - -"
  ];

  environment.systemPackages = [icloudpd authScript];

  # Interactive sign-in/re-auth (password + 2FA) as the service account:
  #   ssh -t sophrosyne 'doas -u icloudpd /run/current-system/sw/bin/icloudpd-auth'
  # The session cookies live in the service's cookie dir, so the nightly timer
  # runs unattended until Apple expires the session (~1-2 months).
  security.doas.extraRules = lib.mkAfter [
    {
      users = ["scott"];
      runAs = "icloudpd";
      cmd = "/run/current-system/sw/bin/icloudpd-auth";
      noPass = true;
    }
    {
      users = ["scott"];
      runAs = "icloudpd";
      cmd = "/run/current-system/sw/bin/icloudpd";
      noPass = true;
    }
  ];

  systemd.services.icloudpd = {
    description = "Download iCloud Photos originals to ${destDir}";
    after = ["network-online.target"];
    wants = ["network-online.target"];
    serviceConfig = {
      Type = "oneshot";
      User = "icloudpd";
      Group = "users";
      WorkingDirectory = stateDir;
      ExecStartPre = [
        "+${pkgs.coreutils}/bin/install -d -o icloudpd -g users -m 0755 ${destDir} ${sharedDir}"
        "+${seedScript}"
      ];
      ExecStart = syncScript;
      # Initial sync of the whole library can take days; never cut it off.
      TimeoutStartSec = "infinity";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      RestrictNamespaces = true;
      ReadWritePaths = [destDir stateDir burstStateDir];
      SyslogIdentifier = "icloudpd";
    };
  };

  systemd.timers.icloudpd = {
    description = "Daily iCloud Photos download";
    timerConfig = {
      OnCalendar = "*-*-* 03:15:00";
      Persistent = true;
      RandomizedDelaySec = "30m";
    };
    wantedBy = ["timers.target"];
  };
}
