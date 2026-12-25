# Don't Starve Together (macOS) — Xbox Series/One controller mapping workaround.
#
# DST bundles SDL 2.0.10, whose built-in controller database predates the
# Bluetooth Xbox Series controller (Microsoft 045e:0b13, firmware 5.22 =>
# version 0x0522). SDL still enumerates the joystick, but DST calls
# SDL_GameControllerMappingForGUID(), gets NULL, logs
# "...not supported, no mapping available", and leaves Input Device greyed out.
#
# SDL reads SDL_GAMECONTROLLERCONFIG_FILE at startup and filters the file by
# platform, so the full multi-platform SDL_GameControllerDB database works
# here and covers any controller in it. Steam for Mac cannot set env vars with
# `VAR=value %command%`, so point DST's Steam launch options at this wrapper:
#
#   /etc/profiles/per-user/scott/bin/dst-controller-wrapper %command%
#
# `dst-controller-setup` writes that value into Steam's per-account
# localconfig.vdf and is run from home-manager activation (so `nr` applies it).
# Steam rewrites localconfig.vdf on exit, so the helper skips while steam_osx
# is running and can be rerun by hand after quitting Steam. This is macOS-only;
# Linux DST does not need the wrapper.
#
# The wrapper preserves Steam's DYLD_* injection by using Nix's bash (not
# SIP-protected /bin/bash).
{
  config,
  lib,
  pkgs,
  ...
}: let
  gamecontrollerdb = pkgs.fetchurl {
    name = "gamecontrollerdb.txt";
    url = "https://raw.githubusercontent.com/mdqinc/SDL_GameControllerDB/3fcd764d7663159540146fc2840e044938581c1e/gamecontrollerdb.txt";
    hash = "sha256-cBxPfstdAKXLQBKa6yJWAaECiGjpT6acbQbVi16tMio=";
  };

  dstControllerWrapper = pkgs.writeShellScriptBin "dst-controller-wrapper" ''
    export SDL_GAMECONTROLLERCONFIG_FILE="${gamecontrollerdb}"

    # Nix bash is not SIP-protected, so Steam's DYLD_* environment survives.
    # Fall back to Steam's saved copy if a shell stripped DYLD_INSERT_LIBRARIES.
    if [ -z "''${DYLD_INSERT_LIBRARIES:-}" ] && [ -n "''${STEAM_DYLD_INSERT_LIBRARIES:-}" ]; then
      export DYLD_INSERT_LIBRARIES="$STEAM_DYLD_INSERT_LIBRARIES"
    fi

    target="$1"
    if [ -z "$target" ]; then
      echo "dst-controller-wrapper: no command to run (use %command% in Steam launch options)" >&2
      exit 1
    fi
    shift

    if [ -d "$target" ] && [[ "$target" == *.app ]]; then
      exe=$(/usr/bin/defaults read "$target/Contents/Info" CFBundleExecutable 2>/dev/null)
      if [ -n "$exe" ] && [ -x "$target/Contents/MacOS/$exe" ]; then
        target="$target/Contents/MacOS/$exe"
      fi
    fi

    exec "$target" "$@"
  '';

  launchOption = "${config.home.profileDirectory}/bin/dst-controller-wrapper %command%";
  dstControllerSetup = pkgs.writeShellScriptBin "dst-controller-setup" ''
    exec ${pkgs.python3}/bin/python3 ${./dst-controller-steam.py} \
      --launch-option ${lib.escapeShellArg launchOption} \
      "$@"
  '';
in
  lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
    home.packages = [dstControllerWrapper dstControllerSetup];

    # Steam's localconfig.vdf is per-account local state, not a home.file:
    # Steam rewrites it on every exit. Run the idempotent helper on each
    # activation; it is a no-op when the option is already set, and skips with
    # a warning while steam_osx is running.
    home.activation.dstControllerLaunchOption = lib.hm.dag.entryAfter ["writeBoundary"] ''
      $DRY_RUN_CMD "${dstControllerSetup}/bin/dst-controller-setup" --quiet || \
        echo "warning: dst-controller-setup failed; DST launch option may be unset" >&2
    '';
  }
