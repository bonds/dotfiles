{
  lib,
  stdenv,
  fetchFromGitHub,
  buildNpmPackage,
  importNpmLock,
  nodejs,
  autoPatchelfHook,
  procps,
  ghidra,
  jdk25,
}:
# REA (rea.tools) — reverse-engineering agent CLI + MCP server.
#
# Adapted from upstream's nix/package.nix (which only exposes Linux
# packages): the source, npm lock and build steps are the same, but the
# package is built for Darwin here too. Upstream's `nodejs.dev` is not an
# output of nixpkgs' stable nodejs, so importNpmLock's npmConfigHook is used;
# REA's own prebuilt native addons (node-pty, lzma) are left untouched on
# Darwin, and autoPatchelf runs only on Linux.
#
# The installed rea.mjs gets the current generation's Ghidra and JDK paths as
# defaults (explicit environment variables still win). Setting them inside the
# package rather than in a shell wrapper keeps `rea` a symlink to the real
# entrypoint, which REA's own client-ownership checks recognise, and makes the
# OpenCode MCP process see the same provider paths as the terminal.
#
# `version` and `hash` are rewritten by update.sh (run from `nr --update`).
let
  version = "7.2.0";
  src = fetchFromGitHub {
    owner = "morluto";
    repo = "rea";
    rev = "rea-agents-${version}";
    hash = "sha256-nwvTyF9j/Hpo4H+F8xwiWxJoEsqwXTzWeMs17fr4VmU=";
  };

  manifest = builtins.fromJSON (builtins.readFile (src + "/package.json"));
  packageLock = lib.importJSON (src + "/package-lock.json");

  inherit (stdenv.hostPlatform) node libc;

  accepts = target: values: let
    entries = lib.toList values;
  in
    entries
    == ["any"]
    || (
      !(builtins.elem "!${target}" entries)
      && (builtins.elem target entries || lib.all (lib.hasPrefix "!") entries)
    );

  # Optional platform-specific packages for other OS/architectures are not
  # fetched into the npm cache; npm skips them for this host anyway.
  incompatible = lib.filterAttrs (_: dep:
    (dep.optional or false)
    && !(
      accepts node.platform (dep.os or [])
      && accepts node.arch (dep.cpu or [])
      && accepts libc (dep.libc or [])
    ))
  packageLock.packages;

  nodeGyp = "${nodejs}/lib/node_modules/npm/node_modules/node-gyp/bin/node-gyp.js";
  runtimePath = lib.makeBinPath (
    [nodejs]
    ++ lib.optionals stdenv.hostPlatform.isLinux [procps]
  );
in
  buildNpmPackage {
    pname = manifest.name;
    inherit version nodejs;

    inherit src;

    npmDeps = importNpmLock {
      npmRoot = src;
      inherit packageLock;
      packageSourceOverrides = lib.mapAttrs (_: _: null) incompatible;
    };
    # buildNpmPackage's default hook expects a single npmDepsHash; the
    # importNpmLock hook consumes the per-package cache built above instead.
    inherit (importNpmLock) npmConfigHook;

    npmFlags = [
      "--ignore-scripts"
      "--no-audit"
      "--no-fund"
    ];
    npmBuildScript = "compile";

    nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [autoPatchelfHook];
    buildInputs =
      [ghidra jdk25]
      ++ lib.optionals stdenv.hostPlatform.isLinux [stdenv.cc.cc.lib];

    preBuild =
      ''
        test "$npm_config_node_gyp" = "${nodeGyp}"
        test -f "$npm_config_node_gyp"
        node scripts/check-dependency-install.mjs
        rm -rf node_modules/frida node_modules/*-linux-*-musl node_modules/@*/*-linux-*-musl
      ''
      + lib.optionalString stdenv.hostPlatform.isLinux ''
        autoPatchelf node_modules
      '';

    postBuild = ''
      npm run artifacts:skills --ignore-scripts
      node scripts/generate-skill-metadata.mjs --check
      node scripts/generate-cursor-plugin-skill.mjs --check
    '';

    installPhase = ''
      runHook preInstall
      npm prune --omit=dev --no-save --ignore-scripts --no-audit --no-fund
      rm -rf node_modules/frida node_modules/*-linux-*-musl node_modules/@*/*-linux-*-musl
      archive=$(npm pack --silent --ignore-scripts)
      root="$out/lib/node_modules/rea-agents"
      mkdir -p "$root" "$out/bin"
      tar -xzf "$archive" --strip-components=1 -C "$root"
      cp -r node_modules "$root/node_modules"
      substituteInPlace "$root/scripts/rea.mjs" \
        --replace-fail '#!/usr/bin/env node' '#!${nodejs}/bin/node
      process.env.PATH = ["${runtimePath}", process.env.PATH].filter(Boolean).join(":");
      process.env.GHIDRA_INSTALL_DIR ??= "${ghidra}/lib/ghidra";
      process.env.JAVA_HOME ??= "${jdk25.home}";'
      chmod +x "$root/scripts/rea.mjs"
      ln -s "$root/scripts/rea.mjs" "$out/bin/rea"
      ln -s "$root/scripts/rea.mjs" "$out/bin/rea-agents"
      runHook postInstall
    '';

    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      node "$out/lib/node_modules/rea-agents/scripts/prepack.mjs"
      for command in rea rea-agents; do
        test "$(PATH=/no-ambient-tools "$out/bin/$command" --version)" = "$version"
      done
      runHook postInstallCheck
    '';

    meta = {
      inherit (manifest) description homepage;
      license = lib.licenses.mit;
      mainProgram = "rea";
      platforms = [
        "aarch64-darwin"
        "x86_64-darwin"
        "x86_64-linux"
        "aarch64-linux"
      ];
    };
  }
