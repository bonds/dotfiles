{
  config,
  lib,
  pkgs,
  ...
}: let
  userHome = config.users.users.scott.home;

  # Forced command for the photo-rsync key: stamp the login time, then hand the
  # session to sftp-server exactly as before. The stamp is the only evidence that
  # the nightly backup still reaches sophrosyne — the photo tree alone cannot
  # distinguish "nothing new to upload" from "the backup died" (see
  # systemd.services.photo-backup-login-monitor in ./services.nix).
  # NOTHING may be written to stdout: it is the SFTP protocol channel, and any
  # banner corrupts the handshake (same reason photo-backup's shell is /bin/sh,
  # not nologin — see ./configuration.nix).
  sftpForcedCommand = pkgs.writeShellScript "photo-backup-sftp" ''
    ${pkgs.coreutils}/bin/date '+%s %Y-%m-%dT%H:%M:%S%z' > /var/lib/photo-backup/last-login 2>/dev/null || true
    exec ${pkgs.openssh}/libexec/sftp-server -d /dragon/media/photos
  '';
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

  system.activationScripts.photoRsyncKey.text = ''
    # Deploy the photo-rsync SFTP-restricted key to the photo-backup service
    # account so SFTP (photo-export) authenticates as photo-backup, who OWNS
    # /dragon/media/photos. sshd's AuthorizedKeysFile includes ~/.ssh/authorized_keys.
    # restrict + command=<stamp wrapper> confines the key to SFTP photo writes
    # (the wrapper stamps the login then exec's sftp-server -d).
    PHOTO_KEY="${userHome}/Documents/.config/photo-rsync-key.pub"
    SFTP_CMD='${sftpForcedCommand}'
    PB_KEYS="/home/photo-backup/.ssh/authorized_keys"
    # NOTE: every step is guarded with || true so this snippet NEVER aborts
    # activation on a re-run (NixOS's `trap ERR` turns any non-zero step into a
    # failed snippet -> 'Failed to run activate script', exit 2). Works are
    # idempotent once applied.
    if [ -f "''$PHOTO_KEY" ]; then
      mkdir -p /home/photo-backup/.ssh || true
      # OpenSSH strict-mode requires the user to own home/.ssh.
      chown photo-backup:users /home/photo-backup 2>/dev/null || true
      chown photo-backup:users /home/photo-backup/.ssh 2>/dev/null || true
      chmod 0700 /home/photo-backup/.ssh 2>/dev/null || true
      KEY_CONTENT="''$(cat ''$PHOTO_KEY)"
      # rebuild authorized_keys idempotently (replace any prior photo-rsync line)
      { grep -v "photo-rsync@accismus" "''$PB_KEYS" 2>/dev/null || true; } > /tmp/ak_clean
      printf 'restrict,command="%s" %s\n' "''$SFTP_CMD" "''$KEY_CONTENT" >> /tmp/ak_clean
      install -m 0644 -o photo-backup -g users /tmp/ak_clean "''$PB_KEYS" 2>/dev/null || true
      rm -f /tmp/ak_clean || true
      echo "photo-rsync: deployed SFTP-restricted key -> photo-backup/.ssh/authorized_keys" >&2
    else
      echo "photo-rsync: no key found at ''$PHOTO_KEY — has accismus run nr yet?" >&2
    fi
    # guard EVERY path so the snippet's final exit is always 0
    :
  '';

  # Seed the login stamp when the wrapper has never stamped. Without this the
  # hourly monitor alarms the moment the wrapper is first deployed: no nightly
  # run can have happened yet, so "stamp missing" is guaranteed for up to 24h
  # (false alarm 2026-11-11, 21 min after the switch). Seeding makes the monitor
  # measure from the deploy instead. Only when missing, so a rebuild during a
  # real outage does not reset the clock. Ownership must stay photo-backup: the
  # forced command above overwrites the file as that user.
  system.activationScripts.photoBackupLoginStamp.text = ''
    stamp=/var/lib/photo-backup/last-login
    if [ ! -e "$stamp" ]; then
      install -d -o photo-backup -g users -m 0755 /var/lib/photo-backup || true
      if ${pkgs.coreutils}/bin/date '+%s %Y-%m-%dT%H:%M:%S%z' > "$stamp" 2>/dev/null; then
        chown photo-backup:users "$stamp" || true
        chmod 0644 "$stamp" || true
        echo "photo-backup-login: seeded $stamp (no login recorded yet)" >&2
      else
        echo "photo-backup-login: could not seed $stamp" >&2
      fi
    fi
    :
  '';

  system.activationScripts.checkMissingPhotoKey.text = ''
    if [ ! -f ${userHome}/Documents/.config/photo-rsync-key.pub ]; then
      echo "WARNING: photo-rsync-key.pub missing — run nr on accismus first" >&2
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
