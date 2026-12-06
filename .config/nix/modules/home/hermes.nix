# Hermes — the memory-hint plugin, and the restart that makes it live.
#
# Hermes' own config (`~/.hermes/config.yaml`) is machine-local and written by
# hermes at runtime (onboarding flags, the model, the shell hooks), so it stays
# out of nix. The plugin is code, not config, and it is the only way to put a
# memory answer into a hermes tool result (`transform_tool_result` replaces the
# result string; a shell hook's stdout is parsed and then dropped). So the
# directory is a read-only store symlink, and the allow-list that enables it is
# `services.hermes-agent.settings.plugins.enabled` in the accismus host.
#
# Agent-plugin discovery runs once per process, and the dashboard backend is
# long-lived (launchd `KeepAlive`; its plist does not change when only the
# plugin does, so launchd never re-execs it). Without the restart below, a
# switch leaves the backend on the plugin set it booted with — observed
# 2026-12-05: a process from Dec 3 served sessions with no memory-hint.
# `hermesAgentSetup` is the module's own activation entry and runs after
# linkGeneration, i.e. after both the symlink swap and the config merge.
#
# accismus-only: imported solely by the accismus home-manager block, like
# pi.nix and omp.nix.
{lib, ...}: {
  home.file.".hermes/plugins/memory-hint".source =
    lib.mkForce ../../pkgs/hermes/plugins/memory-hint;

  home.activation.hermesPluginRestart = lib.hm.dag.entryAfter ["hermesAgentSetup"] ''
    if /bin/launchctl print gui/$(/usr/bin/id -u)/org.nix-community.home.hermes-backend >/dev/null 2>&1; then
      $DRY_RUN_CMD /bin/launchctl kickstart -k gui/$(/usr/bin/id -u)/org.nix-community.home.hermes-backend
    fi
  '';
}
