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
    # Signed .app launcher for the Syncthing launchd agent: gives TCC and Login
    # Items a stable "Syncthing" identity instead of nix bash / sh.
    syncthing-app = final.callPackage ../../pkgs/syncthing-app {};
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
  inputs.vudials.overlays.default
]
