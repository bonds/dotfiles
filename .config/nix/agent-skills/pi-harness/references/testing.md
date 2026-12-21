# Testing without a rebuild

From `~`, point pi at the repo copies directly:

```fish
pi -e .config/nix/pkgs/pi/extensions/protected-paths.ts \
   --skill .config/nix/agent-skills \
   --prompt-template .config/nix/pkgs/pi/prompts
```

Or point it at a scratch tree with `XDG_CONFIG_HOME=/tmp/pi-scratch`: the `pi`
wrapper re-exports `PI_CODING_AGENT_DIR="$XDG_CONFIG_HOME/pi"`, so a bare
`env PI_CODING_AGENT_DIR=… pi` is silently ignored (set `XDG_DATA_HOME` too for
sessions, or exec the store's `bin/pi` directly). A failed model call does not
fail the process — `pi` exits 0 after `stopReason:"error"` — so gate on the
JSONL, not rc (`docs/learnings/2026-12-05-pi-exits-zero-on-model-error.md`).
`nh darwin build .` from `.config/nix` shows the `hm_*` files a rebuild would
install.

`nr` never typechecks an extension — a syntax or type error only surfaces when
pi loads it. Nor does anything test one: `bun pkgs/pi/extensions/tests/
extensions-test.ts` drives the memory extensions through a fake `pi` (handlers
in, results out) and covers the decisions that fail silently — a nudge for a
retry that did not fix anything, a recall that fires on an ordinary prompt. `tsc` can, if it is pointed at pi's own bundled types, which are
not on any default search path:

```fish
set -l pi (dirname (readlink -f (command -v pi)))/../lib/pi/node_modules
printf '{"compilerOptions":{"noEmit":true,"strict":true,"target":"ES2022","module":"ESNext","moduleResolution":"bundler","skipLibCheck":true,"typeRoots":["%s/@types"],"baseUrl":".","paths":{"@earendil-works/*":["%s/@earendil-works/*"],"typebox":["%s/typebox"]}},"include":["%s/*.ts"]}' $pi $pi $pi (pwd) > /tmp/tsconfig.ext.json
tsc -p /tmp/tsconfig.ext.json
```

Run it from `pkgs/pi/extensions/`. The store puts `pi` in `bin/` and its
dependencies in `lib/pi/node_modules`, so the path needs that `../lib/pi` hop.
`--typeRoots` alone is not enough either: the `paths` mapping is what resolves
`@earendil-works/pi-coding-agent`, and without it every import is an error.

None of that proves a hook or hint *fires*: type-checking and a fake-`pi` test
show the handler is correct, not that the harness emits the event in a real
turn. Before calling a harness feature deployed, drive one live session and
observe the hint/event itself.
