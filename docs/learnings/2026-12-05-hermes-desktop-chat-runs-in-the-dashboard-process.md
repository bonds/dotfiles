# Hermes desktop chat runs the agent in the dashboard process, so a plugin loads once at its boot

**Date:** 2026-12-05

## Symptom

The memory-hint plugin was linked into ~/.hermes/plugins and enabled in config.yaml, yet desktop sessions behaved as if it were absent. GET /api/dashboard/plugins/hub on the running dashboard listed session-cost but not memory-hint, and its pid had started two days before the switch that added the plugin.

## Cause

A desktop chat PTY runs only the Ink TUI: _resolve_chat_argv sets HERMES_TUI_GATEWAY_URL, which attaches the TUI to the dashboard process in-memory tui_gateway, so the agent loop, the tool calls and transform_tool_result all execute in the dashboard process. That process is a launchd KeepAlive agent whose plist does not change when only the plugin does, so launchd never re-execs it, and agent-plugin discovery is one-shot: discover_and_load(force=False) is guarded by _discovered and nothing in the package passes force=True (the dashboard /api/dashboard/plugins/rescan only rescans dashboard UI plugins).

## Fix

Restart the agent on every switch: home.activation.hermesPluginRestart in modules/home/hermes.nix, lib.hm.dag.entryAfter ["hermesAgentSetup"] (that entry is itself after linkGeneration, so the symlink swap and the config.yaml merge are both visible), guarded by launchctl print and then launchctl kickstart -k gui/$(id -u)/org.nix-community.home.hermes-backend. Verify in the new pid: /api/dashboard/plugins/hub must list the plugin with runtime_status: enabled.

## Evidence

- `session://omp/01a24923-a6e1-7127-99c3-022d67a66c31`

## See also

- modules/home/hermes.nix
