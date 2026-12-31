{
  lib,
  stdenv,
  fetchurl,
}:
# xboxctl — inspect and update Xbox controller firmware from Linux and macOS
# without the Xbox Accessories app.
#
# Deliberately the PREBUILT release binary: upstream publishes per-platform
# binaries only (there is no nixpkgs package), and the macOS build is a small
# self-contained Rust executable. The hash is pinned in git; update.sh (run
# from `nr --update`) refreshes version and both hashes from the release's
# .sha256 sidecars.
#
# `dontStrip`/`dontFixup` are load-bearing: the macOS binary is ad-hoc
# linker-signed, and stripping a signed Mach-O on Apple Silicon invalidates its
# code signature and the kernel then kills it on exec ("Killed: 9"), with no
# source here to strip anything useful out of.
#
# On macOS the commands that talk to the controller need root (macOS's
# XboxUSBDevice driver holds it exclusively), so run them as
# `sudo /run/current-system/sw/bin/xboxctl …` — sudo's secure_path does not
# include the Nix profile.
stdenv.mkDerivation rec {
  pname = "xboxctl";
  version = "0.10.0";

  asset =
    if stdenv.hostPlatform.system == "aarch64-darwin"
    then "xboxctl-macos-aarch64"
    else if stdenv.hostPlatform.system == "x86_64-linux"
    then "xboxctl-linux-x86_64"
    else throw "xboxctl: no prebuilt release asset for ${stdenv.hostPlatform.system}";

  hash = "sha256-YLkog6epGrV5qEaqjemW9sfiHdQ5UGMlWq6sIP/WGUc=";
  linuxHash = "sha256-EcNxQ1GjBC5ZnKVQNC3tsX47jymXm+RKj4K/kC/75I0=";

  src = fetchurl {
    url = "https://github.com/bb441db/xboxctl/releases/download/${version}/${asset}";
    hash =
      if stdenv.hostPlatform.system == "aarch64-darwin"
      then hash
      else linuxHash;
  };

  dontUnpack = true;
  dontStrip = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 $src $out/bin/xboxctl
    runHook postInstall
  '';

  meta = with lib; {
    description = "Inspect and update Xbox controller firmware without the Xbox Accessories app";
    homepage = "https://xboxctl.bb441db.dev/";
    license = licenses.bsd0;
    mainProgram = "xboxctl";
    platforms = ["aarch64-darwin" "x86_64-linux"];
  };
}
