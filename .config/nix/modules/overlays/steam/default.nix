let
  sources = builtins.fromJSON (builtins.readFile ./sources.json);
in
  final: prev: {
    # Valve's macOS Steam.app. This DMG is only the bootstrapper (~7 MB): on
    # first launch it downloads the real client into ~/Library/Application
    # Support/Steam and can update itself in place inside the bundle. That is
    # why the app is NOT staged through home.packages / Nix Apps sync (which
    # would overwrite the self-updated copy whenever checksums differ) — the
    # Nix Apps sync copies it to a writable /Applications/Steam.app once, like
    # Secretive (see modules/darwin-apps.nix).
    #
    # The bundle is a pristine `undmg` extraction so Valve's Developer ID
    # signature + notarization ticket stay intact. It is x86_64-only, so
    # Apple Silicon needs Rosetta 2.
    steam = final.mkDarwinPackage rec {
      pname = "steam";
      inherit (sources) version;

      src = prev.fetchurl {
        inherit (sources) url hash;
      };

      nativeBuildInputs = [prev.undmg];

      installPhase = ''
        mkdir -p $out/Applications
        cp -r Steam.app $out/Applications/
        rm -f $out/Applications/Steam.app/.DS_Store
      '';

      meta = {
        description = "Steam gaming client (Valve macOS bootstrapper)";
        homepage = "https://store.steampowered.com";
        license = prev.lib.licenses.unfree;
        platforms = ["aarch64-darwin" "x86_64-darwin"];
      };
    };
  }
