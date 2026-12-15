# DeepSeek Harness refuses every nixpkgs node; the nodejs.org tarball boots

**Date:** 2026-12-14

## Symptom

`dsh` (DeepSeek Harness) dies on boot with `dsh: host preparation failed: node-addon-require-builtin unsupported: Unsupported/no-getter (arm64 getter is not optional-bti-ldr-x0-this-imm-ret)`, while `dsh --version` prints fine — the version flag exits before host preparation, so it proves nothing. Reproduced on nodejs-slim 24.22.3 and nodejs_26 26.15.0 from nixpkgs; the official nodejs.org 24.22.3 tarball boots.

## Cause

dsh patches Node's module loader with the `node-addon-require-builtin` native addon, which disassembles the arm64 builtin `require` getter and matches its prologue against `optional-bti-ldr-x0-this-imm-ret`. nixpkgs compiles node with different flags, so the prologue differs and the addon bails. The version is irrelevant; the build is.

## Fix / takeaway

Fetch the upstream tarball instead of using `pkgs.nodejs*`: `fetchurl https://nodejs.org/dist/v24.22.3/node-v24.22.3-darwin-arm64.tar.gz`, unpack, and set `dontStrip = true; dontFixup = true;` — arm64 macOS SIGKILLs a binary whose code signature no longer matches its bytes, so stripping node breaks it. Wrapper lives in `.config/nix/pkgs/dsh/default.nix`. Always verify with `dsh web --help`, not `--version`.
