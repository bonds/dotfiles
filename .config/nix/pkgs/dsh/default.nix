{
  lib,
  stdenv,
  fetchurl,
  writeShellScriptBin,
  nodejs_26,
  pnpm,
}:
# DeepSeek Harness (`dsh`) — DeepSeek's "everything is a plugin" agent harness
# (github.com/deepseek-ai/deepseek-harness). Web UI, TUI and headless profiles;
# config lives under $DSH_HOME (~/.dsh) and is edited through the UI, not here.
#
# WHY A WRAPPER AND NOT buildNpmPackage. dsh ships as an npm package with ~98
# dependencies resolved by pnpm, and its published tarball carries no lockfile,
# so neither `buildNpmPackage` (wants package-lock.json) nor `fetchPnpmDeps`
# can pin the closure. It is also in developer preview and breaks compatibly
# between releases, so `dshVersion` below is the pin: bump it and `nr` picks up
# the new release. npx caches the install under ~/.npm/_npx.
#
# WHY THE OFFICIAL NODEJS TARBALL AND NOT pkgs.nodejs. dsh patches Node's
# module loader with a native addon (node-addon-require-builtin) that scans the
# arm64 machine code of the builtin `require` getter for a specific prologue.
# Every nixpkgs node — nodejs-slim 24.22.3, nodejs_26 26.15.0 — is built so
# that scan fails and dsh refuses to boot:
#   dsh: host preparation failed: node-addon-require-builtin unsupported:
#   Unsupported/no-getter (arm64 getter is not optional-bti-ldr-x0-this-imm-ret)
# The nodejs.org binary for the same 24.22.3 boots fine, so the difference is
# nixpkgs' build flags, not the version. Hence: fetch the upstream tarball.
#
# WHY dontStrip/dontFixup. arm64 macOS refuses to exec a binary whose code
# signature no longer matches its bytes (SIGKILL, "Killed: 9"), and `strip`
# rewrites them. Node's binaries are signed upstream; leave them alone.
let
  nodeVersion = "24.22.3";
  dshVersion = "0.3.0-rc.2";

  officialNode = stdenv.mkDerivation {
    pname = "nodejs-official";
    version = nodeVersion;
    src = fetchurl {
      url = "https://nodejs.org/dist/v${nodeVersion}/node-v${nodeVersion}-darwin-arm64.tar.gz";
      hash = "sha256-/24X1IdLdtJyISuQjMAg1ugV+6Wmx+qqBq3XJYQDB/0=";
    };
    dontBuild = true;
    dontStrip = true;
    dontFixup = true;
    installPhase = ''
      mkdir -p $out
      cp -R ./. $out/
    '';
  };

  # NixOS keeps nixpkgs' node: the addon's prologue scan is an aarch64-darwin
  # concern, and there is no upstream linux tarball we would rather trust.
  node =
    if stdenv.hostPlatform.isDarwin
    then officialNode
    else nodejs_26;
in
  writeShellScriptBin "dsh" ''
    # pnpm is only needed by `dsh plugin ... add`, which shells out to it.
    export PATH="${node}/bin:${pnpm}/bin:$PATH"
    exec ${node}/bin/npx -y '@deepseek-ai/dsh@${dshVersion}' "$@"
  ''
