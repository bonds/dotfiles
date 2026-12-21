# config is a fish alias; bash and zsh need git --git-dir/--work-tree

**Date:** 2026-12-20

## Symptom

zsh:1: command not found: config

## Cause

config is defined in fish's conf.d/10-aliases.fish. Agent tool shells run bash/zsh and never load it, so a script invoking config fails or silently no-ops, as nr used to.

## Fix

From a non-fish shell run git --git-dir=$HOME/.local/share/dotfiles/bare --work-tree=$HOME (or --git-dir=$HOME/.local/share/dotfiles on sophrosyne), or wrap the command in fish -c 'config ...'.
