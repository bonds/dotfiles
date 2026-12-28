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
# here and covers any controller in it.
#
# DST also opens its SDL joystick once at startup and never rescans, so a
# controller that powers off and back on is ignored until the game restarts.
# The wrapper loads dst-sdl-reconnect (a small SDL_DYNAPI shim) on top of a
# real x86_64 SDL2 dylib; it hands DST a proxy joystick handle and reopens the
# same controller (matching GUID) when SDL sees it reconnect. If no controller
# is connected at startup it presents a ghost joystick (last saved profile or
# an Xbox fallback) and binds the real controller when it appears.
#
# Steam for Mac cannot set env vars with `VAR=value %command%`, so point DST's
# Steam launch options at the dispatcher:
#
#   /etc/profiles/per-user/scott/bin/dst-launch %command%
#
# `dst-launch` checks whether exactly the three physical displays polyptych is
# configured for are connected. If so it launches the polyptych game relay in
# the foreground; otherwise it execs `dst-controller-wrapper` for the plain
# single-display borderless path. `dst-display-match` does the EDID-based
# display-set check.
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

  # DST's bundled SDL is x86_64 (Rosetta) and opens its joystick once at
  # startup, never rescanning after a controller powers off and back on.
  # The shim normally finds DST's own SDL initialize_jumptable and reuses its
  # bundled SDL 2.0.10 (keeping the shipped ObjC classes and mapping behaviour);
  # this real SDL2 x86_64 dylib is the fallback if that pattern changes.
  sdl2x86 = pkgs.stdenv.mkDerivation {
    pname = "SDL2-x86_64";
    version = "2.32.10";
    src = pkgs.fetchurl {
      url = "https://github.com/libsdl-org/SDL/releases/download/release-2.32.10/SDL2-2.32.10.tar.gz";
      hash = "sha256-X1mTxTDwhFNcZaaHnpsmrUQRabPiXXidgyhwQKnKUWU=";
    };
    nativeBuildInputs = [pkgs.cmake pkgs.ninja];
    postInstall = ''
      rm -rf $out/lib/pkgconfig
    '';
    cmakeFlags = [
      "-DCMAKE_OSX_ARCHITECTURES=x86_64"
      "-DSDL_TEST=OFF"
      "-DSDL_STATIC=OFF"
      "-DSDL_SHARED=ON"
    ];
  };

  dstSdlReconnect = pkgs.stdenv.mkDerivation {
    pname = "dst-sdl-reconnect";
    version = "1";
    src = ./dst-sdl-reconnect.c;
    dontUnpack = true;
    buildPhase = ''
      runHook preBuild
      mkdir -p $out/lib
      $CC -arch x86_64 -O2 -dynamiclib -framework CoreFoundation -framework CoreGraphics -framework IOKit -lobjc -o $out/lib/libdst-sdl-reconnect.dylib $src
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      runHook postInstall
    '';
  };

  dstDisplayMatch = pkgs.stdenv.mkDerivation {
    pname = "dst-display-match";
    version = "1";
    src = ./dst-display-match.m;
    dontUnpack = true;
    buildPhase = ''
      runHook preBuild
      mkdir -p $out/bin
      $CC -O2 -framework AppKit -framework CoreGraphics -lobjc -o $out/bin/dst-display-match $src
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      runHook postInstall
    '';
  };

  dstControllerWrapper = pkgs.writeShellScriptBin "dst-controller-wrapper" ''
    export SDL_GAMECONTROLLERCONFIG_FILE="${gamecontrollerdb}"
    export SDL_DYNAMIC_API="${dstSdlReconnect}/lib/libdst-sdl-reconnect.dylib"
    export DST_SDL_RECONNECT_REAL_SDL="${sdl2x86}/lib/libSDL2-2.0.0.dylib"
    # Turn DST's fullscreen window into a borderless desktop window at the
    # chosen display resolution, without SDL's fullscreen Space transition or
    # display capture (Cmd+Tab keeps working).
    export DST_BORDERLESS=1
    # Hide the macOS pointer after 3 s without mouse movement in both plain
    # borderless DST and the polyptych relay (0 disables).
    export DST_CURSOR_IDLE_MS="''${DST_CURSOR_IDLE_MS:-3000}"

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

  dstLaunch = pkgs.writeShellScriptBin "dst-launch" (
    builtins.replaceStrings
    ["@WRAPPER@" "@MATCHER@"]
    ["${dstControllerWrapper}/bin/dst-controller-wrapper" "${dstDisplayMatch}/bin/dst-display-match"]
    (builtins.readFile ./dst-launch.sh)
  );

  launchOption = "${config.home.profileDirectory}/bin/dst-launch %command%";
  dstControllerSetup = pkgs.writeShellScriptBin "dst-controller-setup" ''
    exec ${pkgs.python3}/bin/python3 ${./dst-controller-steam.py} \
      --launch-option ${lib.escapeShellArg launchOption} \
      "$@"
  '';
in
  lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
    home.packages = [dstDisplayMatch dstControllerWrapper dstLaunch dstControllerSetup];

    # Steam's localconfig.vdf is per-account local state, not a home.file:
    # Steam rewrites it on every exit. Run the idempotent helper on each
    # activation; it is a no-op when the option is already set, and skips with
    # a warning while steam_osx is running.
    home.activation.dstControllerLaunchOption = lib.hm.dag.entryAfter ["writeBoundary"] ''
      $DRY_RUN_CMD "${dstControllerSetup}/bin/dst-controller-setup" --quiet || \
        echo "warning: dst-controller-setup failed; DST launch option may be unset" >&2
    '';
  }
