let
  sources = builtins.fromJSON (builtins.readFile ./sources.json);
in
  final: prev: {
    # Valve's macOS Steam.app universal bootstrapper (x86_64 + arm64), fetched
    # from the Steam update manifest rather than the website's steam.dmg — that
    # DMG still ships the Intel-only 6.0 stub, which triggers macOS's Rosetta /
    # "Apple silicon update available" warning on first launch.
    #
    # This is only the bootstrapper (~5 MB zip -> SteamMacBootstrapper.tar.gz):
    # on first launch it downloads the real client into ~/Library/Application
    # Support/Steam and can update itself in place inside the bundle. That is
    # why the app is NOT staged through home.packages / Nix Apps sync (which
    # would overwrite the self-updated copy whenever checksums differ) — the
    # Nix Apps sync copies it to a writable /Applications/Steam.app once, like
    # Secretive (see modules/darwin-apps.nix).
    #
    # The bundle is extracted untouched so Valve's Developer ID signature +
    # notarization ticket stay intact.
    steam = final.mkDarwinPackage rec {
      pname = "steam";
      inherit (sources) version;

      src = prev.fetchurl {
        name = "appdmg_osx.zip";
        inherit (sources) url hash;
      };

      nativeBuildInputs = [prev.unzip];

      unpackPhase = ''
        unzip -q "$src"
        tar xzf SteamMacBootstrapper.tar.gz
        rm -f SteamMacBootstrapper.tar.gz SteamMacBootstrapper.version
        # AppleDouble metadata would invalidate the code signature.
        find . -type f -name '._*' -delete
      '';

      installPhase = ''
        mkdir -p $out/Applications
        cp -r Steam.app $out/Applications/
        find $out -name '.DS_Store' -delete
      '';

      meta = {
        description = "Steam gaming client (Valve macOS universal bootstrapper)";
        homepage = "https://store.steampowered.com";
        license = prev.lib.licenses.unfree;
        platforms = ["aarch64-darwin" "x86_64-darwin"];
      };
    };
  }
