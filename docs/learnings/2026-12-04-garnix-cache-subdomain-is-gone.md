# `garnix.io` still answers but `cache.garnix.io` is NXDOMAIN — the cache is gone

**Date:** 2026-12-04

## Symptom

Every nix command (and `nr --update`) printed, five times per run:

```
warning: error: unable to download 'https://cache.garnix.io/nix-cache-info':
  Could not resolve host: cache.garnix.io (curl error code=6); retrying in 595 ms
...
warning: Failed to setup the substituter at URI 'https://cache.garnix.io'
```

Roughly 10 s of retry delay before each evaluation or build fell back to
`cache.nixos.org`.

## Cause

The binary-cache subdomain no longer exists. `dig cache.garnix.io A` →
**NXDOMAIN**, while `dig garnix.io A` → `135.181.37.173` and `https://garnix.io`
returns 200. The apex surviving is what makes this read like a local DNS or
network fault; it is not — the cache host itself was withdrawn, and the same
NXDOMAIN comes back from both accismus and sophrosyne.

## Fix

Drop it from `~/.config/nix/nix.conf` (all three places it appeared):
`extra-trusted-substituters`, `extra-trusted-public-keys`, and — if present —
`extra-substituters`. Then `nr` on each machine so the applied copy updates;
`nix config show | grep substituters` should list only `cache.nixos.org`,
`nix-community.cachix.org` and `zen-browser.cachix.org`.

Tell a dead substituter from a dead network by querying the record directly
(`dig +short <host>`) rather than trusting the curl error — a resolvable apex
plus an NXDOMAIN subdomain means "service withdrawn", not "DNS broken here".
