# Hermes — the one thing worth declaring: the memory-hint plugin.
#
# Hermes' own config (`~/.hermes/config.yaml`) is machine-local and written by
# hermes at runtime (onboarding flags, the model, the shell hooks), so it stays
# out of nix. The plugin is code, not config, and it is the only way to put a
# memory answer into a hermes tool result (`transform_tool_result` replaces the
# result string; a shell hook's stdout is parsed and then dropped). So the
# directory is a read-only store symlink and the enablement is a line in
# config.yaml, documented in the memory skill.
#
# accismus-only: imported solely by the accismus home-manager block, like
# pi.nix and omp.nix.
{lib, ...}: {
  home.file.".hermes/plugins/memory-hint".source =
    lib.mkForce ../../pkgs/hermes/plugins/memory-hint;
}
