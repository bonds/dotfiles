# REA (rea.tools) — OpenCode-only wiring.
#
# The CLI/MCP package itself is installed system-wide (modules/packages/macos.nix)
# so the stable `/run/current-system/sw/bin/rea` alias is what OpenCode's MCP
# entry points at; the package embeds the current generation's Ghidra/JDK paths
# as defaults (see pkgs/rea/default.nix), so no shell wrapper is needed.
#
# Link REA's bundled skill from the package rather than copying it: it stays in
# step with the server version, and only OpenCode's skill directory gets it.
{pkgs, ...}: let
  rea = pkgs.callPackage ../../pkgs/rea {};
in {
  home.file.".config/opencode/skills/reverse-engineer-anything".source = "${rea}/lib/node_modules/rea-agents/skills/reverse-engineer-anything";
}
