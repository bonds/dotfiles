{
  lib,
  pkgs,
  ...
}: let
  icloudpd = pkgs.callPackage ../../pkgs/icloudpd {};

  appleId = "scott@ggr.com";
  destDir = "/dragon/media/photos/icloudpd";
  stateDir = "/var/lib/icloudpd";
  cookieDir = "${stateDir}/cookies";

  # One run walks the personal library, then the Hidden album (the whole
  # collection excludes hidden assets) and the Bursts album (burst frames are
  # only exposed through that smart album). --file-match-policy name-id7 gives
  # every asset a stable, unique suffix, so the three passes can share one
  # destination without name collisions and re-runs skip files already there.
  authScript = pkgs.writeShellScriptBin "icloudpd-auth" ''
    exec ${lib.getExe icloudpd} --auth-only --username "${appleId}" --cookie-directory "${cookieDir}" --password-provider console --mfa-provider console "$@"
  '';

  syncScript = pkgs.writeShellScript "icloudpd-sync" ''
    set -u
    ICLOUDPD="${lib.getExe icloudpd}"
    DEST="${destDir}"
    COOKIES="${cookieDir}"
    COMMON=(
      --username "${appleId}"
      --directory "$DEST"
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
    )

    rc=0
    echo "icloudpd-sync: personal library"
    "$ICLOUDPD" "''${COMMON[@]}" || rc=$?

    echo "icloudpd-sync: Hidden album"
    "$ICLOUDPD" "''${COMMON[@]}" --album Hidden || rc=$?

    echo "icloudpd-sync: Bursts album"
    "$ICLOUDPD" "''${COMMON[@]}" --album Bursts || rc=$?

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
      ExecStartPre = "+${pkgs.coreutils}/bin/install -d -o icloudpd -g users -m 0755 ${destDir}";
      ExecStart = syncScript;
      # Initial sync of the whole library can take days; never cut it off.
      TimeoutStartSec = "infinity";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      RestrictNamespaces = true;
      ReadWritePaths = [destDir stateDir];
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
