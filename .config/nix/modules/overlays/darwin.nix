{inputs, ...}: let
  # Expose mkDarwinPackage so overlays can use final.mkDarwinPackage instead
  # of manually importing with stdenvNoCC/lib each time.
  mkDarwinOverlay = final: _prev: {
    mkDarwinPackage = final.callPackage ../../lib/mkDarwinPackage.nix {};
  };
in [
  mkDarwinOverlay
  (final: _prev: {
    transcribe-cpp = final.callPackage ../../pkgs/transcribe-cpp {};
    transcribe-cpp-python = final.callPackage ../../pkgs/transcribe-cpp-python {};
  })
  (final: _prev: {
    photo-export = final.callPackage ../../pkgs/photokit-export {inherit (final) mkDarwinPackage;};
  })
  (final: _prev: {
    # Native .app wrapper around `raven web` (AppKit + WKWebView). Compiles
    # Swift against the system SDK like photo-export; sees the raven CLI it
    # drives as an attribute path baked into the source.
    raven-desktop = final.callPackage ../../pkgs/raven-desktop {
      inherit (final) mkDarwinPackage;
      raven = final.callPackage ../../pkgs/raven {};
    };
  })
  (final: _prev: {
    # Palimpsest — SwiftPM app built module-by-module with Xcode's swiftc;
    # source is the locked local-repo flake input.
    palimpsest = final.callPackage ../../pkgs/palimpsest {
      inherit (final) mkDarwinPackage;
      src = inputs.palimpsest;
    };
  })
  (final: _prev: let
    inherit (final) lib;
    mk = args:
      import ../../lib/mkLauncherApp.nix ({
          inherit (final) mkDarwinPackage;
          inherit lib;
        }
        // args);
    icons = ../../modules/overlays/icons;
  in {
    # Signed .app launcher for the Syncthing launchd agent: gives TCC and Login
    # Items a stable "Syncthing" identity instead of nix bash / sh.
    syncthing-app = final.callPackage ../../pkgs/syncthing-app {};
    # Signed launcher apps for the remaining launchd jobs so Login Items shows
    # a named app with a proper icon instead of a generic executable/script.
    mem-app = mk {
      name = "Mem";
      bundleId = "org.ggr.mem";
      icon = icons + "/mem-icon.icns";
    };
    photos-backup-app = mk {
      name = "Photos Backup";
      bundleId = "org.ggr.photos-backup";
      icon = icons + "/photos-backup-icon.icns";
    };
    prune-generations-app = mk {
      name = "Nix Prune Generations";
      bundleId = "org.ggr.prune-generations";
      icon = icons + "/prune-icon.icns";
    };
    hermes-backend-app = mk {
      name = "Hermes Backend";
      bundleId = "org.ggr.hermes-backend";
      icon = ../../modules/overlays/hermes-icon.icns;
    };
    vuclient-app = mk {
      name = "VU Client";
      bundleId = "org.ggr.vuclient";
      icon = icons + "/vu-icon.icns";
    };
    vuserver-app = mk {
      name = "VU Server";
      bundleId = "org.ggr.vuserver";
      icon = icons + "/vu-icon.icns";
    };
    nix-daemon-app = mk {
      name = "Nix Daemon";
      bundleId = "org.ggr.nix-daemon";
      icon = icons + "/nix-daemon-icon.icns";
    };
    nix-gc-app = mk {
      name = "Nix GC";
      bundleId = "org.ggr.nix-gc";
      icon = icons + "/nix-gc-icon.icns";
    };
    nix-activate-system-app = mk {
      name = "Nix Activate";
      bundleId = "org.ggr.nix-activate-system";
      icon = icons + "/nix-activate-icon.icns";
    };
    nix-activate-agenix-app = mk {
      name = "Nix Secrets";
      bundleId = "org.ggr.nix-activate-agenix";
      icon = icons + "/nix-secrets-icon.icns";
    };
    nix-store-unlock-app = mk {
      name = "Nix Store Unlock";
      bundleId = "org.ggr.nix-store-unlock";
      icon = icons + "/nix-unlock-icon.icns";
    };
    nix-lix-hook-app = mk {
      name = "Lix Hook";
      bundleId = "org.ggr.nix-lix-hook";
      icon = icons + "/lix-hook-icon.icns";
    };
  })
  # llama-cpp's `test-quant-type-selection` compares against a snapshot checked
  # into its tree, and that snapshot no longer matches the GGUF model the test
  # fetches from HuggingFace — so the check phase fails and everything
  # downstream stops (ggml-org/llama.cpp#32844). nixpkgs' llama-cpp also fails
  # to build on Hydra (NixOS/nixpkgs#527419), so it is never a binary-cache hit
  # and always compiles locally, where that broken test blocks it.
  # Remove this once upstream regenerates the snapshot or the build is cached
  # again — the binary itself builds and links fine, only the check fails.
  (_final: prev: {
    llama-cpp = prev.llama-cpp.overrideAttrs (_: {
      doCheck = false;
    });
  })
  (import ./zen-browser/default.nix)
  (import ./ghostty/default.nix)
  (import ./orca-ade/default.nix)
  (import ./opencode/default.nix inputs.nixpkgs)
  (import ./openfang/default.nix inputs.nixpkgs)
  (import ./lix/default.nix)
  (import ./osaurus/default.nix)
  (import ./secretive/default.nix)
  (import ./steam/default.nix)
  inputs.vudials.overlays.default
]
