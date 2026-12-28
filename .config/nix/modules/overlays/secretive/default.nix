final: prev: {
  # Secretive — store SSH keys in the Secure Enclave. Upstream ships a
  # prebuilt, signed macOS app; nixpkgs' stable channel lags releases, so this
  # overlay tracks the latest GitHub release and `nr --update` bumps it via
  # update.sh. The Nix Apps sync agent copies it to /Applications/Secretive.app
  # (Secretive refuses to run from ~/Applications or /nix/store).
  secretive = final.mkDarwinPackage rec {
    pname = "secretive";
    version = "4.1.0";

    src = prev.fetchurl {
      url = "https://github.com/maxgoedjen/secretive/releases/download/v${version}/Secretive.zip";
      hash = "sha256-fpa8tj657PXts5XmUGBPAHJm0t20u18FZQzDWQxMmVI=";
    };

    nativeBuildInputs = [prev.unzip];

    unpackPhase = ''
      unzip -q "$src"
      # AppleDouble metadata would invalidate the code signature.
      find . -type f -name '._*' -delete
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p "$out/Applications"
      cp -R Secretive.app "$out/Applications/"
      runHook postInstall
    '';

    meta = {
      description = "Store SSH keys in the Secure Enclave";
      homepage = "https://github.com/maxgoedjen/secretive";
      changelog = "https://github.com/maxgoedjen/secretive/releases/tag/v${version}";
      license = prev.lib.licenses.mit;
      platforms = ["aarch64-darwin" "x86_64-darwin"];
      sourceProvenance = with prev.lib.sourceTypes; [binaryNativeCode];
    };
  };
}
