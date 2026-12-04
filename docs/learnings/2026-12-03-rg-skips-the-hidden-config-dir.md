# rg from the worktree root skips .config/, so 'no reference anywhere in the flake' can be false

**Date:** 2026-12-03

## Symptom

Searching the dotfiles worktree for llama-cpp with rg -n "llama-cpp" --glob '!*.lock' . returned nothing, and I reported that nothing in the flake referenced llama-cpp. It was wrong twice over: modules/packages/macos.nix lists whisper-cpp, and modules/overlays/darwin.nix carries a llama-cpp override. The same shape hides every other nix file, because the whole flake lives under the hidden .config/nix/.

## Cause

ripgrep skips hidden files and directories by default, and .config/ is hidden. The worktree root therefore has almost no visible nix content: rg . from ~/.local/share/dotfiles/worktree searches the repo's top level, not the flake. The globs did not help — they filter what rg already decided to visit.

## Fix

Search from inside the tree (cd .config/nix && rg ...), or pass --hidden (plus --glob '!.git/*'). Treat an empty rg result on this repo as unproven until the path is confirmed: it is the same trap as a grep that cannot read the file.
