{
  pkgs,
  lib,
  ...
}: let
  userHome = import ../lib/user-home.nix pkgs;
  pruneGenerations = import ./prune-generations.nix {inherit pkgs;};
in {
  # launchd user agents for accismus.
  #
  # Every agent sets serviceConfig.ProgramArguments directly (no `command`),
  # because nix-darwin wraps `command` in `/bin/sh -c "wait4path ... && exec
  # ..."` — and that /bin/sh is what Login Items lists as "sh".  Running the
  # named binary/script directly makes Background Task Management show its name
  # ("mem", "photos-backup", "prune-generations").  The TCC-relevant Syncthing
  # and app-staging agents live in modules/darwin-apps.nix and run inside signed
  # .app bundles.
  launchd.user.agents = {
    mem-nightly = {
      serviceConfig = {
        Label = "org.nixos.mem-nightly";
        ProgramArguments = ["${userHome}/bin/mem" "nightly" "--budget" "0.25"];
        StartCalendarInterval = [
          {
            Hour = 4;
            Minute = 10;
          }
        ];
        EnvironmentVariables.PATH = "/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        StandardOutPath = "${userHome}/Library/Logs/mem-nightly.out.log";
        StandardErrorPath = "${userHome}/Library/Logs/mem-nightly.err.log";
      };
    };
    mem-recheck = {
      serviceConfig = {
        Label = "org.nixos.mem-recheck";
        ProgramArguments = ["${userHome}/bin/mem" "recheck" "--notify"];
        StartCalendarInterval = [
          {
            Day = 1;
            Hour = 9;
            Minute = 5;
          }
        ];
        EnvironmentVariables.PATH = "/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        StandardOutPath = "${userHome}/Library/Logs/mem-recheck.out.log";
        StandardErrorPath = "${userHome}/Library/Logs/mem-recheck.err.log";
      };
    };
    prune-generations = {
      serviceConfig = {
        Label = "org.nixos.prune-generations";
        ProgramArguments = ["${pruneGenerations}/bin/prune-generations"];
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
        Label = "org.nixos.photos-backup";
        ProgramArguments = ["${userHome}/bin/photos-backup"];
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
