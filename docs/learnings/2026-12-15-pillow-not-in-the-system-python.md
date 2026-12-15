# The nix-darwin system python3 has no Pillow, and nix-shell has no nixpkgs in its search path

**Date:** 2026-12-15

## Symptom

python3 -c 'import PIL' on accismus: ModuleNotFoundError: No module named 'PIL' (python3 3.14.10 from /run/current-system). The usual rescue fails too: nix-shell -p 'python3.withPackages(ps: [ps.pillow])' exits with 'error: file 'nixpkgs' was not found in the Nix search path'. nix run --impure --expr '...' -- script.py reads the script path as an installable and errors with "attribute '/tmp/probe' in selection path".

## Cause

The interpreter on PATH comes from modules/packages/macos.nix and carries only the packages listed there (python-kasa); Pillow was never added. nix-shell depends on $NIX_PATH, which this shell does not export, and nix run takes positional arguments as installables rather than as the program's argv.

## Fix

Add pillow to the withPackages list in .config/nix/modules/packages/macos.nix and rebuild, so system python3 has it. Without a rebuild, build the env and call its interpreter directly: OUT=$(nix build --impure --no-link --print-out-paths --expr '(builtins.getFlake "nixpkgs").legacyPackages.aarch64-darwin.python3.withPackages (p: [p.pillow])') then "$OUT/bin/python3". For plain crop/resize/format on screenshots, /usr/bin/sips needs no python at all.
