{
  writeShellScriptBin,
  nodejs_26,
  pnpm,
}:
# DeepSeek Harness (`dsh`) — DeepSeek's "everything is a plugin" agent harness
# (github.com/deepseek-ai/deepseek-harness). Web UI, TUI and headless profiles;
# config lives under $DSH_HOME (~/.dsh), edited through the UI, not here.
#
# WHY A WRAPPER AND NOT buildNpmPackage. dsh ships as an npm package with ~98
# dependencies resolved by pnpm, and its published tarball carries no lockfile,
# so neither `buildNpmPackage` (wants package-lock.json) nor `fetchPnpmDeps`
# can pin the closure. It is also in developer preview and breaks compatibly
# between releases, so the version string below is the pin: bump it and `nr`
# picks up the new release. npx caches the install under ~/.npm/_npx.
#
# WHY nodejs_26 AND NOT THE SYSTEM NODE. dsh patches Node's module loader with
# a native addon (node-addon-require-builtin) that scans the arm64 prologue of
# the builtin `require` getter. The nodejs-slim 24.22.3 that is on PATH fails
# that scan and dsh refuses to boot:
#   dsh: host preparation failed: node-addon-require-builtin unsupported:
#   Unsupported/no-getter (arm64 getter is not optional-bti-ldr-x0-this-imm-ret)
# nodejs_26 (26.15.0) satisfies it, as does the official nodejs.org 24.22.3
# tarball — the difference is the nix build, not the version.
let
  version = "0.3.0-rc.2";
  pkg = "@deepseek-ai/dsh@${version}";
in
  writeShellScriptBin "dsh" ''
    # pnpm is only needed by `dsh plugin ... add`, which shells out to it.
    export PATH="${nodejs_26}/bin:${pnpm}/bin:$PATH"
    exec ${nodejs_26}/bin/npx -y '${pkg}' "$@"
  ''
