{
  lib,
  stdenv,
  fetchurl,
  writeShellScriptBin,
  formats,
  nodejs_26,
  pnpm,
}:
# DeepSeek Harness (`dsh`) — DeepSeek's "everything is a plugin" agent harness
# (github.com/deepseek-ai/deepseek-harness). Config lives under $DSH_HOME
# (~/.dsh); the model provider is declared here and passed in as an overlay, so
# Deep Infra works without ever opening Settings.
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
#
# WHY --patch AND NOT ~/.dsh/profiles/web/cordis.patch.yml. That file is what
# Settings → Models writes, so a read-only home.file symlink would break the UI.
# `--patch` is a second overlay applied after the profile layer, which nix can
# own outright. One consequence, by design: a Cordis config override replaces
# the whole entry config for that plugin id, so this file owns `llm-pi-ai`
# completely and the UI's model page no longer adds providers. Delete the
# `llm-pi-ai` entry here to hand control back to the UI.
let
  nodeVersion = "24.22.3";
  # Paired with `@deepseek-harness-tui/dsh-tui` 0.21.3, the TUI app plugin in
  # `~/.dsh/profiles/tui` (dsh ships no TUI of its own). 0.21.3 added
  # `0.3.0-rc.2` to its declared engine range; earlier builds stop at rc.1 and
  # need an exact-version exemption plus a warning on every boot. Move these
  # two together, not one at a time.
  dshVersion = "0.3.0-rc.2";
  pkg = "@deepseek-ai/dsh@${dshVersion}";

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

  # The provider block pi and OMP already share (lib/deepinfra-models.nix), so
  # models and endpoints cannot drift between the three harnesses. dsh's pi-ai
  # route takes the same field names EXCEPT: the endpoint is `baseURL` (not
  # `baseUrl`), the credential is an environment-variable NAME (`apiKeyEnv`),
  # and a model has no `cost` field — dsh reports no per-turn price.
  deepinfra = import ../../lib/deepinfra-models.nix;

  patch = (formats.yaml {}).generate "dsh-patch.yml" [
    {
      id = "llm-pi-ai";
      config.providers.deepinfra = {
        apiKeyEnv = "DEEPINFRA_API_KEY";
        displayName = deepinfra.name;
        inherit (deepinfra) api;
        baseURL = deepinfra.baseUrl;
        models =
          map (m: {
            inherit (m) id name contextWindow maxTokens;
            inherit (m) input;
          })
          deepinfra.models;
      };
    }
    {
      id = "agent-default-model";
      config = {
        provider = "deepinfra";
        model = "deepseek-ai/DeepSeek-V4.1-Flash-1214";
      };
    }
  ];
in
  writeShellScriptBin "dsh" ''
    # Deep Infra key: the same agenix secret pi and hermes read, resolved at run
    # time. Only the reference is in the (public) repo.
    if [ -r /run/agenix/hermes-deepinfra ]; then
      DEEPINFRA_API_KEY="$(sed -n 's/^DEEPINFRA_API_KEY=//p' /run/agenix/hermes-deepinfra)"
      export DEEPINFRA_API_KEY
    fi

    # pnpm is only needed by `dsh plugin ... add`, which shells out to it.
    export PATH="${node}/bin:${pnpm}/bin:$PATH"

    # `web` when no profile is named. Launcher flags (`--version`, `--help`) and
    # the `plugin` subcommand are not profiles and must not receive --patch.
    if [ $# -eq 0 ]; then
      set -- web
    fi
    case "$1" in
      -*) exec ${node}/bin/npx -y '${pkg}' "$@" ;;
      plugin) exec ${node}/bin/npx -y '${pkg}' "$@" ;;
    esac

    exec ${node}/bin/npx -y '${pkg}' --profile "$1" --patch ${patch} "''${@:2}"
  ''
