# `doas` applies the LAST matching rule, not the first — and `doas -C` names the winner

**Date:** 2026-12-04

## Symptom

`sophrosyne`'s agent rebuilds stopped at `doas (scott@sophrosyne) password:`
mid-switch, so `nr` hung forever in the `nr-build` tmux session. The four
`nopass` rules for `nixos-rebuild`, `nh`, `systemctl` and `journalctl` were
present in `/etc/static/doas.conf` and looked correct:

```
permit nopass    setenv { SSH_AUTH_SOCK … } scott  cmd /run/current-system/sw/bin/nixos-rebuild
```

yet `doas -n /run/current-system/sw/bin/nixos-rebuild --version` answered
`doas: Authentication required`.

## Cause

Two rules that *also* match scott (∈ `wheel`) sit later in the generated file,
and `doas` honours the **last** matching rule:

- nixpkgs injects `permit … :wheel` at `mkOrder 600`;
- `modules/nixos-common.nix` adds `{ users = [":wheel"]; persist = true; }` at
  the default order — which sorts **after** a plain `security.doas.extraRules`
  list in a host file.

So the host's `nopass` rules were evaluated and then overridden. Moving them
earlier (`lib.mkBefore`) changes nothing: the wheel rules simply become the
last match instead. They must sort **last** (`lib.mkAfter`, order 1500).

`doas.conf(5)` does not say first-or-last; it only says "if this rule matches".
The order semantics had to be measured.

## Fix

`lib.mkAfter [ … ]` in `hosts/sophrosyne/security.nix`, then confirm the merged
order without a rebuild:

```bash
nix eval --json '.#nixosConfigurations.sophrosyne.config.security.doas.extraRules' |
  jq -r 'to_entries[] | "\(.key) \(.value.cmd // .value.users) nopass=\(.value.noPass)"'
```

**Probe the winner directly with `doas -C`** — it prints the matched rule's
options (`permit nopass` vs bare `permit`), so it distinguishes "my rule matched"
from "a later rule swallowed it" without needing a password:

```bash
doas -C /etc/static/doas.conf /run/current-system/sw/bin/systemctl is-active sshd
#   permit nopass   → your rule is the last match
#   permit          → something later matches; keep going down the file
```

Related, and already known: `cmd` is compared **literally** — a rule written as
`/run/current-system/sw/bin/systemctl` does not match the store path it resolves
to (nor the reverse). Keep the `/run/current-system/sw/bin/…` spelling.
