# Don't Starve Together (macOS) — Xbox Series/One controller mapping workaround.
#
# DST bundles SDL 2.0.10, whose built-in controller database predates the
# Bluetooth Xbox Series controller (Microsoft 045e:0b13, firmware 5.22 =>
# version 0x0522). SDL still enumerates the joystick, but DST calls
# SDL_GameControllerMappingForGUID(), gets NULL, logs
# "...not supported, no mapping available", and leaves Input Device greyed out.
#
# SDL reads SDL_GAMECONTROLLERCONFIG at startup. Steam for Mac cannot set env
# vars with `VAR=value %command%`, so point DST's Steam launch options at this
# wrapper:
#
#   /etc/profiles/per-user/scott/bin/dst-controller-wrapper %command%
#
# `dst-controller-setup` writes that value into Steam's per-account
# localconfig.vdf and is run from home-manager activation (so `nr` applies it).
# Steam rewrites localconfig.vdf on exit, so the helper skips while steam_osx
# is running and can be rerun by hand after quitting Steam. This is macOS-only;
# Linux DST does not need the wrapper.
#
# The mapping lines below are the macOS entries from SDL_GameControllerDB for
# Xbox Series/One controllers (045e:0b13, 0b20, 0b22). The wrapper preserves
# Steam's DYLD_* injection by using Nix's bash (not SIP-protected /bin/bash).
{
  config,
  lib,
  pkgs,
  ...
}: let
  mappings = ''
    030000005e040000130b000011050000,Xbox One Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000200b000011050000,Xbox One Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000200b000013050000,Xbox One Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000200b000015050000,Xbox One Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000220b000013050000,Xbox One Elite 2 Controller,a:b0,b:b1,back:b4,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b5,leftshoulder:b9,leftstick:b7,lefttrigger:a4,leftx:a0,lefty:a1,paddle1:b11,paddle2:b13,paddle3:b12,paddle4:b14,rightshoulder:b10,rightstick:b8,righttrigger:a5,rightx:a2,righty:a3,start:b6,x:b2,y:b3,platform:Mac OS X,
    030000005e040000130b000001050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000130b000005050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000130b000007050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000130b000009050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,misc1:b15,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000130b000013050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000130b000015050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000130b000017050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000130b000022050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000130b000023050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000220b000017050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
    030000005e040000220b000021050000,Xbox Series Controller,a:b0,b:b1,back:b10,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b12,leftshoulder:b6,leftstick:b13,lefttrigger:a5,leftx:a0,lefty:a1,rightshoulder:b7,rightstick:b14,righttrigger:a4,rightx:a2,righty:a3,start:b11,x:b3,y:b4,platform:Mac OS X,
  '';

  dstControllerWrapper = pkgs.writeShellScriptBin "dst-controller-wrapper" ''
    if [ -n "''${SDL_GAMECONTROLLERCONFIG:-}" ]; then
      export SDL_GAMECONTROLLERCONFIG="''${SDL_GAMECONTROLLERCONFIG}
    ${mappings}"
    else
      export SDL_GAMECONTROLLERCONFIG="${mappings}"
    fi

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
