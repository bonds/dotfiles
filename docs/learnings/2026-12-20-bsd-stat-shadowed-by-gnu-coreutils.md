# BSD stat is shadowed by GNU stat on PATH; use /usr/bin/stat

**Date:** 2026-12-20

## Symptom

stat: cannot read file system information for '%Sm %N': No such file or directory

## Cause

A GNU stat from nix coreutils precedes /usr/bin/stat in the agent PATH. GNU stat reads -f as filesystem mode and treats the BSD format string as a filename, so the error names the format rather than a missing file.

## Fix

Call /usr/bin/stat -f '%Sm %N' (or /usr/bin/stat -f '%Sp %N'); check command -v stat before assuming BSD stat.
