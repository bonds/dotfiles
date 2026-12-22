# macOS path_helper puts /usr/bin ahead of Nix profiles in login bash

**Date:** 2026-12-22

## Symptom

`bash -lc 'mem doctor'` failed with `AttributeError: module 'datetime' has no attribute 'UTC'` while `bash -c 'mem doctor'` passed; `bash -lc 'command -v python3'` returned `/usr/bin/python3` (macOS 3.9) instead of the Nix Python.

## Cause

macOS `/etc/profile` runs `/usr/libexec/path_helper`, which moves the `/etc/paths` entries (`/usr/local/bin`, `/usr/bin`, …) ahead of the Nix profile directories. `/etc/bashrc` normally re-sources nix-darwin's `set-environment`, but `__NIX_DARWIN_SET_ENVIRONMENT_DONE=1` is already exported so it skips that, leaving the reordered PATH in place. `sh -lc` hits the same path; zsh does not because its `/etc/zprofile` has no path_helper.

## Fix

`~/.bash_profile` and `~/.profile` (symlinked on Darwin to `.config/nix/modules/home/bash-profile.sh` by `modules/home/base.nix`) restore `~/.nix-profile/bin`, `/etc/profiles/per-user/$USER/bin`, `/run/current-system/sw/bin` and `/nix/var/nix/profiles/default/bin` to the front in `set-environment` order without duplicates when the marker is set. Verify with `bash -lc 'command -v python3'`; `bin/tests/login-profile-test.sh` covers the rewrite for sh and bash.
