# Debugging a service that a channel bump broke, on another host

The order that works when a systemd service on a second machine dies after a
channel bump (sophrosyne: NixOS, fish, doas, no sudo — the shape holds for any
remote Nix host).

## Work in a probe script, not in a nested one-liner

The remote login shell is fish, so a bash-ism inside `ssh host '...'` aborts the
whole line before anything runs, and nested quoting for `awk`/`grep` inside an
already-quoted ssh argument is where the time goes. Write the probe locally, send
it, run it under an explicit `sh`:

```
write_file /tmp/probe/probe.sh      # POSIX sh, no fish or bash-isms
scp /tmp/probe/probe.sh host:/tmp/probe/probe.sh
ssh host sh /tmp/probe/probe.sh
```

One question per probe. Do redirects inside the script rather than in the ssh
argument. Read the script back before you send it: a typo in a path or a redirect
survives the write and surfaces only as a shell error mid-run, after the round
trip.

## Read the unit before the config

- `systemctl cat <unit>` — what nixpkgs actually generated: which unit runs the
  setup script, its `EnvironmentFile`, `ReadOnlyPaths`, `RuntimeDirectory`, and
  whether it carries an `X-Restart-Triggers`. Most "the service sees the wrong
  input" bugs are answered here.
- `systemctl show <unit> -p ExecStart --value` — the exact store path of the
  binary the service runs. Use it instead of globbing `/nix/store`.
- `journalctl -u <unit> -n 25 --no-pager` — the failure text with its traceback,
  which names the module file that raised.

## Read the module, don't guess the mechanism

The nixpkgs source is in the store. Find the module by a string only it contains,
then read the option's own code and description:

```
search_files(pattern='SEARXNG_SETTINGS_PATH', path='/nix/store', file_glob='*.nix')
```

A module's `generateConfig`-style script string is the authoritative statement of
how a runtime file is produced — which tool, from which store file, into which
runtime path. That is what tells you whether the value is expanded at build time
or at start.

## Test the hypothesis by running the real binary

Rather than reasoning about which config syntax the program accepts, run it
against each candidate and see which one validates:

```
for v in 'A:$VAR' 'B:${VAR}' 'D:literal'; do
  printf 'server:\n  secret_key: %s\n  port: 8899\n' "${v#*:}" > /tmp/probe/settings.yml
  SEARXNG_SETTINGS_PATH=/tmp/probe SEARX_SECRET_KEY=abc123 timeout 8 <binary>

done
```

A schema error prints at once; a good config starts serving — bind an unused port
and cap the run with `timeout`. This separates "the syntax is wrong" from "the
value is missing", which have different fixes.

## Prove it without a rebuild, then make it durable

Re-running the unit that writes a stale runtime file regenerates it on the spot
(`doas systemctl restart <generator> <consumer>`), which proves the diagnosis
before any deploy. Then fix the flake so the next rotation does not repeat it.
