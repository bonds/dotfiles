{
  pkgs,
  lib,
  ...
}: let
  userHome = import ../lib/user-home.nix pkgs;
  pruneGenerations = import ./prune-generations.nix {inherit pkgs;};

  # One Login Item for mem: the daily nightly run and the monthly recheck share
  # one launchd job with two calendar intervals; the wrapper picks recheck when
  # it fires on the 1st at 09:xx, nightly otherwise.
  memDispatch = pkgs.writeScript "mem-dispatch" ''
    #!${pkgs.bash}/bin/bash
    set -e
    if [ "$(/bin/date +%d)" = "01" ] && [ "$(/bin/date +%H)" = "09" ]; then
      exec "$HOME/bin/mem" recheck --notify
    else
      exec "$HOME/bin/mem" nightly --budget 0.25
    fi
  '';
in {
  # launchd user agents for accismus.
  #
  # Every agent sets serviceConfig.ProgramArguments directly (no `command`),
  # because nix-darwin wraps `command` in `/bin/sh -c "wait4path ... && exec
  # ..."` — and that /bin/sh is what Login Items lists as "sh".  Each job runs
  # a signed launcher .app (lib/mkLauncherApp.nix) so Login Items shows a
  # named app with a proper icon and TCC has a stable identity.  The
  # TCC-relevant Syncthing and app-staging agents live in modules/darwin-apps.nix.
  launchd.user.agents = {
    mem = {
      serviceConfig = {
        Label = "org.nixos.mem";
        ProgramArguments = [
          "${userHome}/Applications/Home Manager Apps/Mem.app/Contents/MacOS/Mem"
          "${memDispatch}"
        ];
        StartCalendarInterval = [
          {
            Hour = 4;
            Minute = 10;
          }
          {
            Day = 1;
            Hour = 9;
            Minute = 5;
          }
        ];
        EnvironmentVariables.PATH = "/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        StandardOutPath = "${userHome}/Library/Logs/mem.out.log";
        StandardErrorPath = "${userHome}/Library/Logs/mem.err.log";
      };
    };
    prune-generations = {
      serviceConfig = {
        Label = "org.nixos.nix-prune-generations";
        ProgramArguments = [
          "${userHome}/Applications/Home Manager Apps/Nix Prune Generations.app/Contents/MacOS/Nix Prune Generations"
          "${pruneGenerations}/bin/prune-generations"
        ];
        StartCalendarInterval = [
          {
            Hour = 3;
            Minute = 0;
            Weekday = 0;
          }
        ];
        StandardOutPath = "${userHome}/Library/Logs/prune-generations.out.log";
        StandardErrorPath = "${userHome}/Library/Logs/prune-generations.err.log";
      };
    };
    photos-backup = {
      serviceConfig = {
        Label = "org.nixos.photos";
        ProgramArguments = [
          "${userHome}/Applications/Home Manager Apps/Photos Backup.app/Contents/MacOS/Photos Backup"
          "${userHome}/bin/photos-backup"
        ];
        StartCalendarInterval = [
          {
            Hour = 2;
            Minute = 0;
          }
        ];
        StandardOutPath = "${userHome}/Library/Logs/photos-backup.out.log";
        StandardErrorPath = "${userHome}/Library/Logs/photos-backup.err.log";
      };
    };
  };
}
