# cache-nix-action v7 fails to merge stores with Determinate Nix 3.25.0

**Date:** 2026-12-24

## Symptom

The `Cache Nix store` step fails on a cache hit with:

```text
Parse error near line 244: table ValidPaths has 9 columns but 10 values were supplied
```

## Cause

Determinate Nix 3.25.0 enables the `provenance` experimental feature by
default, adding a tenth column to `ValidPaths`. cache-nix-action v7's
`merge.sql` creates a 9-column `ValidPaths` table and then inserts `select *`
from the restored store database (nix-community/cache-nix-action#372).

## Fix

Pin the installer in `.github/workflows/nix-flake-check.yml` with
`source-tag: v3.24.5` on the `DeterminateSystems/nix-installer-action` step
until cache-nix-action supports the 10-column schema.
