# fish --no-config leaves fish_function_path unset, and nix-darwin's fish config resets PATH

**Date:** 2026-12-24

## Symptom

`nr-wrapper-test.sh` passed locally but failed in CI with `fish: Unknown
command: nr`; `bench-test.sh` failed on Linux because the sysctl fallback test
found `/usr/bin/nproc` instead of the stub. Running the same tests in a clean
environment on macOS made them pick up the real `tmux`/`hyperfine` instead of
the fixtures.

## Cause

`fish --no-config` does not initialize `fish_function_path`, so functions under
`$XDG_CONFIG_HOME/fish/functions` are not autoloaded. Without `--no-config`,
nix-darwin's `/etc/fish/config.fish` sources `/etc/fish/foreign-env/shellInit`
(path_helper), which resets `PATH` before user config runs and drops the test's
fixture `bin` directory. Locally a home-manager `nr` wrapper on `PATH` also
masked the missing function, and `/usr/bin` supplied `nproc` on Linux.

## Fix

Give fish-based test fixtures a `$XDG_CONFIG_HOME/fish/config.fish` that
restores `PATH` (fixture bin first) and `fish_function_path`, or use
`fish --no-config` with no fixture functions. Keep the test `PATH` restricted to
the fixture bin (with stubs for tools like `nice`) so host binaries cannot
satisfy fallbacks.
