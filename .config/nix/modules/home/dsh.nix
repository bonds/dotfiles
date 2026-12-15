# dsh — the TUI's first-run wizard, skipped.
#
# `dsh tui` is the third-party `@deepseek-harness-tui/dsh-tui` app plugin in
# `~/.dsh/profiles/tui`; dsh ships no TUI app of its own (see
# docs/learnings/2026-12-14-dsh-tui-is-a-third-party-plugin.md). Every boot it
# shows a four-step onboarding wizard unless `~/.dsh-tui/onboarding.json` says
# the guide is done — and Esc does NOT write that file, only finishing all four
# steps does, so the wizard came back on every launch. Stamped here instead.
#
# Activation, not `home.file`: a store symlink is read-only, and the plugin
# writes this file itself once the wizard is completed. A future build that
# bumps ONBOARDING_VERSION has to be able to record it, so the stamp is
# create-if-missing — nix guarantees the file exists, the plugin keeps the
# right to upgrade it.
#
# Deliberately NOT declarative: the `tui` profile. A fresh machine needs, once,
# by hand — `dsh plugin` runs pnpm against the network, which an activation
# script must not do:
#   dsh plugin --profile tui allow-version @deepseek-harness-tui/dsh-tui@0.21.2 \
#     --dsh-version 0.3.0-rc.2 --accept-risk
#   dsh plugin --profile tui add @deepseek-harness-tui/dsh-tui
{lib, ...}: {
  home.activation.dshTuiOnboarding = lib.hm.dag.entryAfter ["writeBoundary"] ''
    onboarding="$HOME/.dsh-tui/onboarding.json"
    if [ ! -e "$onboarding" ]; then
      $DRY_RUN_CMD mkdir -p "$HOME/.dsh-tui"
      printf '{\n  "completed": true,\n  "version": 1\n}\n' |
        $DRY_RUN_CMD tee "$onboarding" > /dev/null
    fi
  '';
}
