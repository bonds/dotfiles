{
  config,
  lib,
  pkgs,
  ...
}: let
  userHome = config.users.users.scott.home;
in {
  # NOTE: no `users = ["scott"]; persist = true` rule here — scott ∈ wheel and
  # modules/nixos-common.nix already grants the wheel group a persisted
  # credential (nix-config-review.md F4). Only the noPass command rules below
  # are host-specific.
  #
  # `lib.mkAfter` is load-bearing, not tidiness. `doas` applies the LAST
  # matching rule (verified 2026-12-04 on doas 6.8.2 with `doas -C`: a config
  # with `permit nopass … cmd X` then `permit :wheel` reports plain `permit`;
  # reversed, it reports `permit nopass`). Two later rules would otherwise
  # shadow these: nixpkgs injects `permit … :wheel` at `mkOrder 600`, and
  # modules/nixos-common.nix adds `users = [":wheel"]; persist = true` at the
  # default order — i.e. AFTER a plain list here. scott ∈ wheel, so the persist
  # rule won and every agent rebuild stopped at
  # `doas (scott@sophrosyne) password:`. mkAfter sorts at 1500, last of all.
  security.doas.extraRules = lib.mkAfter [
    {
      users = ["scott"];
      cmd = "/run/current-system/sw/bin/nixos-rebuild";
      noPass = true;
    }
    {
      users = ["scott"];
      cmd = "/run/current-system/sw/bin/nh";
      noPass = true;
    }
    {
      users = ["scott"];
      cmd = "/run/current-system/sw/bin/systemctl";
      noPass = true;
    }
    {
      users = ["scott"];
      cmd = "/run/current-system/sw/bin/journalctl";
      noPass = true;
    }
  ];

  security.pam.sshAgentAuth.enable = true;
  security.pam.sshAgentAuth.authorizedKeysFiles = [
    "/etc/ssh/authorized_keys.d/scott"
  ];

  system.activationScripts.doasPamAuthKeys.text = ''
    install -D -m 0444 -o root -g root \
      ${userHome}/.config/ssh/keys \
      /etc/ssh/authorized_keys.d/scott
  '';

  system.activationScripts.bareRepoHooks.text = ''
    # accismus nests the repo (git dir <root>/bare, checkout <root>/worktree,
    # restructured 2026-10-31); sophrosyne still has the flat bare repo with
    # work tree $HOME. Point hooksPath at whichever exists.
    dotfilesGitDir="${userHome}/.local/share/dotfiles/bare"
    [ -d "$dotfilesGitDir" ] || dotfilesGitDir="${userHome}/.local/share/dotfiles"
    if [ -d "$dotfilesGitDir" ]; then
      ${pkgs.git}/bin/git --git-dir="$dotfilesGitDir" config core.hooksPath "${userHome}/.config/git/hooks" || true
    fi
  '';

  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.login1.suspend" ||
            action.id == "org.freedesktop.login1.suspend-multiple-sessions" ||
            action.id == "org.freedesktop.login1.hibernate" ||
            action.id == "org.freedesktop.login1.hibernate-multiple-sessions")
        {
            return polkit.Result.NO;
        }
    });
  '';
}
