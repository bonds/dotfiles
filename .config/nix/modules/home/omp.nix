# OMP (`oh-my-pi`, omp.sh) — can1357's fork of pi, wired to the same Deep Infra
# provider and DeepSeek default as pi itself.
#
# accismus-only: imported solely by the accismus home-manager block
# (hosts/accismus/configuration.nix), so it needs no `enable` option — same
# shape as pi.nix and polyptych.nix.
#
# Deliberately NOT upstream's `homeManagerModules.default`: that module is the
# only thing their flake would give us, and the input would drag in crane,
# bun2nix, rust-overlay and a second nixpkgs for a package we do not build
# (pkgs/omp takes the prebuilt release binary instead — see its header). What
# the module does do, and what is reproduced below, is write `config.yml` as a
# WRITABLE REGULAR FILE rather than a store symlink: OMP takes an advisory lock
# on it and rewrites it at runtime (`/settings`, the model picker's role
# assignments, onboarding), and on macOS the lock backend creates an flock
# sidecar next to the file — both fail with EACCES against a read-only
# /nix/store symlink and break every launch.
#
# What OMP reads, and where it comes from:
#
#   ~/.config/omp/agent/models.yml   generated here from lib/deepinfra-models.nix —
#                                    the SAME attrset pi's models.json uses, so models,
#                                    list prices and the API-key command cannot drift
#   ~/.config/omp/agent/config.yml   generated here, copied into place at activation
#   ~/.local/share/omp               sessions, agent/history/models DBs, blobs
#   ~/.local/state/omp               logs, terminal sessions, run state
#   ~/.cache/omp                     natives, caches
#   ~/.agents/skills                 already linked by pi.nix, and OMP's default
#                                    `agents` provider reads it (enableAgentsUser is
#                                    true by default) — no skills setting needed
#   ~/AGENTS.md, ~/DECISIONS.md      read directly (no config)
#
# The three data dirs need the `ompCli` wrapper below: OMP's config root is
# `$HOME/$PI_CONFIG_DIR` and it only uses XDG data/state/cache when those env
# vars are set and `<XDG_*_HOME>/omp` exists.
#
# `nr` is the only way to change any of it — same rule as pi.
{
  config,
  lib,
  pkgs,
  ...
}: let
  omp = pkgs.callPackage ../../pkgs/omp {};

  # OMP's config root is `$HOME/$PI_CONFIG_DIR` (default `.omp`), and its
  # data/state/cache subdirs move to XDG only when XDG_*_HOME is set AND
  # `<XDG_*_HOME>/omp` exists (see `omp config init-xdg`). The variables are
  # set here rather than in the shell for the same reason as pi's wrapper:
  # `PI_CODING_AGENT_DIR` would disable the XDG split, and pi must not see
  # PI_CONFIG_DIR. PI_CONFIG_DIR is home-relative by design, so it only lines
  # up with XDG_CONFIG_HOME while that is the default `~/.config`.
  ompCli = pkgs.writeShellScriptBin "omp" ''
    export XDG_CONFIG_HOME="''${XDG_CONFIG_HOME:-''$HOME/.config}"
    export XDG_DATA_HOME="''${XDG_DATA_HOME:-''$HOME/.local/share}"
    export XDG_STATE_HOME="''${XDG_STATE_HOME:-''$HOME/.local/state}"
    export XDG_CACHE_HOME="''${XDG_CACHE_HOME:-''$HOME/.cache}"
    export PI_CONFIG_DIR=".config/omp"
    # The shared session-recall extension reads this; OMP's own default would
    # be $XDG_DATA_HOME/omp/sessions anyway.
    export PI_CODING_AGENT_SESSION_DIR="$XDG_DATA_HOME/omp/sessions"
    exec ${omp}/bin/omp "$@"
  '';

  # Single source of truth for the provider block, shared with pi.nix.
  deepinfra = import ../../lib/deepinfra-models.nix;

  # `~/.config/omp/agent/models.yml` — YAML, same field names as pi's JSON. A
  # read-only symlink is safe here (unlike config.yml): the model registry only
  # READS this file, and the "legacy models.json is migrated to models.yml"
  # path in the docs only fires when neither YAML file exists — which never
  # happens while this symlink is in place. If a future release starts writing
  # it, the write fails loudly with EROFS and this should become an activation
  # copy like config.yml below.
  #
  # `cost` is deliberately dropped. OMP's own Deep Infra discovery prices a
  # model at `pricing * (1 - discount)` (provider-models/openai-compat.ts),
  # i.e. the billed rate, while the shared block carries LIST prices because
  # pi's reported-cost.ts rescales them from `usage.estimated_cost`. Emitting
  # `cost` here would override the catalog: the 1214 would overstate ~2x
  # (discount 0.51), and GLM/MiMo would understate because their static list
  # prices have drifted. With the field absent OMP keeps its billed catalog
  # price; if discovery fails the cost falls back to 0 rather than a wrong
  # number.
  modelsFile = (pkgs.formats.yaml {}).generate "omp-models.yml" {
    providers.deepinfra =
      deepinfra
      // {
        models = map (m: lib.removeAttrs m ["cost"]) deepinfra.models;
      };
  };

  # `~/.config/omp/agent/config.yml`. Model selection in OMP lives in `modelRoles`,
  # not in a defaultModel key: `default` is the chat model, and `smol`/`slow`/
  # `plan` are assigned explicitly because an unset role resolves against
  # OMP's built-in provider priorities (anthropic/openai/…), which have no
  # credentials here — a slash-less model id would then fail at the first
  # subagent or plan-mode turn.
  #
  #   default    the same model pi defaults to
  #   smol       the cheapest output rate of the five ($0.25/M), 1M context
  #   slow       default at explicit high effort (advisor/`--slow` turns)
  #   plan       default, since plan mode is the same model in pi
  #   enabledModels  the five Deep Infra models, enumerated rather than
  #                  `deepinfra/**`: OMP ships its own catalog slice for that
  #                  provider (dozens of models, including $25/M Claude rows
  #                  proxied by Deep Infra), so a glob would put far more than
  #                  our block in the picker. pi needs no such care — its
  #                  models.json only ever contains these five.
  #   startup.checkUpdate  off: the binary is pinned by nix, so a self-update
  #                  check can only nag. (Skills need no setting: OMP's default
  #                  `agents` provider reads `~/.agents/skills`, the Agent
  #                  Skills standard location pi.nix already links every skill
  #                  into — verified, all 9 load. `autolearn` is off by default
  #                  too, so OMP never writes skills of its own into
  #                  ~/.config/omp/agent/managed-skills.)
  settings = {
    modelRoles = {
      default = "deepinfra/deepseek-ai/DeepSeek-V4.1-Flash-1214";
      smol = "deepinfra/zai-org/GLM-5.3-Flash";
      slow = "deepinfra/deepseek-ai/DeepSeek-V4.1-Flash-1214:high";
      plan = "deepinfra/deepseek-ai/DeepSeek-V4.1-Flash-1214";
    };
    defaultThinkingLevel = "high";
    enabledModels = map (m: "deepinfra/${m.id}") deepinfra.models;
    startup.checkUpdate = false;

    # Activation replaces this file wholesale, which also drops the
    # `setupVersion` OMP writes when the onboarding wizard completes. With
    # setupVersion back at 0, OMP reruns the wizard (sign in / model / theme /
    # composer / auto-update) on the next launch after every `nr`. The flag is
    # OMP's own switch ("Show newly added onboarding steps once per setup
    # version"); nix owns the config, so the wizard never runs. Verified on
    # v19.0.1: with setupVersion absent and this false, the TUI starts clean.
    startup.setupWizard = false;

    # Context maintenance. OMP's default is 85% of the window (891,290 tokens
    # on the 1M models), so a single long turn carried 382k tokens of context
    # and paid for them on every request — 2026-12-05: 176k context/request
    # vs pi's 78k, $0.50 vs $0.30 for the same request count, and 63% of the
    # spend was cache-read. pi was held at 100k by auto-compact.ts; on OMP the
    # equivalent was this knob (10% = 104,857 tokens).
    #
    # Re-enabled 2026-12-17 after a 30-day session-cost analysis: snapcompact
    # is local (zero LLM summary cost) and its only overhead is the ~$0.003
    # rebuild miss, while carrying 100k+ extra cached tokens costs ~$0.0003
    # per turn — so compaction pays for itself within ~15 turns. With it off,
    # the 3,000-turn sessions would have run to the 1M window (~$5/mo extra).
    #
    # `midTurnEnabled = false` matches pi's contract: compaction runs only at
    # `post-agent-end`, never in the middle of a task, so a compaction cannot
    # drop context a running turn still needs. The cost is that a single very
    # long turn can still grow past the threshold before the next settle —
    # that is the 382k turn's shape, accepted deliberately here; per-turn
    # growth is bounded by how much one task actually reads.
    compaction = {
      enabled = true;
      thresholdPercent = 10;
      midTurnEnabled = false;
    };
  };

  settingsFile = (pkgs.formats.yaml {}).generate "omp-config.yml" settings;
in {
  home.packages = [ompCli];

  # OMP switches to XDG data/state/cache only when `<XDG_*_HOME>/omp` exists;
  # otherwise it silently keeps everything under the config root. Create them
  # at activation so a fresh machine gets the split on first launch.
  home.activation.ompXdgDirs = lib.hm.dag.entryAfter ["writeBoundary"] ''
    run mkdir -p \
      "${config.xdg.configHome}/omp" \
      "${config.xdg.dataHome}/omp" \
      "${config.xdg.stateHome}/omp" \
      "${config.xdg.cacheHome}/omp"
  '';

  home.file = {
    ".config/omp/agent/models.yml".source = modelsFile;

    # The memory extensions, from the same files pi loads. OMP's native
    # discovery scans `~/.config/omp/agent/extensions`, and the fork keeps pi's
    # extension API, so one file serves both hosts; where the event shapes
    # differ (`systemPrompt` as a section array, `tool_result.additionalContext`
    # instead of turn_end entries) the extension branches on the shape.
    #
    # Deliberately not the safety/extensions set: OMP has its own approval
    # modes, and permission-gate/protected-paths assume pi's tool surface.
    ".config/omp/agent/extensions/memory-brief.ts".source = ../../pkgs/pi/extensions/memory-brief.ts;
    ".config/omp/agent/extensions/memory-recall.ts".source = ../../pkgs/pi/extensions/memory-recall.ts;
    ".config/omp/agent/extensions/learnings-capture.ts".source = ../../pkgs/pi/extensions/learnings-capture.ts;
    ".config/omp/agent/extensions/corrections-capture.ts".source = ../../pkgs/pi/extensions/corrections-capture.ts;
    ".config/omp/agent/extensions/learning-nudge.ts".source = ../../pkgs/pi/extensions/learning-nudge.ts;
    # The failure trigger: on a failed tool call, `mem prior` looks the class up
    # in the archive and the fix is injected before the next request. This is
    # the one place the memory store answers instead of waiting to be asked.
    ".config/omp/agent/extensions/failure-hint.ts".source = ../../pkgs/pi/extensions/failure-hint.ts;
    ".config/omp/agent/extensions/learnings-by-path.ts".source = ../../pkgs/pi/extensions/learnings-by-path.ts;
    ".config/omp/agent/extensions/record-learning.ts".source = ../../pkgs/pi/extensions/record-learning.ts;
    # auto-compact.ts is NOT linked here. It exists because pi's built-in
    # threshold (~1.03M on the 1M models) is a last-resort net; OMP has the
    # same job as a config knob (`compaction.*` above), which also runs
    # mid-turn. Linking it would add a second, agent_end-only mechanism that
    # the 2026-12-05 evidence shows never fired on OMP (sessions reached 382k
    # with no compaction) while pi's copy holds pi at ~110k.
  };

  # Same shape as the pi settings merge: run at activation, idempotent, and
  # never abort the switch. `install` replaces the file wholesale, so anything
  # OMP persisted into config.yml at runtime (a role picked in /models, a
  # /settings change) is overwritten by the declared values on the next `nr` —
  # intended: this file is the declaration, edits belong in the repo.
  home.activation.ompConfig = lib.hm.dag.entryAfter ["writeBoundary"] ''
    ompConfig="${config.home.homeDirectory}/.config/omp/agent/config.yml"
    run mkdir -p "$(dirname "$ompConfig")"
    run install -m 600 ${settingsFile} "$ompConfig"
  '';
}
