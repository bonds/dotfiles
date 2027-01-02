---
name: machines-and-services
description: "Per-machine setup and services: accismus (Syncthing, photo-export and the nightly photos backup), sophrosyne (ZFS pool, firesafe USB backup and its tools, photos pipeline, Minecraft Bedrock, Don't Starve Together, temperature logging, doas/sudo privilege), metanoia. Use for anything involving those machines, their disks, backups, doas or sudo prompts, or long-running services."
---

Paths below are relative to `.config/nix/` unless absolute. The bare-repo
dotfiles workflow is described in `~/AGENTS.md`.

### doas (sophrosyne)

Layered privilege: `noPass` rules for `systemctl`, `journalctl`,
`nixos-rebuild` and `nh` (no PAM, no TouchID), and `pam_ssh_agent_auth` for
everything else, which challenges the forwarded SSH agent (Secretive on
accismus) — expect one TouchID prompt per operation.

- **Rule matching needs the full path.** `doas
  /run/current-system/sw/bin/systemctl restart syncthing`, never `doas
  systemctl …`: doas does not resolve bare names through `PATH` before matching.
- **`args` is an exact match** on the whole argument list, not a prefix, so
  `args restart` only matches `doas cmd restart` with nothing after it. All
  current noPass rules are therefore scoped to the command only.
- **Agent forwarding is required** for the TouchID path; SSH config sets
  `ForwardAgent yes` for sophrosyne. Without it doas falls back to a password
  prompt, which only works interactively.
- The `pam_ssh_agent_auth` key file is `/etc/ssh/authorized_keys.d/scott`
  (root-owned, outside the nix store — activation copies it on each switch to
  avoid group-writable `/nix/store` directory rejections).
- Agents run activating rebuilds themselves (`nr` is passwordless on purpose);
  Osaurus cannot — its sandbox blocks the switch — so it asks Scott (see
  `~/AGENTS.md` → Conventions).

### Secrets (agenix)

Declared in `secrets.nix` (recipients per file), mounted by `age.secrets.<name>`
in `hosts/accismus/configuration.nix` (owner/mode), ciphertext in
`secrets/*.age` (safe to track — that is the agenix model). After `nr` the
plaintext appears at `/run/agenix/<name>`; verify it with
`od -c /run/agenix/<name> | tail -2`.

- **`age` is not installed — use `rage`** (0.11.4, `/run/current-system/sw/bin`);
  `agenix` exists for rekeying. Full recipe and traps:
  `~/docs/learnings/2026-10-23-rage-not-age.md`.
- **Adding a secret without plaintext on disk:** `hx` (unnamed buffer), paste,
  `%`, then `:pipe-to tr -d '\n' | rage -e -r … -o ~/.config/nix/secrets/<name>.age`,
  then `:q!`. `%` is required (`:pipe-to` sends each *selection*, and normal
  mode's is one character); never `:w`.
- **Bare key vs dotenv line:** `hermes-*` files are `KEY=<value>` env lines;
  a consumer that reads the file itself (opencode `{file:…}`) needs the bare
  key in its own file. One file per consumer so keys rotate independently.
- **A new `.age` is invisible to `git status`** (`showUntrackedFiles = no`) —
  add it by explicit path.
- **Trigger the unit that *generates* the settings, not the one that reads them.**
  `searx-init` (a `RemainAfterExit` oneshot) runs `envsubst` to write
  `/run/searx/settings.yml` from the `environmentFile`; `searx` only reads that
  file. Rotating the secret re-runs neither, so the file kept an empty
  `secret_key` — 26.11's searxng refuses to start on that while 26.05 silently
  generated a key, so the channel upgrade is what exposed it. Trigger the
  oneshot: `systemd.services.searx-init.restartTriggers = [age.secrets.<n>.file]`.
  Use `.file` (a path, which nixpkgs turns into its content-addressed store
  path), never `.path` — that is the constant string `/run/agenix/<n>` and its
  hash never changes. To fix a machine without a rebuild: `doas systemctl
  restart searx-init searx` re-runs `envsubst`.

### Machines
Three machines managed from this repo:
- **accismus** — macOS laptop (aarch64-darwin, nix-darwin)
  - **Dotfiles** use the bare-repo approach described in ~/AGENTS.md (`~/.local/share/dotfiles/bare` as the git dir, `~/.local/share/dotfiles/worktree` as the checkout since 2026-10-31; `$HOME` is no longer a work tree). The `config` fish alias is defined in `~/.config/fish/conf.d/10-aliases.fish`.
  - **Disk numbers on APFS:** `df` reports the shared container, so every path in it shows the same inflated free space and cannot see purgeable. For "how much is left" use the Finder-consistent available (`apfs_free` / `volumeAvailableCapacityForImportantUsage`); cross-check `diskutil info` before calling a disk full.
  - **Syncthing** managed via a nix-darwin `launchd.user.agents.syncthing` job (label `org.nixos.syncthing`) in `modules/darwin-apps.nix`, running the signed `Syncthing.app` launcher (`pkgs/syncthing-app`); home-manager's own syncthing/hermes launchd agents are disabled (`launchd.agents.*.enable = mkForce false`) because its launchd module always wraps jobs in `/bin/sh -c "wait4path …"` (Login Items shows those as "sh"). Declarative `config.xml` is merged by the hm module's `merge-syncthing-config` script, spawned beside syncthing by the run wrapper. Config dir at `~/Library/Application Support/Syncthing/`. Preserves `key.pem`, `cert.pem`, `index-v2/` across rebuilds.
  - **TCC / Login Items identities**: every nix launchd job (user and system daemons) runs through a signed `.app` launcher (`lib/mkLauncherApp.nix` + `pkgs/launcher/launcher.c`, icons in `modules/overlays/icons/`, SF Symbols) so TCC has a stable identifier-based identity. Login Items labels legacy items by the executable basename and uses the executable file's own custom icon (xattr via `pkgs/launcher/mk-rf.py` + `set-icon-xattr.py`), so plists point at stable copies outside /nix: `~/Applications/Home Manager Apps` for user agents (icons applied by the sync app) and `/usr/local/libexec/NixServices` for system daemons (icons applied by activation). Changing an agent's executable path requires a NEW Label (BTM caches the path per label) plus removal of the old plist in postActivation. `mem` is one `org.nixos.mem` agent with two calendar intervals dispatched by `mem-dispatch`. App staging (`~/Applications/Home Manager Apps`, osaurus/Zen icons, `/Applications/Secretive.app`) is done by the signed `Nix Apps.app` agent (`org.nixos.nix-apps`) instead of bash — nix-darwin's `/Applications/Nix Apps` stager and hm `copyApps` are disabled. See `docs/learnings/2026-12-16-tcc-login-items-blame-launchd-root-executable.md` and `docs/learnings/2026-12-16-login-items-legacy-name-icon-and-btm-path-cache.md`.
  - **Photos:** no longer backed up from accismus — iCloud Photos downloads run server-side on sophrosyne (`icloudpd.service`, see below). The old photo-export agent, package and SFTP key deployment were retired 2027-01.
- **metanoia** — NixOS workstation (x86_64-linux)
  - **Dotfiles:** flat bare repo at `~/.config/dotfiles` with work tree `$HOME` (same shape as sophrosyne); bootstrap commands are in `README.md` → Bootstrap.
- **sophrosyne** — NixOS server at `sophrosyne.local` / `home.ggr.com` (x86_64-linux)
  - **Dotfiles** use the same bare-repo approach. Remote push target for this machine: `scott@home.ggr.com:~/.local/share/dotfiles`. The bare repo has a `post-receive` hook at `~/.local/share/dotfiles/hooks/post-receive` (installed manually during bootstrap; tracked in the repo at `.config/git/hooks/post-receive` and pointed to via `core.hooksPath`) that checks out the work tree to `$HOME` on each push to `main`.
  - **mDNS name can come back as `sophrosyne-2.local`:** avahi renames itself when its startup probe is answered, and a rebuild that restarts `avahi-daemon` is enough to trigger it (the outgoing instance's records answer the new one's probe). Nothing actually owns `sophrosyne.local` in that case, and the suffix sticks until the daemon restarts again. Fix: `ssh sophrosyne 'doas /run/current-system/sw/bin/systemctl restart avahi-daemon'`, then confirm the journal says `Host name is sophrosyne.local`. Symptom to recognise: `ping sophrosyne-2.local` resolves to 192.168.4.43 while `sophrosyne.local` does not.
  - **ZFS pool:** The `dragon` pool is intentionally degraded (raidz2, 1 device kept offline) — running on 1-disk redundancy by design.
  - **Temperature logging:** NVMe/CPU temps and fan speeds are logged every minute to `/dragon/logs/temps.log` via `log-temps.timer`. After a crash or lockup, check the last entries in this file to see if temps spiked before the failure. The log survives reboots since it's on the ZFS pool.
  - **Firesafe USB backup:** Automated off-site backup via an A/B USB drive rotation. Defined in `modules/firesafe-backup.nix` (NixOS module: `programs.firesafe-backup`).
    - **How it works:** A udev rule matches drives labeled `firesafe` and triggers `firesafe-backup.service`, which mounts at `/mnt/firesafe`, reads `.firesafe-id` (A or B), then rsyncs configured sources (Archive, Backups, Documents, Media/* subdirs, Photos) from `/dragon/`.
    - **Deleted file preservation:** Rsync uses `--backup --backup-dir=.deleted/DATE/`. When drive free space drops below 50GB, the oldest `.deleted/` dirs are pruned (one at a time) until the threshold is met.
    - **A/B rotation:** Each drive has a `.firesafe-id` file (A or B). Rotate weekly by swapping drives to always have an off-site copy.
    - **Commands:**
      - `firesafe-status` — mount status, elapsed time, source-count ETA, log tail
      - `firesafe-status -w` — live-updating every 2s
      - `firesafe-eject` — kills backup, syncs, unmounts (uses sudo)
      - `firesafe-reclaim [--dry-run]` — prune `.deleted/` dirs
      - `firesafe-deleted [date]` — browse `.deleted/` contents
    - **Deleted file changelog:** A permanent record of all deleted files (not pruned) is appended to `/dragon/logs/firesafe-backup-changelog.log` on each backup run. The log survives drive rotation and `.deleted/` cleanup. Format: `DATE<tab>SOURCE_PATH`. View with `tail /dragon/logs/firesafe-backup-changelog.log`.
    - **Email notifications:** Results sent via msmtp to scott@ggr.com on completion/failure.
    - **First-time setup:** Label ext4 drive `firesafe` (`e2label`), create `.firesafe-id`, plug in to trigger backup. Drive must be 4.5TB+ to hold Archive + Backups + Documents + selected Media subdirs.
    - **Drive I/O note:** The WD Game Drive USB bridge (1058:262f) is BOT-only, QD=1, no UASP — USB-native PCB, cannot shuck. Random I/O ~1 MB/s; sequential ~40-90 MB/s ext4. ext4 journal vs exFAT speed tradeoffs, dirty page flush hang on umount. See `firesafe-backup.nix` header comment for full details.
  - **Photos pipeline (`icloudpd`, see `hosts/sophrosyne/icloudpd.nix`):**
    - `icloudpd.service` (daily `icloudpd.timer` at 03:15 + random 30m) runs as user `icloudpd` and downloads the personal library to `/dragon/media/photos/icloudpd/YYYY/MM` and the shared library to `/dragon/media/photos/icloudpd/shared/YYYY/MM`. Eight passes per run: personal main, Hidden, Bursts, BurstFrames, then the same four for `SharedSync-67F0AD92-B33E-4C3D-8C6F-F2AB3FF75BA1`. `--size original --size adjusted --live-photo-size original --file-match-policy name-id7 --xmp-sidecar`; filenames get `_<id7>` (base64 of the CloudKit master record name) so passes and re-runs skip existing files safely.
    - **BurstFrames** is a local patch (`.config/nix/pkgs/icloudpd/burst-frames.patch`): iCloud's index omits unpicked burst frames, so it scans the CloudKit change feed (`ICLOUDPD_BURST_FRAMES=1`) and stores sync token + burst record map in `/var/lib/icloudpd-burst/burst-feed-<zone>.json`. Lookup signs download URLs that expire after ~15 min, so a huge backlog needs a fresh run.
    - **Sign-in / cookies:** `icloudpd-auth` (doas to `icloudpd`) does password + security key on accismus (the YubiKey/FIDO prompt only works on the Mac), then copy `/var/lib/icloudpd/cookies` to sophrosyne (owned `icloudpd:users` 0600). Session lasts ~1-2 months.
    - **Gotchas:** both libraries report indexing RUNNING forever, so `--ignore-indexing-state` is required; `SharedCollection-5191…` is corrupt (BAD_REQUEST) and ignored; `/dragon/media` is 0555 so root `ExecStartPre` creates the destination dirs. Accepted icloudpd caveats: no `.aae`/adjustment plists, no edited video renders (185 in shared), no album membership DB; one shared Live Photo (`IMG_0991_QVpOQjR`) has no video resource in iCloud.
    - **Verification:** reconciled against accismus `Photos.sqlite` (personal 10,233 assets, shared 73,437 unique masters / 73,908 rows): every base original matched by size, 2,611/2,611 adjusted photo renders, 9,121/9,122 Live Photo videos, all XMP sidecars; 0 extra/truncated files (Jan 2027).
    - SMB share: `[photos]` in `services.samba` (see `hosts/sophrosyne/networking.nix`) → `valid users = photo-backup`, path `/dragon/media/photos`. Samba user `photo-backup` (uid 973) has a password in `pdbedit`; not a shell login. It also owns the legacy photo-export tree at `/dragon/media/photos/YYYY/MM` (283 GB, kept until Scott decides to delete).
    - Storage: `/dragon/media/photos` on sophrosyne (ZFS dataset `dragon/photos`, `atime=off`)
    - Firesafe: `Photos` source picks up `/dragon/media/photos` during backup
    - ZFS dataset: `dragon/photos` mounted at `/dragon/media/photos`, `atime=off`.
    - **Archived plan:** A larger restructure (promoting `/dragon/media` itself to a dataset) was researched but deferred — see `.config/nix/media-dataset-restructure-plan.md` for context.
  - **Minecraft Bedrock server: Native (no container) via `modules/minecraft-bedrock.nix`.
    - **Starts on boot** (`wantedBy = ["multi-user.target"]`, added 2026-12-04). Until
      then the unit had no install target, so it only ever started by hand and the
      Aug 20 reboot dropped it — three months down with nothing in the journal to
      say why. If it is inactive again, check `systemctl is-enabled` first.
    - Binary packaged at `pkgs/bedrock-server/` — `fetchurl` from Mojang, `autoPatchelfHook` for glibc compat.
    - Data dir: `/dragon/servers/minecraft` (migrated from old `/dragon/containers/minecraft`, kept as backup until `/dragon/containers` dataset was removed).
    - Runs as `minecraft` user, systemd service with FIFO console socket for graceful stop.
    - **Updates:** `nr --update` on Linux auto-bumps via `pkgs/bedrock-server/update.sh` (queries kittizz tracker, downloads zip, computes sha256, rewrites `default.nix`).
  - **Don't Starve Together server:** Native (no container) via `modules/dst-server.nix`.
    - Binary installed via SteamCMD at `/dragon/servers/dontstarve/install/` (app ID 343050, auto-updates on start).
    - Old Debian library shims (`libcurl-gnutls`, `libnettle6`, `libldap-2.4`, `libsasl2`) extracted from Debian snapshots for ABI compatibility.
    - Dual-shard setup (Master + Caves) as two systemd services.
    - Config templates + non-destructive config generation in `modules/dst-server-config/`.
    - Token at `/var/lib/dst-server/cluster_token.txt` (warn_missing in checkSecrets).

## Deploying and rebuilding remote machines

Moved out of `~/AGENTS.md`: this only matters when you are touching another
machine, and it is long enough that carrying it in every request is waste.

- **A push is the sync for sophrosyne's checkout.** Its bare repo has a
  `post-receive` hook that checks out `main` into `$HOME`, so `git push
  sophrosyne main` updates the work tree as a side effect. A `pull` does not fire
  that hook (it only runs on push), so `ssh sophrosyne "config pull origin main"`
  leaves the checkout as the thing that updates the tree; if it is somehow still
  stale: `ssh sophrosyne "cd ~ && git --git-dir=$HOME/.local/share/dotfiles
  --work-tree=$HOME checkout -f main"`.

- **Nix deployments to remote machines:** Never attempt a cross-build from the local machine (aarch64-darwin cannot build x86_64-linux derivations that have `allowSubstitutes = false`, such as `arion-compose`). Instead, push the commit and then SSH directly to the target machine and a rebuild via **`fish -c 'nr'`** (runs detached in tmux session `nr-build`, mirroring local agent use) — or `fish -i -c 'nr'` to wait for the result: `ssh sophrosyne "fish -c 'nr'"`. `nr` handles the split build + exact-path `doas` switch, matching the noPass rules. Only fall back to `/run/current-system/sw/bin/nixos-rebuild` directly if `nr` itself is broken. Use the full `/run/current-system/sw/bin/nixos-rebuild` path if you do call it directly, so the `noPass` doas rule matches.
- **`fish -i -c 'nr'` is for a local terminal, not over ssh.** Tried 2026-12-04
  against sophrosyne: it did not run `nr` (no `~/.cache/nr/last.log` write, no new
  generation) and dropped the connection into what looked like an existing tmux
  session. What works: `ssh sophrosyne "fish -c 'nr'"` starts the detached
  `nr-build` session — poll `readlink -f /nix/var/nix/profiles/system` until it
  advances, then `tmux kill-session -t nr-build`.
- **Remote rebuilds must run to completion — a background/no-TTY SSH job silently no-ops.** Any remote deploy that can't get a TTY or forward the agent (e.g. Hermes running it in `terminal(background=true)`, or a bare `nixos-rebuild` with `doas` when the agent isn't forwarded) fails to authenticate with doas, prints **nothing, and exits 0 while creating NO new generation** — it looks like success but changes nothing. Run the deploy in the foreground and verify a new generation actually landed: `readlink -f /nix/var/nix/profiles/system` (must differ from before) and look for the `Done. The new configuration is ...` line. Don't trust the exit code alone.
- **sophrosyne's shell is fish.** Inline one-liners passed to `ssh sophrosyne '...'` must be fish-compatible: bash-isms abort the whole line before anything runs — e.g. appending `echo "RC=$?"` makes fish error on `$?` (treated as a command), killing the entire remote command. Use `$status` for exit codes on the remote side.
