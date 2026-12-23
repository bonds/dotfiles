#!/usr/bin/env bash
# nr-pins test harness — stubs the nix probe so every path runs in milliseconds
# and never touches the real flake. Run: bash .config/nix/nr-pins-tests.sh
#
# Sibling artifacts: nr-pins (the engine under test) and nr-pins-probe-stub (the
# fake probe). Fixtures are written under $T and never into the flake directory.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/nr-pins"
STUB="$HERE/nr-pins-probe-stub"
T="$(mktemp -d "${TMPDIR:-/tmp}/nr-pins-tests.XXXXXX")" || exit 1
WT="$T/wt"
trap 'rm -rf "$T"' EXIT
# Keep the probe cache out of the real ~/.cache/nr and give `check` a stable
# fake branch head so tests never touch the network.
cat > "$T/head-stub" <<'SH'
#!/usr/bin/env bash
if [ -n "${NR_PINS_HEAD_REV:-}" ]; then
    printf '%s\n' "$NR_PINS_HEAD_REV"
else
    printf 'head-%s\n' "${1##*/}"
fi
SH
chmod +x "$T/head-stub"
export NR_PINS_CACHE="$T/pins-cache.json"
export NR_PINS_HEAD_STUB="$T/head-stub"
# Derive the fixture's nixpkgs channel from the live registry base, so a
# channel upgrade updates this suite with the tree instead of leaving stale
# nixos-26.05 assertions behind.
NIXPKGS_URL="$(jq -r '.base[] | select(.input == "nixpkgs") | .url' "$HERE/flake-pins.json" 2>/dev/null)"
NIXPKGS_REF="${NIXPKGS_URL##*/}"
if [ -z "$NIXPKGS_URL" ] || [ "$NIXPKGS_REF" = "$NIXPKGS_URL" ]; then
    echo "nr-pins-tests: cannot read the nixpkgs base URL from $HERE/flake-pins.json" >&2
    exit 1
fi
pass=0
fail=0

ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }
check_rc() { # check_rc <expected> <actual> <label>
    if [ "$1" -eq "$2" ]; then ok "$3 (rc $2)"; else bad "$3 (expected rc $1, got $2)"; fi
}

follows_unresolved() { # → every follows target in $T/flake.nix not declared as an input
    # The invariant nr-pins must guarantee: after any run, every
    # `inputs.X.follows = "Y"` in flake.nix resolves — Y is declared somewhere in
    # `inputs`. Evaluate the fixture's inputs attrset (lazily; `outputs` is never
    # forced, so `mkFlake`/the imports are not touched) rather than grepping.
    # Prints nothing when the invariant holds; "UNVERIFIED(...)" when it cannot
    # be checked, so a broken eval never reads as a pass.
    local declared targets t
    if ! command -v nix > /dev/null 2>&1; then printf 'UNVERIFIED(no nix) '; return; fi
    declared="$(nix eval --file "$T/flake.nix" --apply 'x: builtins.attrNames x.inputs' --json 2>/dev/null | jq -r '.[]' 2>/dev/null)" \
        || { printf 'UNVERIFIED(attrNames failed) '; return; }
    [ -n "$declared" ] || { printf 'UNVERIFIED(no inputs) '; return; }
    targets="$(nix eval --file "$T/flake.nix" \
        --apply 'x: builtins.concatLists (map (n: builtins.attrValues (x.inputs.${n}.inputs or {})) (builtins.attrNames x.inputs))' \
        --json 2>/dev/null | jq -r '.[]? | .follows? // empty' | sort -u)" \
        || { printf 'UNVERIFIED(follows scan failed) '; return; }
    for t in $targets; do
        printf '%s\n' "$declared" | grep -qxF "$t" || printf '%s ' "$t"
    done
}

setup() {
    mkdir -p "$T"
    rm -f "$T/pins-cache.json"
    cat > "$T/flake.lock" <<JSON
{
  "nodes": {
    "root":             { "inputs": { "nixpkgs": "nixpkgs", "nixpkgs-unstable": "nixpkgs-unstable", "nix-darwin": "nix-darwin", "hermes-agent": "hermes-agent" } },
    "nixpkgs":          { "locked": { "owner": "NixOS", "repo": "nixpkgs", "rev": "newstable",  "ref": "$NIXPKGS_REF" } },
    "nixpkgs-unstable": { "locked": { "owner": "NixOS", "repo": "nixpkgs", "rev": "newunstable", "ref": "nixpkgs-unstable" } },
    "nix-darwin":       { "locked": { "owner": "nix-darwin", "repo": "nix-darwin", "rev": "abc", "ref": "nix-darwin-26.05" } },
    "hermes-agent":     { "locked": { "type": "git", "rev": "deadbeef" } },
    "nixpkgs_2":        { "locked": { "owner": "NixOS", "repo": "nixpkgs", "rev": "aninternalnode", "ref": "nixpkgs-unstable" } }
  }
}
JSON
    cat > "$T/pins-snapshot.json" <<'JSON'
{
  "nodes": {
    "nixpkgs":          { "locked": { "rev": "oldstable" } },
    "nixpkgs-unstable": { "locked": { "rev": "oldunstable" } }
  }
}
JSON
    cp "$HERE/flake.nix" "$T/flake.nix"
    # Keep the fixture's SHAPE fixed. The assertions below count the two pins
    # this suite is written against (nixpkgs/thrift + nixpkgs-unstable/anyio),
    # but the LIVE registry's pin set is self-expiring — copying it verbatim
    # made these tests fail on legitimate pin changes (the anyio pin was
    # retired on 2026-10-15, leaving 31 failures). Keep the live `base` list
    # (it carries the real input URLs, including rev-pinned ones) and set the
    # pins explicitly.
    jq --arg branch "$NIXPKGS_URL" '.pins = [
          {input: "nixpkgs", branch: $branch,
           url: "github:NixOS/nixpkgs/774debe7a0d1b496e35677ad955a1011c6ff74f3", pnames: ["thrift"],
           since: "2026-01-01", reason: "test fixture"},
          {input: "nixpkgs-unstable", branch: "github:NixOS/nixpkgs/nixpkgs-unstable",
           url: "github:NixOS/nixpkgs/c9fe7d12cd78d1adcd12dd15e24432dde5b155a0", pnames: ["anyio"],
           since: "2026-01-01", reason: "test fixture"}
        ] | del(."$retired")' \
        "$HERE/flake-pins.json" > "$T/flake-pins.json"
    NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" bash "$S" apply > /dev/null 2>&1
}

run() { # run <stub-list> <stub-input|-> <subcommand...>
    local list="$1" only="$2"
    shift 2
    [ "$only" = "-" ] && only=""
    env NR_PINS_STUB_LIST="$list" NR_PINS_STUB_INPUT="$only" \
        NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
        NR_PINS_ATTR="darwinConfigurations.test.system" \
        NR_PINS_PROBE_STUB="$STUB" bash "$S" "$@"
}

run_fail() { # run_fail <subcommand...> — the probe itself fails (unevaluable)
    env NR_PINS_STUB_FAIL=1 \
        NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
        NR_PINS_ATTR="darwinConfigurations.test.system" \
        NR_PINS_PROBE_STUB="$STUB" bash "$S" "$@"
}

fake_nix() { # write a fake `nix` under $T/fakebin that emulates the fetcher cache
    mkdir -p "$T/fakebin"
    : > "$T/fakebin/argv.log"
    cat > "$T/fakebin/nix" <<'FAKE'
#!/usr/bin/env bash
# Fake `nix build --dry-run` for the fetcher-cache cases below. Real nix reuses
# a tarball-ttl-cached branch→rev row unless --refresh is given (see
# nr-pins-emptying-evidence-2026-10-14.md). So:
#   * --refresh present         → the branch re-resolves to its HEAD, and the
#                                 inputs named in $FAKE_NEEDS are listed as
#                                 needing a source build (the blocker is real).
#   * no --refresh, $FAKE_STALE → the probe reuses the stale row: the branch
#                                 resolves to the pinned rev, where the blocker
#                                 substitutes, so nothing is listed to build.
printf '%s\n' "$*" >> "$FAKE_LOG"
refresh=0; input=""; prev=""
for a in "$@"; do
    [ "$a" = "--refresh" ] && refresh=1
    [ "$prev" = "--override-input" ] && input="$a"
    prev="$a"
done
case " ${FAKE_NEEDS:-} " in *" $input "*) want=1 ;; *) want=0 ;; esac
[ "$refresh" -eq 1 ] || [ -z "${FAKE_STALE:-}" ] || want=0
[ "$want" -eq 0 ] && exit 0
hex="$(printf 'a%.0s' $(seq 1 32))"
if [ -n "${FAKE_ANSI:-}" ]; then
    # Real Lix 2.95 shape: the list arrives wrapped in progress-bar CSI
    # sequences (and CRs) even on a pipe — see the ANSI test below.
    printf '\033[?2026h\033[Kthese \033[35;1m1\033[0m derivations will be built:\033[0m\n'
    printf '\033[K  /nix/store/%s-%s-1.0.drv\033[0m\n' "$hex" "$FAKE_PNAME"
else
    printf 'these 1 derivations will be built:\n  /nix/store/%s-%s-1.0.drv\n' "$hex" "$FAKE_PNAME"
fi
FAKE
    chmod +x "$T/fakebin/nix"
}

fake_run() { # fake_run <needs-inputs> <pname> <stale|head> <subcommand...>
    local needs="$1" pname="$2" mode="$3" stale=""
    shift 3
    [ "$mode" = "stale" ] && stale=1
    env PATH="$T/fakebin:$PATH" FAKE_LOG="$T/fakebin/argv.log" \
        FAKE_NEEDS="$needs" FAKE_PNAME="$pname" FAKE_STALE="$stale" \
        FAKE_ANSI="${FAKE_ANSI:-}" \
        NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
        NR_PINS_ATTR="darwinConfigurations.test.system" \
        NR_PINS_PROBE_STUB= bash "$S" "$@"
}

apply_here() { # apply_here — run `apply` against the fixture without the stub
    NR_PINS_FLAKE_DIR="$T" bash "$S" apply
}

printf '\n== snapshot ==\n'
setup
run "" - snapshot > /dev/null
[ -f "$T/pins-snapshot.json" ] && [ "$(jq -r '.nodes.nixpkgs.locked.rev' "$T/pins-snapshot.json")" = "newstable" ] \
    && ok "snapshot copies the live lock revs" || bad "snapshot wrong"

printf '\n== check: blockers still present ==\n'
setup
run "thrift anyio" - check > /dev/null
check_rc 1 $? "check keeps both pins"
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 2 ] && ok "registry untouched" || bad "registry changed"

printf '\n== check: nothing needs building any more ==\n'
setup
run "" - check > /dev/null
check_rc 2 $? "check drops both pins"
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 0 ] && ok "registry emptied" || bad "registry still has pins"
grep -qF 'BEGIN nr-managed input pins' "$T/flake.nix" && ok "block retained" || bad "block lost"
# The bug this guards: emptying the registry used to delete the input
# DECLARATION itself (render_block emitted nothing for an empty registry),
# leaving every `inputs.X.follows = "nixpkgs"` dangling and breaking
# `nix flake update`. The block must still declare both nixpkgs inputs — now at
# their normal branch URLs rather than a pinned rev.
grep -qF "nixpkgs.url = \"$NIXPKGS_URL\"" "$T/flake.nix" \
    && ok "nixpkgs still declared at its branch url" || bad "nixpkgs declaration lost with the pin"
grep -qF 'nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable"' "$T/flake.nix" \
    && ok "nixpkgs-unstable still declared at its branch url" || bad "nixpkgs-unstable declaration lost with the pin"
n=$(grep -cE 'url = "github:NixOS/nixpkgs/[0-9a-f]{40}"' "$T/flake.nix" || true)
[ "$n" -eq 0 ] && ok "no pinned rev url survives an emptied registry" || bad "$n pinned rev url(s) left behind"
u="$(follows_unresolved)"; [ -z "$u" ] && ok "every follows target still resolves" || bad "dangling follows: $u"

printf '\n== check: a STALE fetcher-cache row must not drop the pin ==\n'
# The 2026-10-14 incident. probe() ran `nix build --dry-run` WITHOUT --refresh,
# so nix reused its tarball-ttl-cached branch→rev row (tarball-ttl = 3600). A row
# still resolving the branch to the PINNED rev makes the override a no-op there,
# the blocker substitutes, the dry run lists nothing to build — and `check`
# drops a pin whose blocker has not cleared, emptying the registry. RUN B of
# nr-pins-emptying-evidence-2026-10-14.md reproduces it; RUN C shows the one-word
# --refresh fix restores the correct verdict on the very same cache.
#
# The stub replaces probe() wholesale, so it can never see the flag. These two
# cases drive `check` through the REAL probe() with a fake `nix` on PATH instead.
setup
fake_nix
fake_run "nixpkgs-unstable" anyio stale check > "$T/refresh.out" 2>&1
check_rc 2 $? "check reports the drop of the genuinely-cleared pin"
[ "$(jq -r '.pins | map(.input) | join(",")' "$T/flake-pins.json")" = "nixpkgs-unstable" ] \
    && ok "kept the pin whose blocker is still unbuilt at the branch head" \
    || bad "a stale cache row dropped it: $(jq -c '.pins|map(.input)' "$T/flake-pins.json")"
n=$(grep -c -- '--refresh' "$T/fakebin/argv.log" || true)
[ "$n" -eq 2 ] && ok "both probes asked nix to re-resolve the branch (--refresh)" \
    || bad "$n/2 probe(s) reused the cached branch→rev row (no --refresh)"

printf '\n== check: a branch-head row that substitutes still drops the pin ==\n'
# The other direction: --refresh must not make a genuinely-cleared pin
# undroppable. Nothing needs building at the branch head here, so the pin goes —
# and the flag is still on every probe.
setup
fake_nix
fake_run "" "" head check > "$T/refresh-head.out" 2>&1
check_rc 2 $? "check drops a pin whose blocker has cleared at the head"
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 0 ] && ok "registry emptied" \
    || bad "pin kept: $(jq -c '.pins|map(.input)' "$T/flake-pins.json")"
n=$(grep -c -- '--refresh' "$T/fakebin/argv.log" || true)
[ "$n" -eq 2 ] && ok "the refreshed probes still resolved the branch" \
    || bad "$n/2 probe(s) ran without --refresh"
u="$(follows_unresolved)"; [ -z "$u" ] && ok "every follows target still resolves" || bad "dangling follows: $u"

printf '\n== check: ANSI-wrapped probe output must still be parsed ==\n'
# 2026-11-13. Lix 2.95 emits the dry-run list with CSI sequences and CRs even
# when stdout is a pipe, so each drv line ends in `\e[0m` rather than `.drv`.
# needs_build()'s sed anchors on `\.drv$`, so it matched nothing and every input
# was exonerated: `check` dropped nixpkgs pins whose blocker had NOT cleared,
# and `diagnose` reported "its branch head does not need <pkg> built — not the
# culprit" for a head that really does build it (observed with
# python3.12-dunamai). The anyio pin's blocker is present here, so it must stay.
setup
fake_nix
FAKE_ANSI=1 fake_run "nixpkgs-unstable" anyio head check > "$T/ansi.out" 2>&1
check_rc 2 $? "check drops only the genuinely-cleared pin"
[ "$(jq -r '.pins | map(.input) | join(",")' "$T/flake-pins.json")" = "nixpkgs-unstable" ] \
    && ok "ANSI escapes did not hide the drv list" \
    || bad "escapes hid the list: $(jq -c '.pins|map(.input)' "$T/flake-pins.json")"

printf '\n== check: a repeated run at the same branch head reuses the cached verdict ==\n'
setup
: > "$T/calls1"
NR_PINS_STUB_ATTR_OUT="$T/calls1" run "thrift anyio" - check > "$T/cache1.out" 2>&1
check_rc 1 $? "first check keeps both pins"
[ "$(wc -l < "$T/calls1" | tr -d ' ')" -eq 2 ] \
    && ok "first check probed both pins" || bad "first check ran $(wc -l < "$T/calls1") probe(s)"
[ -s "$T/pins-cache.json" ] && ok "still-building verdicts were cached" || bad "no cache file written"
: > "$T/calls2"
NR_PINS_STUB_ATTR_OUT="$T/calls2" run "thrift anyio" - check > "$T/cache2.out" 2>&1
check_rc 1 $? "second check keeps both pins"
[ ! -s "$T/calls2" ] && ok "second check ran no probes" \
    || bad "second check ran $(wc -l < "$T/calls2") probe(s)"
grep -q 'reusing cached probe' "$T/cache2.out" && ok "says it reused the cache" \
    || bad "no cache reuse message: $(tail -2 "$T/cache2.out" | tr '\n' ' ')"

printf '\n== check: a moved branch head invalidates the cache ==\n'
setup
NR_PINS_STUB_ATTR_OUT="$T/head1" run "thrift anyio" - check > /dev/null 2>&1
: > "$T/head2"
NR_PINS_HEAD_REV=newhead NR_PINS_STUB_ATTR_OUT="$T/head2" run "thrift anyio" - check > /dev/null 2>&1
[ "$(wc -l < "$T/head2" | tr -d ' ')" -eq 2 ] \
    && ok "new branch head re-probed both pins" \
    || bad "new branch head ran $(wc -l < "$T/head2") probe(s)"

printf '\n== check: an expired cache entry re-probes ==\n'
setup
NR_PINS_NOW=1000000 NR_PINS_STUB_ATTR_OUT="$T/ttl1" run "thrift anyio" - check > /dev/null 2>&1
: > "$T/ttl2"
NR_PINS_NOW=2000000 NR_PINS_STUB_ATTR_OUT="$T/ttl2" run "thrift anyio" - check > /dev/null 2>&1
[ "$(wc -l < "$T/ttl2" | tr -d ' ')" -eq 2 ] \
    && ok "expired cache entry re-probed both pins" \
    || bad "expired entry ran $(wc -l < "$T/ttl2") probe(s)"

printf '\n== check: a flake change invalidates the cache ==\n'
setup
run "thrift anyio" - check > /dev/null 2>&1
printf '\n# local eval change\n' >> "$T/flake.nix"
: > "$T/fp2"
NR_PINS_STUB_ATTR_OUT="$T/fp2" run "thrift anyio" - check > /dev/null 2>&1
[ "$(wc -l < "$T/fp2" | tr -d ' ')" -eq 2 ] \
    && ok "changed flake.nix re-probed both pins" \
    || bad "changed flake ran $(wc -l < "$T/fp2") probe(s)"

printf '\n== check: only "still builds" verdicts are cached ==\n'
setup
NR_PINS_STUB_ATTR_OUT="$T/clear-calls" run "" - check > /dev/null 2>&1
check_rc 2 $? "cleared check drops both pins"
if [ -f "$T/pins-cache.json" ] && [ "$(jq '.entries | length' "$T/pins-cache.json")" -gt 0 ]; then
    bad "cached a cleared verdict"
else
    ok "cleared verdicts are never cached"
fi
setup
run_fail check > /dev/null 2>&1
if [ -f "$T/pins-cache.json" ] && [ "$(jq '.entries | length' "$T/pins-cache.json")" -gt 0 ]; then
    bad "cached a failed probe"
else
    ok "failed probes are never cached"
fi

printf '\n== check: only one blocker cleared ==\n'
setup
run "thrift" - check > /dev/null
check_rc 2 $? "check reports a change (rc 2)"
[ "$(jq -r '.pins | map(.input) | join(",")' "$T/flake-pins.json")" = "nixpkgs" ] \
    && ok "kept the still-blocked pin (nixpkgs), dropped the cleared one (nixpkgs-unstable)" \
    || bad "wrong pins left: $(jq -c '.pins|map(.input)' "$T/flake-pins.json")"

printf '\n== name matching: a version-interpreter-prefixed drv still matches ==\n'
setup
run "python3.12-anyio-4.14.2" - check > /dev/null
[ "$(jq -r '.pins | map(.input) | join(",")' "$T/flake-pins.json")" = "nixpkgs-unstable" ] \
    && ok "anyio matched inside python3.12-anyio-4.14.2" \
    || bad "prefix match failed: $(jq -c '.pins|map(.input)' "$T/flake-pins.json")"

printf '\n== diagnose: pins the culprit at its last-good rev ==\n'
setup
cat > "$T/failing.log" <<'LOG'
error: builder for '/nix/store/a4qflb2vpddmdll0m7rp1qsl4g17vpbj-thrift-0.24.0.drv' failed with exit code 2
error: 1 dependencies of derivation '/nix/store/zzz-darwin-system-26.05.drv' failed to build
LOG
run "thrift" - diagnose "$T/failing.log" > /dev/null
check_rc 2 $? "diagnose pins something"
[ "$(jq -r '.pins[] | select(.input=="nixpkgs") | .url' "$T/flake-pins.json")" = "github:NixOS/nixpkgs/oldstable" ] \
    && ok "pinned nixpkgs at the SNAPSHOT rev (newstable was the bad one)" \
    || bad "wrong url: $(jq -r '.pins[] | select(.input=="nixpkgs") | .url' "$T/flake-pins.json")"
grep -qF 'github:NixOS/nixpkgs/oldstable' "$T/flake.nix" && ok "block regenerated with the pin" || bad "block not regenerated"

printf '\n== diagnose: an ANSI-coloured (nh) log still yields the failing derivation ==\n'
setup
# nix-output-monitor — the tool `nr` tees into the log diagnose is handed —
# colours the store path INSIDE the quotes:
#   error: builder for '<ESC>[35;1m/nix/store/<hash>-<name>.drv<ESC>[0m' failed ...
# A literal "builder for '/nix/store/..." grep therefore never matches an nh log
# and the failure reads as "no failing derivation (eval error?)", so the culprit
# is never pinned and `nr --update` can never self-heal.
printf "error: builder for '\033[35;1m/nix/store/a4qflb2vpddmdll0m7rp1qsl4g17vpbj-thrift-0.24.0.drv\033[0m' failed with exit code 2\n" > "$T/failing-ansi.log"
run "thrift" - diagnose "$T/failing-ansi.log" > /dev/null
check_rc 2 $? "diagnose pins from an ANSI-coloured nh log"
[ "$(jq -r '.pins[] | select(.input=="nixpkgs") | .url' "$T/flake-pins.json")" = "github:NixOS/nixpkgs/oldstable" ] \
    && ok "pinned nixpkgs at the snapshot rev" \
    || bad "wrong url: $(jq -r '.pins[] | select(.input=="nixpkgs") | .url' "$T/flake-pins.json")"

printf '\n== diagnose: a rev-locked flake.lock (no .locked.ref) still probes ==\n'
setup
# The REAL flake.lock never carries `.locked.ref`: while a pin is active the
# input is locked by rev (owner/repo/rev only) and the declared ref lives in
# `.original`. Reading the branch URL out of the lock therefore made every
# diagnose probe bail with "no branch ref in flake.lock" and nothing was ever
# pinned — the fixture above masked it by hand-writing a `ref`. The registry's
# `base` list is the canonical source for an input's normal branch URL.
jq '.nodes.nixpkgs.locked |= del(.ref) | .nodes["nixpkgs-unstable"].locked |= del(.ref)' \
    "$T/flake.lock" > "$T/revlock.tmp" && mv "$T/revlock.tmp" "$T/flake.lock"
run "thrift" - diagnose "$T/failing.log" > /dev/null
check_rc 2 $? "diagnose pins without .locked.ref"
[ "$(jq -r '.pins[] | select(.input=="nixpkgs") | .url' "$T/flake-pins.json")" = "github:NixOS/nixpkgs/oldstable" ] \
    && ok "pinned nixpkgs at the snapshot rev" \
    || bad "wrong url: $(jq -r '.pins[] | select(.input=="nixpkgs") | .url' "$T/flake-pins.json")"
[ "$(jq -r '.pins[] | select(.input=="nixpkgs") | .branch' "$T/flake-pins.json")" = "$NIXPKGS_URL" ] \
    && ok "recorded the branch url from the registry base" \
    || bad "wrong branch: $(jq -r '.pins[] | select(.input=="nixpkgs") | .branch' "$T/flake-pins.json")"

printf '\n== diagnose: eval failure (no failing derivation) ==\n'
setup
printf 'error: undefined variable foo\n' > "$T/eval.log"
run "thrift" - diagnose "$T/eval.log" > /dev/null
check_rc 1 $? "diagnose declines to pin an eval error"
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 2 ] && ok "registry unchanged" || bad "registry changed"

printf '\n== diagnose: package no nixpkgs input would need (your own breakage) ==\n'
setup
cat > "$T/own.log" <<'LOG'
error: builder for '/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-photo-export-0.2.5.drv' failed with exit code 1
LOG
run "photo-export" some-other-input diagnose "$T/own.log" > /dev/null
check_rc 1 $? "diagnose refuses to pin a non-nixpkgs failure"
grep -qE '^[[:space:]]*photo-export' "$T/flake.nix" && bad "pinned something bogus" || ok "no bogus pin"

printf '\n== diagnose: culprit input did not move ==\n'
setup
cp "$T/flake.lock" "$T/pins-snapshot.json"
run "thrift" - diagnose "$T/failing.log" 2>/dev/null > /dev/null
check_rc 1 $? "diagnose declines when no input moved"

printf '\n== apply: idempotent ==\n'
setup
apply_here > /dev/null 2>&1
cp "$T/flake.nix" "$T/flake.once.nix"
apply_here > /dev/null 2>&1
diff -q "$T/flake.once.nix" "$T/flake.nix" > /dev/null && ok "second apply is a no-op" || bad "apply is not idempotent"

printf '\n== render: a pinned entry keeps its pinned rev url ==\n'
setup
apply_here > /dev/null 2>&1
grep -qF 'nixpkgs.url = "github:NixOS/nixpkgs/774debe7a0d1b496e35677ad955a1011c6ff74f3"' "$T/flake.nix" \
    && ok "pinned nixpkgs renders its pinned rev" || bad "pinned nixpkgs rev not rendered"
grep -qF 'nixpkgs-unstable.url = "github:NixOS/nixpkgs/c9fe7d12cd78d1adcd12dd15e24432dde5b155a0"' "$T/flake.nix" \
    && ok "pinned nixpkgs-unstable renders its pinned rev" || bad "pinned nixpkgs-unstable rev not rendered"
n=$(grep -cE 'url = "github:NixOS/nixpkgs/(nixos-[0-9.]+|nixpkgs-unstable)"' "$T/flake.nix" || true)
[ "$n" -eq 0 ] && ok "no branch url leaks while a pin is active" || bad "$n branch url(s) rendered despite the pins"
u="$(follows_unresolved)"; [ -z "$u" ] && ok "every follows target resolves" || bad "dangling follows: $u"

printf '\n== compat: a registry with no base list still declares the owned inputs ==\n'
setup
printf '{\n  "pins": []\n}\n' > "$T/flake-pins.json"
apply_here > /dev/null 2>&1
grep -qF "nixpkgs.url = \"$NIXPKGS_URL\"" "$T/flake.nix" \
    && ok "nixpkgs declared from the default base" || bad "nixpkgs not declared"
grep -qF 'nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable"' "$T/flake.nix" \
    && ok "nixpkgs-unstable declared from the default base" || bad "nixpkgs-unstable not declared"
u="$(follows_unresolved)"; [ -z "$u" ] && ok "every follows target resolves" || bad "dangling follows: $u"
# ...and the broken on-disk state (empty pins, block with no input declarations)
# is repaired by `check`.
setup
printf '{\n  "pins": []\n}\n' > "$T/flake-pins.json"
grep -vE '^[[:space:]]*(nixpkgs|nixpkgs-unstable)\.url' "$T/flake.nix" > "$T/noin" && mv "$T/noin" "$T/flake.nix"
grep -qE '^[[:space:]]*nixpkgs\.url' "$T/flake.nix" && bad "fixture not actually broken" || ok "fixture mimics the broken on-disk state"
run "thrift anyio" - check > "$T/repair.out" 2>&1
check_rc 2 $? "check repairs the broken block"
u="$(follows_unresolved)"; [ -z "$u" ] && ok "repaired block resolves every follows target" || bad "dangling follows: $u"

printf '\n== check: a probe that CANNOT be evaluated must KEEP the pins ==\n'
setup
run_fail check > /dev/null 2>&1
check_rc 1 $? "check keeps pins when the probe fails"
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 2 ] && ok "registry untouched on probe failure" \
    || bad "registry changed on probe failure: $(jq -c '.pins|map(.input)' "$T/flake-pins.json")"
grep -qF 'github:NixOS/nixpkgs/774debe7a0d1b496e35677ad955a1011c6ff74f3' "$T/flake.nix" \
    && ok "pin line still in flake.nix" || bad "a failed probe dropped the pin"

printf '\n== diagnose: a probe that CANNOT be evaluated must NOT pin ==\n'
setup
cat > "$T/failing2.log" <<'LOG'
error: builder for '/nix/store/a4qflb2vpddmdll0m7rp1qsl4g17vpbj-thrift-0.24.0.drv' failed with exit code 2
LOG
run_fail diagnose "$T/failing2.log" > /dev/null 2>&1
check_rc 1 $? "diagnose declines when the probe cannot run"

printf '\n== apply: refuses to truncate a file whose END marker is gone ==\n'
setup
grep -v 'END nr-managed input pins' "$T/flake.nix" > "$T/broken" && mv "$T/broken" "$T/flake.nix"
cp "$T/flake.nix" "$T/before.bak"
apply_here > /dev/null 2>&1
rc=$?
[ "$rc" -ne 0 ] && ok "apply refused (rc $rc)" || bad "apply reported success on a marker-less file"
diff -q "$T/before.bak" "$T/flake.nix" > /dev/null && ok "flake.nix left untouched" || bad "flake.nix was modified"

printf '\n== apply: refuses a duplicated block ==\n'
setup
sed -n '/BEGIN nr-managed input pins/,/END nr-managed input pins/p' "$T/flake.nix" > "$T/block.txt"
awk -v b="$T/block.txt" '{ print; if ($0 ~ /END nr-managed input pins/ && !d) { while ((getline l < b) > 0) print l; close(b); d=1 } }' \
    "$T/flake.nix" > "$T/dup" && mv "$T/dup" "$T/flake.nix"
cp "$T/flake.nix" "$T/dup.bak"
apply_here > /dev/null 2>&1
rc=$?
[ "$rc" -ne 0 ] && ok "apply refused a duplicated block (rc $rc)" || bad "apply accepted a duplicated block"
diff -q "$T/dup.bak" "$T/flake.nix" > /dev/null && ok "flake.nix left untouched" || bad "flake.nix was modified"

printf '\n== diagnose: a probe error must not be reported as "not the culprit" ==\n'
setup
cat > "$T/failing3.log" <<'LOG'
error: builder for '/nix/store/a4qflb2vpddmdll0m7rp1qsl4g17vpbj-thrift-0.24.0.drv' failed with exit code 2
LOG
run_fail diagnose "$T/failing3.log" > "$T/diag.out" 2>&1
check_rc 1 $? "diagnose declines"
grep -q 'could not be evaluated' "$T/diag.out" && ok "reports the probe failure honestly" \
    || bad "did not report the probe failure: $(tail -2 "$T/diag.out" | tr '\n' ' ')"
grep -q 'nothing pinnable' "$T/diag.out" && bad "still claims not-a-regression on a probe error" \
    || ok "does not claim not-a-regression"
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 2 ] && ok "registry unchanged" || bad "registry changed"

printf '\n== check: a registry entry with missing pnames must keep the pin ==\n'
setup
jq 'del(.pins[0].pnames)' "$T/flake-pins.json" > "$T/reg.tmp" && mv "$T/reg.tmp" "$T/flake-pins.json"
run "thrift anyio" - check > /dev/null 2>&1
check_rc 1 $? "check keeps the pin it cannot read"
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 2 ] && ok "registry intact" || bad "an unreadable entry was dropped"

printf '\n== snapshot: a failed read must not clobber the previous snapshot ==\n'
setup
printf '{"nodes":{"nixpkgs":{"locked":{"rev":"GOODBASELINE"}}}}\n' > "$T/pins-snapshot.json"
rm -f "$T/flake.lock"
run "" - snapshot > /dev/null 2>&1
rc=$?
[ "$rc" -ne 0 ] && ok "snapshot refused (rc $rc)" || bad "snapshot reported success with no flake.lock"
[ "$(jq -r '.nodes.nixpkgs.locked.rev' "$T/pins-snapshot.json" 2>/dev/null)" = "GOODBASELINE" ] \
    && ok "previous snapshot preserved" || bad "previous snapshot was clobbered"

printf '\n== fail-closed: a corrupt registry must not read as "no pins" ==\n'
setup
mkdir -p "$WT"
printf '{ not json\n' > "$T/flake-pins.json"
run "thrift anyio" - check > "$WT/corrupt.out" 2>&1
check_rc 1 $? "check refuses a corrupt registry"
grep -q 'pin registry' "$WT/corrupt.out" && ok "names the unreadable registry" || bad "no such message"
printf "error: builder for '/nix/store/a4qflb2vpddmdll0m7rp1qsl4g17vpbj-thrift-0.24.0.drv' failed with exit code 2\n" > "$WT/failing.log"
run_fail diagnose "$WT/failing.log" > "$WT/corrupt2.out" 2>&1
check_rc 1 $? "diagnose refuses a corrupt registry"
grep -q 'pin registry' "$WT/corrupt2.out" && ok "diagnose names it too" || bad "no such message"

printf '\n== fail-closed: diagnose with no snapshot must refuse, not exonerate ==\n'
setup
rm -f "$T/pins-snapshot.json"
run_fail diagnose "$WT/failing.log" > "$WT/nosnap.out" 2>&1
check_rc 1 $? "diagnose refuses without a snapshot"
grep -q 'no readable snapshot' "$WT/nosnap.out" && ok "says the snapshot is unreadable" || bad "no such message"
grep -q 'nothing pinnable' "$WT/nosnap.out" && bad "exonerated on an unreadable snapshot" || ok "no exonerating verdict"

printf '\n== fail-closed: a registry write failure must not exonerate ==\n'
setup
chmod 555 "$T"
run "thrift" - diagnose "$WT/failing.log" > "$WT/roreg.out" 2>&1
chmod 755 "$T"
grep -q 'could not write the registry' "$WT/roreg.out" && ok "reports the write failure" || bad "write failure not reported: $(tail -2 "$WT/roreg.out" | tr '\n' ' ')"
grep -q 'nothing pinnable' "$WT/roreg.out" && bad "claimed not-a-regression despite the write failure" || ok "does not claim not-a-regression"

printf '\n== snapshot: a lock with no .nodes is refused ==\n'
setup
printf '{"version":7}\n' > "$T/flake.lock"
printf '{"nodes":{"nixpkgs":{"locked":{"rev":"GOODBASELINE"}}}}\n' > "$T/pins-snapshot.json"
run "" - snapshot > "$WT/nonodes.out" 2>&1
check_rc 1 $? "snapshot refuses a lock with no .nodes"
[ "$(jq -r '.nodes.nixpkgs.locked.rev' "$T/pins-snapshot.json" 2>/dev/null)" = "GOODBASELINE" ] \
    && ok "baseline preserved" || bad "baseline clobbered"
grep -q 'no .nodes' "$WT/nonodes.out" && ok "says why" || bad "no such message"

printf '\n== check: a null member in pnames must keep the pin, not probe a partial list ==\n'
setup
jq '.pins[0].pnames = ["thrift", null]' "$T/flake-pins.json" > "$WT/reg.tmp" && mv "$WT/reg.tmp" "$T/flake-pins.json"
run "thrift anyio" - check > /dev/null 2>&1
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 2 ] && ok "kept the pin with a partial/null pnames" || bad "dropped or truncated the entry"

printf '\n== fail-closed: a readable but corrupt snapshot must not exonerate ==\n'
setup
printf '{"nodes": {"nixpkgs": {"locked": {"rev": "oldstable"\n' > "$T/pins-snapshot.json"
run "thrift" - diagnose "$WT/failing.log" > "$WT/badsnap.out" 2>&1
check_rc 1 $? "diagnose refuses a corrupt snapshot"
grep -q 'nothing pinnable' "$WT/badsnap.out" && bad "exonerated on a corrupt snapshot" || ok "no exonerating verdict"
grep -q 'no usable nodes' "$WT/badsnap.out" && ok "says the snapshot has no usable nodes" || bad "no such message"

printf '\n== fail-closed: a node-less snapshot must not exonerate ==\n'
setup
printf '{}' > "$T/pins-snapshot.json"
run "thrift" - diagnose "$WT/failing.log" > "$WT/emptysnap.out" 2>&1
check_rc 1 $? "diagnose refuses a node-less snapshot"
grep -q 'nothing pinnable' "$WT/emptysnap.out" && bad "exonerated on an empty snapshot" || ok "no exonerating verdict"

printf '\n== fail-closed: a corrupt flake.lock must not exonerate ==\n'
setup
printf '{ not valid json\n' > "$T/flake.lock"
run "thrift" - diagnose "$WT/failing.log" > "$WT/badlock.out" 2>&1
check_rc 1 $? "diagnose refuses a corrupt lock"
grep -q 'nothing pinnable' "$WT/badlock.out" && bad "exonerated on a corrupt lock" || ok "no exonerating verdict"
grep -q 'cannot read flake.lock' "$WT/badlock.out" && ok "names the lock" || bad "no such message"

printf '\n== fail-closed: a shape-corrupt registry must not read as "no pins" ==\n'
for bad in '{}' '{"pins": null}' '{"pins": {}}'; do
    setup
    printf '%s\n' "$bad" > "$T/flake-pins.json"
    run "thrift anyio" - check > "$WT/badreg.out" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then bad "check returned 0 for registry $bad"; else ok "check refuses $bad (rc $rc)"; fi
done
grep -q "no 'pins' array" "$WT/badreg.out" && ok "names the missing pins array" || bad "no such message"

printf '\n== fail-closed: an input absent from the snapshot must not exonerate ==\n'
setup
jq 'del(.nodes["nixpkgs"])' "$T/pins-snapshot.json" > "$WT/snap.tmp" && mv "$WT/snap.tmp" "$T/pins-snapshot.json"
run "thrift" - diagnose "$WT/failing.log" > "$WT/partial.out" 2>&1
grep -q 'no rev for it in the snapshot' "$WT/partial.out" && ok "reports the input it cannot judge" || bad "no such message"
grep -q 'nothing pinnable' "$WT/partial.out" && bad "exonerated with an input absent from the snapshot" || ok "no exonerating verdict"

printf '\n== fail-closed: a shapeless flake.lock must not exonerate ==\n'
for bad in '{"nodes": {}}' \
    '{"nodes":{"root":{"inputs":{"nixpkgs":"nixpkgs"}}}}' \
    '{"nodes":{"root":{"inputs":{"nixpkgs":"nixpkgs"}},"nixpkgs":{"locked":{"repo":"nixpkgs","rev":"x","ref":"nixos-26.05"}}}}'; do
    setup
    printf '%s\n' "$bad" > "$T/flake.lock"
    run "thrift" - diagnose "$WT/failing.log" > "$WT/badlock2.out" 2>&1
    rc=$?
    grep -q 'nothing pinnable' "$WT/badlock2.out" && bad "exonerated on lock: $bad" || ok "no exonerating verdict (rc $rc)"
done
grep -qE 'no nodes|cannot tell which input regressed' "$WT/badlock2.out" && ok "says it cannot tell" || bad "no such message"

printf '\n== fail-closed: an incomplete registry entry must be refused ==\n'
setup
jq 'del(.pins[0].url)' "$T/flake-pins.json" > "$WT/r.tmp" && mv "$WT/r.tmp" "$T/flake-pins.json"
run "thrift" - check > "$WT/nourl.out" 2>&1
check_rc 1 $? "check refuses a pin with no url"
grep -q 'pin registry' "$WT/nourl.out" && ok "names the field rule" || bad "no such message"

printf '\n== fail-closed: a bad base list must be refused ==\n'
for mut in '.base = []' \
    '.base = "nixpkgs"' \
    '.base = [{"input": "nixpkgs"}]' \
    '.base = [{"input": "nixpkgs", "url": "github:NixOS/nixpkgs/dead beef"}]' \
    '.base = [{"input": "nixpkgs\\n", "url": "github:NixOS/nixpkgs/nixos-26.05"}]' \
    '.base = [{"input": "nixpkgs", "url": ""}]'; do
    setup
    jq "$mut" "$T/flake-pins.json" > "$WT/b.tmp" && mv "$WT/b.tmp" "$T/flake-pins.json"
    run "thrift" - check > "$WT/badb.out" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then bad "accepted a bad base: $mut"; else ok "refused (rc $rc)"; fi
done
grep -q "pin registry" "$WT/badb.out" && ok "names the base rule" || bad "no such message"

printf '\n== fail-closed: a pin outside the base list must be refused ==\n'
setup
jq '.base = [{"input": "nixpkgs", "url": "github:NixOS/nixpkgs/nixos-26.05"}]' "$T/flake-pins.json" > "$WT/o.tmp" && mv "$WT/o.tmp" "$T/flake-pins.json"
run "thrift anyio" - check > "$WT/outside.out" 2>&1
rc=$?
[ "$rc" -ne 0 ] && ok "refused a pin its base does not cover (rc $rc)" || bad "accepted an uncovered pin"
grep -q 'base list does not declare it' "$WT/outside.out" && ok "says to add it to base" || bad "no such message: $(tail -1 "$WT/outside.out")"

printf '\n== fail-closed (S1): a base that omits a FOLLOWED input must be refused ==\n'
# The original bug, one level up: base is non-empty and self-consistent but does
# not declare an input flake.nix follows. Nothing in flake.nix declares
# nixpkgs-unstable outside the block, so omitting it here re-creates the
# dangling-follows flake silently — unless the coverage guard refuses it.
setup
jq '.base = [.base[0]] | .pins = []' "$T/flake-pins.json" > "$WT/s1.tmp" && mv "$WT/s1.tmp" "$T/flake-pins.json"
run "thrift anyio" - check > "$WT/s1.out" 2>&1
rc=$?
[ "$rc" -ne 0 ] && ok "refused (rc $rc)" || bad "accepted a base that omits a followed input"
grep -q "follows 'nixpkgs-unstable'" "$WT/s1.out" && ok "names the dangling follows target" || bad "no such message: $(tail -1 "$WT/s1.out")"
# ...and the same base WITH the missing entry is accepted.
setup
jq '.pins = []' "$T/flake-pins.json" > "$WT/s1b.tmp" && mv "$WT/s1b.tmp" "$T/flake-pins.json"
run "thrift anyio" - check > "$WT/s1b.out" 2>&1
rc=$?
[ "$rc" -ne 1 ] && ok "a complete base is accepted (rc $rc)" || bad "refused a complete base: $(tail -1 "$WT/s1b.out")"

printf '\n== diagnose (S2): pinning an input base omits must extend base, not brick the registry ==\n'
setup
# Add a third nixpkgs-family root input that `base` does not declare, and make it
# the only one that moved, so diagnose pins exactly it.
jq '.nodes["nixpkgs-stable"] = {locked: {owner: "NixOS", repo: "nixpkgs", rev: "newstable3", ref: "nixos-26.05"}}
    | .nodes.root.inputs["nixpkgs-stable"] = "nixpkgs-stable"' "$T/flake.lock" > "$WT/s2.lock" && mv "$WT/s2.lock" "$T/flake.lock"
jq '.nodes["nixpkgs-stable"] = {locked: {rev: "oldstable3"}}' "$T/pins-snapshot.json" > "$WT/s2.snap" && mv "$WT/s2.snap" "$T/pins-snapshot.json"
run "thrift" - diagnose "$T/failing.log" > "$WT/s2.out" 2>&1
check_rc 2 $? "diagnose pins the uncovered input"
grep -q 'nixpkgs-stable' "$T/flake-pins.json" && ok "the pin was recorded" || bad "no pin recorded"
jq -e '.base | map(.input) | index("nixpkgs-stable") != null' "$T/flake-pins.json" > /dev/null 2>&1 \
    && ok "base was extended to cover it" || bad "base still omits the pinned input"
# The point of the fix: the registry diagnose just wrote must still be usable.
run "thrift" - apply > "$WT/s2b.out" 2>&1
check_rc 0 $? "the registry it wrote is still usable"
grep -q 'base list does not declare it' "$WT/s2b.out" && bad "the registry was bricked" || ok "no coverage refusal"

printf '\n== check: flake.nix is reconciled to an empty registry ==\n'
setup
printf '{\n  "pins": []\n}\n' > "$T/flake-pins.json"
run "thrift anyio" - check > "$WT/reconcile.out" 2>&1
check_rc 2 $? "reports the reconciliation as a change"
n=$(grep -cE 'url = "github:NixOS/nixpkgs/[0-9a-f]{40}"' "$T/flake.nix" || true)
[ "$n" -eq 0 ] && ok "pinned rev lines removed to match the empty registry" || bad "$n pinned rev line(s) left behind"
grep -qF "nixpkgs.url = \"$NIXPKGS_URL\"" "$T/flake.nix" \
    && ok "nixpkgs falls back to its branch url" || bad "nixpkgs declaration lost"
grep -qF 'nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable"' "$T/flake.nix" \
    && ok "nixpkgs-unstable falls back to its branch url" || bad "nixpkgs-unstable declaration lost"
u="$(follows_unresolved)"; [ -z "$u" ] && ok "every follows target resolves after reconcile" || bad "dangling follows: $u"

printf '\n== fail-closed: an entry with a broken field must be refused ==\n'
for mut in 'del(.pins[0].since)' \
    'del(.pins[0].reason)' \
    '.pins[0].branch = "nixos 26.05"' \
    '.pins[0].url = "github:NixOS/nixpkgs/deadbeef\nnixpkgs.url = \"evil\";"' \
    '.pins[0].since = "2026-10-09\n    evil.url = \"github:evil/evil/abc\"; #"' \
    '.pins[0].input = "nixpkgs\n"'; do
    setup
    jq "$mut" "$T/flake-pins.json" > "$WT/m.tmp" && mv "$WT/m.tmp" "$T/flake-pins.json"
    run "thrift" - check > "$WT/mut.out" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then bad "check accepted a bad entry: $mut"; else ok "refused (rc $rc)"; fi
done
grep -q 'pin registry' "$WT/mut.out" && ok "names the rule" || bad "no such message"

printf '\n== check forwards an explicit attr, not the subcommand name ==\n'
setup
: > "$WT/attrs.txt"
NR_PINS_STUB_ATTR_OUT="$WT/attrs.txt" run "thrift" - check darwinConfigurations.test.system > /dev/null 2>&1
attrs="$(sort -u "$WT/attrs.txt" | tr '\n' ' ')"
[ "${attrs% }" = "darwinConfigurations.test.system" ] && ok "attr forwarded verbatim" \
    || bad "attr leaked/ignored: got '${attrs% }'"


# --------------------------------------------------- rev-pinned inputs (pi) --
# pi is a third-party input locked to a *release rev* rather than a branch. It
# cannot be probed against a branch head, so `diagnose` reverts it by matching
# the failing derivation's package name, and `check` decides keep-vs-drop by
# comparing the registry's base URL with the URL recorded at pin time.

setup_rev_input() { # setup + a rev-pinned input `pi` that moved in this update
    setup
    jq '.nodes.pi = {locked: {owner: "earendil-works", repo: "pi",
        rev: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", type: "git"}}' \
        "$T/flake.lock" > "$T/l.tmp" && mv "$T/l.tmp" "$T/flake.lock"
    jq '.nodes.pi = {locked: {rev: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}' \
        "$T/pins-snapshot.json" > "$T/s.tmp" && mv "$T/s.tmp" "$T/pins-snapshot.json"
}

printf '\n== diagnose: a failing rev-pinned input is reverted ==\n'
setup_rev_input
cat > "$T/pi.log" <<'LOG'
error: builder for '/nix/store/cccccccccccccccccccccccccccccccc-pi-1.4.0.drv' failed with exit code 1
LOG
run "" - diagnose "$T/pi.log" > /dev/null
check_rc 2 $? "diagnose reverts a moved rev-pinned input"
[ "$(jq -r '.pins[] | select(.input=="pi") | .url' "$T/flake-pins.json")" \
    = "git+https://github.com/earendil-works/pi?rev=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ] \
    && ok "reverted pi to the snapshot rev" \
    || bad "wrong pi url: $(jq -r '.pins[] | select(.input=="pi") | .url' "$T/flake-pins.json")"
[ "$(jq -r '.pins[] | select(.input=="pi") | .branch' "$T/flake-pins.json")" \
    = "$(jq -r '.base[] | select(.input=="pi") | .url' "$T/flake-pins.json")" ] \
    && ok "recorded the rejected release as the pin's normal URL" || bad "wrong pi branch"
grep -qF 'rev=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' "$T/flake.nix" \
    && ok "flake.nix renders the reverted rev" || bad "reverted rev not rendered"

printf '\n== check: a reverted rev-pin stays pinned for the same release ==\n'
run "thrift anyio" - check > /dev/null
check_rc 1 $? "check keeps the rev-pin for the release that failed"
[ "$(jq '[.pins[] | select(.input=="pi")] | length' "$T/flake-pins.json")" -eq 1 ] \
    && ok "pi pin retained" || bad "pi pin dropped"

printf '\n== check: a newer release drops the rev-pin ==\n'
jq '.base |= map(if .input=="pi" then .url="git+https://github.com/earendil-works/pi?rev=dddddddddddddddddddddddddddddddddddddddd" else . end)' \
    "$T/flake-pins.json" > "$T/r.tmp" && mv "$T/r.tmp" "$T/flake-pins.json"
run "thrift anyio" - check > /dev/null
check_rc 2 $? "check drops the rev-pin for a new release"
[ "$(jq '[.pins[] | select(.input=="pi")] | length' "$T/flake-pins.json")" -eq 0 ] \
    && ok "pi pin dropped" || bad "pi pin still present"
grep -qF 'rev=dddddddddddddddddddddddddddddddddddddddd' "$T/flake.nix" \
    && ok "flake.nix renders the new release" || bad "new release not rendered"

printf '\n== diagnose: an unrelated failure does not revert the rev-pin ==\n'
setup_rev_input
cat > "$T/other.log" <<'LOG'
error: builder for '/nix/store/cccccccccccccccccccccccccccccccc-photo-export-0.2.5.drv' failed with exit code 1
LOG
run "" - diagnose "$T/other.log" > /dev/null
check_rc 1 $? "diagnose leaves pi alone for an unrelated failure"
[ "$(jq '[.pins[] | select(.input=="pi")] | length' "$T/flake-pins.json")" -eq 0 ] \
    && ok "no pi pin" || bad "pi was reverted for an unrelated failure"

# ------------------------------------------- prebuilt-overlay pins (revert) --
# `nr --update` also bumps hand-pinned prebuilt packages (modules/overlays/*,
# and pkgs/* with an update.sh): their update.sh rewrites a version + SRI hash in
# a tracked file. Those are not flake inputs, so the pin registry cannot hold
# them back — diagnose restores the directory from git instead, which is the
# last committed pin. These cases drive that through a real (bare) git repo, so
# the revert path is the one production runs.

fgit() { # fgit <git args...> — the fixture repo, work tree = $T
    ( cd "$T" && git --git-dir="$T/git" --work-tree="$T" "$@" )
}

overlay_write() { # overlay_write <dir> <old|new> [extra nix line]
    local dir="$1" state="$2" extra="${3:-}" v h
    case "$state" in
        old) v=2.1.3; h=sha256-oldhash= ;;
        new) v=2.1.4; h=sha256-newhash= ;;
        *) bad "overlay_write: bad state $state"; return 1 ;;
    esac
    case "$dir" in
        modules/overlays/opencode)
            # cliVersion/cliHash, not version/hash: that is the real file, and the
            # pin-line pattern has to cover the camelCase form.
            printf '{\n  pname = "opencode";\n  cliVersion = "%s";\n  cliHash = "%s";\n  pname = "opencode-desktop";\n%s}\n' \
                "$v" "$h" "$extra" > "$T/$dir/default.nix"
            ;;
        modules/overlays/zen-browser)
            printf '{\n  pname = "zen-browser";\n  version = "%s";\n  hash = "%s";\n%s}\n' \
                "$v" "$h" "$extra" > "$T/$dir/default.nix"
            printf '{\n  "version": "%s",\n  "sha256": "%s"\n}\n' "$v" "$h" \
                > "$T/$dir/sources.json"
            ;;
        pkgs/pi)
            printf '{\n  pname = "pi";\n  version = "%s";\n  hash = "%s";\n}\n' "$v" "$h" \
                > "$T/$dir/default.nix"
            ;;
    esac
}

setup_overlays() { # setup + a dotfiles-shaped bare repo holding the prebuilt dirs
    setup
    rm -rf "$T/modules" "$T/pkgs" "$T/git"
    mkdir -p "$T/modules/overlays/opencode" "$T/modules/overlays/zen-browser" "$T/pkgs/pi"
    : > "$T/modules/overlays/opencode/update.sh"
    : > "$T/modules/overlays/zen-browser/update.sh"
    : > "$T/pkgs/pi/update.sh"
    overlay_write modules/overlays/opencode old
    overlay_write modules/overlays/zen-browser old
    overlay_write pkgs/pi old
    git init -q --bare "$T/git"
    fgit add -A modules/overlays pkgs \
        && fgit -c user.email=test@example.invalid -c user.name=test commit -q -m pristine
}

run_ov() { # run_ov <stub-list> <stub-input|-> <subcommand...> — against the fixture repo
    local list="$1" only="$2"
    shift 2
    [ "$only" = "-" ] && only=""
    env NR_PINS_STUB_LIST="$list" NR_PINS_STUB_INPUT="$only" \
        NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
        NR_PINS_GIT_DIR="$T/git" NR_PINS_WORK_TREE="$T" \
        NR_PINS_ATTR="darwinConfigurations.test.system" \
        NR_PINS_PROBE_STUB="$STUB" bash "$S" "$@"
}

fake_nix_show() { # a fake `nix` answering `derivation show` with $FAKE_PNAME
    # Production reads the real pname out of the .drv; the fallback heuristic
    # takes the LAST dash component, so a multi-word pname (opencode-desktop,
    # zen-browser) only matches through this path. No probe stub list, so the
    # nixpkgs logic stays out of the verdict.
    mkdir -p "$T/fakebin2"
    cat > "$T/fakebin2/nix" <<'FAKE'
#!/usr/bin/env bash
if [ "$1" = "derivation" ] && [ "$2" = "show" ]; then
    printf '{"%s":{"env":{"pname":"%s"}}}\n' "${3:-}" "${FAKE_PNAME:-}"
    exit 0
fi
exit 1
FAKE
    chmod +x "$T/fakebin2/nix"
}

run_ov_show() { # run_ov_show <pname> <subcommand...> — with the fake `derivation show`
    local pname="$1"
    shift
    env PATH="$T/fakebin2:$PATH" FAKE_PNAME="$pname" \
        NR_PINS_STUB_LIST="" NR_PINS_STUB_INPUT="" \
        NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
        NR_PINS_GIT_DIR="$T/git" NR_PINS_WORK_TREE="$T" \
        NR_PINS_ATTR="darwinConfigurations.test.system" \
        NR_PINS_PROBE_STUB="$STUB" bash "$S" "$@"
}

printf '\n== diagnose: a bumped prebuilt overlay is reverted to the last committed pin ==\n'
setup_overlays
overlay_write modules/overlays/opencode new
hex="$(printf 'a%.0s' $(seq 1 32))"
printf "error: builder for '/nix/store/%s-opencode-2.1.4.drv' failed with exit code 1\n" "$hex" > "$T/oc.log"
run_ov "" - diagnose "$T/oc.log" > "$T/ov.out" 2>&1
check_rc 3 $? "diagnose reports the revert"
grep -q 'cliVersion = "2.1.3"' "$T/modules/overlays/opencode/default.nix" \
    && ok "restored the committed pin" || bad "the bump was not reverted"
grep -q 'reverted .* to the last committed pin' "$T/ov.out" && ok "says what it reverted" \
    || bad "no revert message: $(tail -2 "$T/ov.out" | tr '\n' ' ')"
[ -z "$(fgit status --porcelain -- modules/overlays/opencode)" ] \
    && ok "the directory is clean again" || bad "still dirty after the revert"
[ "$(jq '.pins | length' "$T/flake-pins.json")" -eq 2 ] \
    && ok "the registry was left alone" || bad "the registry changed"

printf '\n== diagnose: a multi-word pname (opencode-desktop) also matches ==\n'
setup_overlays
fake_nix_show
overlay_write modules/overlays/opencode new
run_ov_show opencode-desktop diagnose "$T/oc.log" > "$T/ov2.out" 2>&1
check_rc 3 $? "reverted via the real pname"
grep -q 'cliVersion = "2.1.3"' "$T/modules/overlays/opencode/default.nix" \
    && ok "restored" || bad "not restored"

printf '\n== diagnose: every file of the overlay dir is reverted, not just default.nix ==\n'
setup_overlays
fake_nix_show
overlay_write modules/overlays/zen-browser new
printf "error: builder for '/nix/store/%s-zen-browser-2.1.4.drv' failed\n" "$hex" > "$T/zb.log"
run_ov_show zen-browser diagnose "$T/zb.log" > "$T/ov3.out" 2>&1
check_rc 3 $? "reverted"
grep -q 'version = "2.1.3"' "$T/modules/overlays/zen-browser/default.nix" \
    && ok "default.nix restored" || bad "default.nix not restored"
grep -q '"version": "2.1.3"' "$T/modules/overlays/zen-browser/sources.json" \
    && ok "sources.json restored too" || bad "sources.json left bumped"

printf '\n== diagnose: an UNMODIFIED overlay is not reverted ==\n'
setup_overlays
run_ov "" - diagnose "$T/oc.log" > "$T/ov4.out" 2>&1
check_rc 1 $? "declines (the failure is not this run's bump)"
grep -q 'nothing pinnable' "$T/ov4.out" && ok "says nothing was pinnable" \
    || bad "wrong verdict: $(tail -2 "$T/ov4.out" | tr '\n' ' ')"

printf '\n== diagnose: a hand edit next to the bump is never discarded ==\n'
setup_overlays
overlay_write modules/overlays/opencode new '  description = "hand edit";\n'
run_ov "" - diagnose "$T/oc.log" > "$T/ov5.out" 2>&1
check_rc 1 $? "declines to revert a non-pin change"
grep -q 'not a version/hash bump' "$T/ov5.out" && ok "says why" \
    || bad "no such message: $(tail -2 "$T/ov5.out" | tr '\n' ' ')"
grep -q 'hand edit' "$T/modules/overlays/opencode/default.nix" \
    && ok "the hand edit survived" || bad "the hand edit was discarded"

printf '\n== diagnose: a rev-pinned input directory is never reverted ==\n'
setup_overlays
overlay_write pkgs/pi new
printf "error: builder for '/nix/store/%s-pi-1.4.0.drv' failed\n" "$hex" > "$T/pi2.log"
run_ov "" - diagnose "$T/pi2.log" > "$T/ov6.out" 2>&1
grep -q 'version = "2.1.4"' "$T/pkgs/pi/default.nix" \
    && ok "left the input's directory alone" || bad "reverted a flake input's directory"

printf '\n== fail-closed: a revert that cannot run must not exonerate ==\n'
setup_overlays
overlay_write modules/overlays/opencode new
env NR_PINS_STUB_LIST="" NR_PINS_STUB_INPUT="" \
    NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
    NR_PINS_GIT_DIR="$T/no-such-repo" NR_PINS_WORK_TREE="$T" \
    NR_PINS_ATTR="darwinConfigurations.test.system" \
    NR_PINS_PROBE_STUB="$STUB" bash "$S" diagnose "$T/oc.log" > "$T/ov7.out" 2>&1
check_rc 1 $? "declines"
grep -q 'could not report its state' "$T/ov7.out" && ok "says git could not report the state" \
    || bad "no such message: $(tail -2 "$T/ov7.out" | tr '\n' ' ')"
grep -q 'nothing pinnable' "$T/ov7.out" && bad "exonerated despite the failed revert" \
    || ok "does not claim nothing was pinnable"
grep -q 'cliVersion = "2.1.4"' "$T/modules/overlays/opencode/default.nix" \
    && ok "left the working tree untouched" || bad "reverted without git"

printf '\n== fail-closed: a flake dir outside the git work tree cannot be reverted ==\n'
setup_overlays
overlay_write modules/overlays/opencode new
mkdir -p "$T/elsewhere"
env NR_PINS_STUB_LIST="" NR_PINS_STUB_INPUT="" \
    NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
    NR_PINS_GIT_DIR="$T/git" NR_PINS_WORK_TREE="$T/elsewhere" \
    NR_PINS_ATTR="darwinConfigurations.test.system" \
    NR_PINS_PROBE_STUB="$STUB" bash "$S" diagnose "$T/oc.log" > "$T/ov9.out" 2>&1
check_rc 1 $? "declines"
grep -q 'not inside the git work tree' "$T/ov9.out" && ok "says the flake dir is outside the work tree" \
    || bad "no such message: $(tail -2 "$T/ov9.out" | tr '\n' ' ')"
grep -q 'nothing pinnable' "$T/ov9.out" && bad "exonerated although it could not revert" \
    || ok "does not claim nothing was pinnable"

printf '\n== diagnose: a second pass after the revert converges (no revert loop) ==\n'
setup_overlays
overlay_write modules/overlays/opencode new
run_ov "" - diagnose "$T/oc.log" > /dev/null 2>&1
check_rc 3 $? "first pass reverts"
run_ov "" - diagnose "$T/oc.log" > "$T/ov8.out" 2>&1
check_rc 1 $? "second pass (rebuilt, still failing) declines instead of reverting again"
grep -q 'reverted' "$T/ov8.out" && bad "reverted twice" || ok "did not revert a second time"

# ------------------------------------------------ prebuilt-overlay verify.sh --
# `verify` runs after a SUCCESSFUL build: a release can build and still be broken
# at runtime. Each overlay may ship a verify.sh, called as
# `verify.sh <system> <pname> <out-path>` once per pname its default.nix
# declares, with the out path resolved from the new system's closure. A failure
# is undone with the same git revert `diagnose` uses.

hex_a="$(printf 'a%.0s' $(seq 1 32))"
hex_b="$(printf 'b%.0s' $(seq 1 32))"
hex_c="$(printf 'c%.0s' $(seq 1 32))"

closure_file() { # closure_file — the fixture's "closure of the built system"
    {
        printf '/nix/store/%s-opencode-2.1.4\n' "$hex_a"
        printf '/nix/store/%s-opencode-desktop-1.19.4\n' "$hex_b"
        printf '/nix/store/%s-zen-browser-1.2.3\n' "$hex_c"
        # Look-alikes that must NOT be mistaken for the package: no version, an
        # age secret, and a different package sharing the pname as a prefix.
        printf '/nix/store/%s-opencode-deepinfra.age\n' "$hex_a"
        printf '/nix/store/%s-osaurus-icon.icns\n' "$hex_c"
        printf '/nix/store/%s-set-osaurus-icon.applescript\n' "$hex_c"
        printf '/nix/store/%s-ghostty-config\n' "$hex_b"
    } > "$T/closure.txt"
}

add_overlay() { # add_overlay <dir> <pname> — an extra prebuilt dir in the fixture
    local dir="$1" pname="$2"
    mkdir -p "$T/$dir"
    printf '{\n  pname = "%s";\n  version = "1.0.0";\n  hash = "sha256-x";\n}\n' "$pname" \
        > "$T/$dir/default.nix"
    : > "$T/$dir/update.sh"
}

add_verify() { # add_verify <dir> <body> — install an executable verify.sh
    local dir="$1"
    shift
    {
        printf '#!/usr/bin/env bash\nset -euo pipefail\n'
        cat
    } > "$T/$dir/verify.sh"
    chmod +x "$T/$dir/verify.sh"
}

run_verify() { # run_verify <args...> — verify against the fixture closure
    env NR_PINS_CLOSURE_FILE="$T/closure.txt" \
        NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
        NR_PINS_GIT_DIR="$T/git" NR_PINS_WORK_TREE="$T" \
        bash "$S" verify "$@"
}

printf '\n== verify: passing hooks are reported, args are exact ==\n'
setup_overlays
closure_file
add_verify modules/overlays/opencode <<'SH'
printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$NR_PINS_TEST_ARGS"
SH
rm -f "$T/args.txt"
NR_PINS_TEST_ARGS="$T/args.txt" run_verify --all /run/current-system > "$T/v1.out" 2>&1
check_rc 0 $? "all hooks pass"
grep -q 'verified 2 package(s)' "$T/v1.out" && ok "counts the packages it verified" \
    || bad "wrong count: $(tail -2 "$T/v1.out" | tr '\n' ' ')"
# The hook is called once per pname, with that pname's own out path — never the
# other package's, and never a look-alike (age secret, icon, -config dir).
[ "$(sed -n '1p' "$T/args.txt")" = "/run/current-system|opencode|/nix/store/$hex_a-opencode-2.1.4" ] \
    && ok "first call: system, pname, opencode out path" \
    || bad "first call wrong: $(sed -n '1p' "$T/args.txt")"
[ "$(sed -n '2p' "$T/args.txt")" = "/run/current-system|opencode-desktop|/nix/store/$hex_b-opencode-desktop-1.19.4" ] \
    && ok "second call: opencode-desktop's own out path" \
    || bad "second call wrong: $(sed -n '2p' "$T/args.txt")"
[ "$(wc -l < "$T/args.txt" | tr -d ' ')" -eq 2 ] && ok "one call per pname" \
    || bad "unexpected call count: $(cat "$T/args.txt")"

printf '\n== verify: a platform-suffixed hook wins over the generic one ==\n'
setup_overlays
closure_file
os_name="$(uname -s | tr '[:upper:]' '[:lower:]')"
add_verify modules/overlays/zen-browser <<'SH'
echo "verify: the generic hook must not run" >&2
exit 1
SH
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/modules/overlays/zen-browser/verify-$os_name.sh"
chmod +x "$T/modules/overlays/zen-browser/verify-$os_name.sh"
run_verify --all /run/current-system > "$T/v0.out" 2>&1
check_rc 0 $? "the platform hook is used"
grep -q 'the generic hook must not run' "$T/v0.out" && bad "ran the generic hook instead" \
    || ok "the generic hook was skipped"

printf '\n== verify: a failing hook reverts the bump it belongs to ==\n'
setup_overlays
closure_file
overlay_write modules/overlays/zen-browser new
add_verify modules/overlays/zen-browser <<'SH'
echo "verify: zen is broken" >&2
exit 1
SH
run_verify --all /run/current-system > "$T/v2.out" 2>&1
check_rc 3 $? "verify reports the revert"
grep -q 'FAILED its smoke test' "$T/v2.out" && ok "says which package failed" \
    || bad "no failure message: $(tail -3 "$T/v2.out" | tr '\n' ' ')"
grep -q 'version = "2.1.3"' "$T/modules/overlays/zen-browser/default.nix" \
    && ok "reverted to the last committed pin" || bad "not reverted"
grep -q '"version": "2.1.3"' "$T/modules/overlays/zen-browser/sources.json" \
    && ok "sources.json reverted too" || bad "sources.json left bumped"
# --untracked-files=no: the fixture's verify.sh itself is untracked, and the
# revert is only expected to restore TRACKED files.
[ -z "$(fgit status --porcelain --untracked-files=no -- modules/overlays/zen-browser)" ] \
    && ok "the directory is clean again" || bad "still dirty"

printf '\n== verify: a failing hook on an UNMODIFIED dir is reported, not reverted ==\n'
setup_overlays
closure_file
add_verify modules/overlays/zen-browser <<'SH'
echo "verify: this committed pin is broken" >&2
exit 1
SH
run_verify --all /run/current-system > "$T/v3.out" 2>&1
check_rc 1 $? "declines to revert (nothing to undo)"
grep -q 'the failing pin is already committed' "$T/v3.out" && ok "says why it could not undo it" \
    || bad "no such message: $(tail -2 "$T/v3.out" | tr '\n' ' ')"
grep -q 'version = "2.1.3"' "$T/modules/overlays/zen-browser/default.nix" \
    && ok "left the working tree alone" || bad "modified an unmodified dir"

printf '\n== verify: without --all only the bumped dirs are tested ==\n'
setup_overlays
closure_file
overlay_write modules/overlays/zen-browser new
add_verify modules/overlays/opencode <<'SH'
echo "verify: should not have run" >&2
exit 1
SH
run_verify /run/current-system > "$T/v4.out" 2>&1
check_rc 0 $? "skips the untouched overlay"
grep -q 'should not have run' "$T/v4.out" && bad "ran an untouched overlay's hook" \
    || ok "did not run it"
grep -q 'verified 0 package(s)' "$T/v4.out" && ok "verified nothing" \
    || bad "unexpected: $(tail -2 "$T/v4.out" | tr '\n' ' ')"

printf '\n== fail-closed: a verify.sh that cannot run is never "verified" ==\n'
setup_overlays
closure_file
add_overlay modules/overlays/ghostty ghostty
add_verify modules/overlays/ghostty <<'SH'
exit 0
SH
chmod -x "$T/modules/overlays/ghostty/verify.sh"
run_verify --all /run/current-system > "$T/v5.out" 2>&1
check_rc 1 $? "refuses to report it as verified"
grep -q 'is not executable' "$T/v5.out" && ok "says the hook is not executable" \
    || bad "no such message: $(tail -2 "$T/v5.out" | tr '\n' ' ')"

printf '\n== verify: a package missing from the closure is skipped, not failed ==\n'
setup_overlays
closure_file
add_overlay modules/overlays/osaurus osaurus
add_verify modules/overlays/osaurus <<'SH'
echo "verify: must not be called" >&2
exit 1
SH
# osaurus has no pname-only entry in the fixture closure (only look-alikes).
run_verify --all /run/current-system > "$T/v6.out" 2>&1
check_rc 0 $? "nothing to verify is not a failure"
grep -q 'is not in the closure' "$T/v6.out" && ok "says the package is not in the closure" \
    || bad "no such message: $(tail -2 "$T/v6.out" | tr '\n' ' ')"

printf '\n== verify: an ambiguous package (two versions in the closure) is skipped ==\n'
setup_overlays
closure_file
printf '/nix/store/%s-zen-browser-1.2.4\n' "$hex_a" >> "$T/closure.txt"
add_verify modules/overlays/zen-browser <<'SH'
echo "verify: must not be called" >&2
exit 1
SH
run_verify --all /run/current-system > "$T/v7.out" 2>&1
check_rc 0 $? "does not guess which artifact to test"
grep -q 'ambiguous, not verifying' "$T/v7.out" && ok "says it is ambiguous" \
    || bad "no such message: $(tail -2 "$T/v7.out" | tr '\n' ' ')"

printf '\n== verify: a hook without a resolvable pname is refused ==\n'
setup_overlays
closure_file
add_verify modules/overlays/zen-browser <<'SH'
exit 0
SH
printf '{\n  version = "1.2.3";\n}\n' > "$T/modules/overlays/zen-browser/default.nix"
run_verify --all /run/current-system > "$T/v8.out" 2>&1
check_rc 1 $? "refuses a hook it cannot attribute"
grep -q 'has a verify hook but no pname' "$T/v8.out" && ok "says why" \
    || bad "no such message: $(tail -2 "$T/v8.out" | tr '\n' ' ')"

printf '\n== fail-closed: a revert that cannot run does not report success ==\n'
setup_overlays
closure_file
overlay_write modules/overlays/zen-browser new
add_verify modules/overlays/zen-browser <<'SH'
exit 1
SH
env NR_PINS_CLOSURE_FILE="$T/closure.txt" \
    NR_PINS_FLAKE_DIR="$T" NR_PINS_SNAPSHOT="$T/pins-snapshot.json" \
    NR_PINS_GIT_DIR="$T/no-such-repo" NR_PINS_WORK_TREE="$T" \
    bash "$S" verify --all /run/current-system > "$T/v9.out" 2>&1
check_rc 1 $? "declines"
grep -q 'could not report its state' "$T/v9.out" && ok "reports the failed revert" \
    || bad "no such message: $(tail -2 "$T/v9.out" | tr '\n' ' ')"
grep -q 'version = "2.1.4"' "$T/modules/overlays/zen-browser/default.nix" \
    && ok "left the working tree untouched" || bad "reverted without git"

printf '\n== summarized: %d passed, %d failed ==\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
