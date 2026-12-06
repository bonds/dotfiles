{
  pkgs,
  lib,
  ...
}: let
  userHome = import ../lib/user-home.nix pkgs;
  pruneGenerations = import ./prune-generations.nix {inherit pkgs;};
in {
  # launchd user agents for accismus. Extracted from
  # hosts/accismus/configuration.nix so the host config stays readable.
  launchd.user.agents = {
    # --- Disabled 2026-08-04: moving to MCP on sophrosyne ---
    # llamacpp-serve = {
    #   command = "${llamacppServeScript}";
    #   serviceConfig = {
    #     KeepAlive = true;
    #     RunAtLoad = true;
    #     StandardOutPath = "${userHome}/Library/Logs/llamacpp.out.log";
    #     StandardErrorPath = "${userHome}/Library/Logs/llamacpp.err.log";
    #   };
    # };
    # llamacpp-vision-serve = {
    #   command = "${llamacppVisionServeScript}";
    #   serviceConfig = {
    #     KeepAlive = true;
    #     RunAtLoad = true;
    #     StandardOutPath = "${userHome}/Library/Logs/llamacpp-vision.out.log";
    #     StandardErrorPath = "${userHome}/Library/Logs/llamacpp-vision.err.log";
    #   };
    # };
    mem-nightly = {
      # Ingest, summarize and report, so the archive cannot go stale just because
      # nobody remembered. Writes only the archive and the curated store — never
      # AGENTS.md, a skill or a hook.
      #
      # PATH is explicit because launchd gives a minimal environment: the same
      # lesson that broke the MCP shim. `mem` resolves python3 through its shebang,
      # which needs a PATH at all.
      command = "${userHome}/bin/mem nightly --budget 0.25";
      serviceConfig = {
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
      # Monthly, on the 1st: the archive is worth its nightly rebuild only if
      # sessions reach for it, and a ratio nobody looks at cannot tell "the
      # brief is working" from "the brief is read and ignored". `mem recheck`
      # stores the snapshot, so each run also prints the change since the last
      # one; the notification is the reminder. A machine that was asleep on the
      # 1st runs it at the next wake.
      command = "${userHome}/bin/mem recheck --notify";
      serviceConfig = {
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
      command = "${pruneGenerations}/bin/prune-generations";
      serviceConfig = {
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
      command = "${userHome}/bin/photos-backup";
      serviceConfig = {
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
    # SleepWatcher — eject the 'Extra Space' volume when the display sleeps
    # (lid close / idle display sleep), force-eject on system sleep as a
    # backstop, and remount only when the *display* wakes (never on a
    # maintenance/dark wake). See ~/.config/sleepwatcher/{display-sleep,sleep,wake}.sh
    # and docs/learnings/2026-11-15-sleepwatcher-display-sleep-hooks.md. Uses
    # RunAtLoad + KeepAlive so the agent persists as a login user agent.
    sleepwatcher = {
      serviceConfig = {
        ProgramArguments = [
          "${pkgs.sleepwatcher}/bin/sleepwatcher"
          "-V"
          "-S"
          "${userHome}/.config/sleepwatcher/display-sleep.sh"
          "-s"
          "${userHome}/.config/sleepwatcher/sleep.sh"
          "-W"
          "${userHome}/.config/sleepwatcher/wake.sh"
        ];
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${userHome}/Library/Logs/sleepwatcher.out.log";
        StandardErrorPath = "${userHome}/Library/Logs/sleepwatcher.err.log";
      };
    };
  };

  # launchd's bootout→bootstrap race, seen on the syncthing agent. That agent
  # is declared by home-manager's `services.syncthing`, so its plist is
  # reloaded by home-manager's launchd step, which uses the modern
  # bootout/bootstrap API. When the bootstrap follows the bootout too closely,
  # launchctl fails with "5: Input/output error" and the agent is left
  # UNLOADED — syncthing then never starts, and the only symptom is one
  # warning line in the activation log. Reproduced deterministically here; a
  # ~5s gap between the two makes it succeed.
  #
  # nix-darwin renders activation scripts in this order
  # (activation-scripts.nix): extraActivation (118) -> launchd (128) ->
  # postActivation (139), so the retry must sit in postActivation to run after
  # launchd. Nix-darwin's own agents dodge the race with the legacy
  # `launchctl unload`/`load -w` pair driven through `launchctl asuser`; this
  # retry drives the modern `bootstrap` through the same wrapper. The guard is
  # the agent's loaded state, not its process: `pgrep` still lists the dying
  # process right after bootout, so a process check would skip the retry in
  # exactly the case it exists for. Idempotent, so a re-run can never abort
  # activation under `set -e`.
  system.activationScripts.postActivation.text = lib.mkAfter ''
    syncthing_agent=org.nix-community.home.syncthing
    syncthing_uid=$(id -u -- scott)
    syncthing_try=0
    while [ "$syncthing_try" -lt 3 ]; do
      if launchctl print "gui/$syncthing_uid/$syncthing_agent" 2>&1 \
        | awk '/state = running/ { found = 1 } END { exit !found }'; then
        break
      fi
      syncthing_try=$((syncthing_try + 1))
      sleep 2
      launchctl asuser "$syncthing_uid" sudo --user=scott -- \
        launchctl bootstrap "gui/$syncthing_uid" \
        "${userHome}/Library/LaunchAgents/$syncthing_agent.plist" || true
    done
    if ! launchctl print "gui/$syncthing_uid/$syncthing_agent" 2>&1 \
      | awk '/state = running/ { found = 1 } END { exit !found }'; then
      echo "syncthing: launchd agent still not running after 3 bootstrap attempts" >&2
    fi
  '';
}
