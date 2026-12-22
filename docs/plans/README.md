# Plans

Design documents for changes that are too large to hold in a commit message and
too expensive to re-derive. A plan states what will be built, the decisions
already settled (with the alternatives that were rejected and why), and the
order to build it in — so that a later session can resume without re-litigating
the design.

This is deliberately *not* the same as:

- **`docs/learnings/`** — facts about the world, learned by being surprised.
  A plan is a proposal; a learning is a finding.
- **`~/DECISIONS.md`** — the settled *why* behind a choice that is already in
  effect. A plan's decisions get lifted there once the plan is built.
- **`~/.local/share/agents/memory/inbox.md`** — agent conduct rules awaiting promotion.

## Conventions

- One file per plan: `docs/plans/YYYY-MM-DD-short-slug.md`.
- A header block with **Status** (`proposed` / `in progress` / `complete` /
  `abandoned`), the date it last moved, and which phases are done.
- Decisions get IDs (D1, D2, …) with the rejected alternative recorded next to
  each. A decision without its rejected alternative is not a decision, it is a
  preference.
- Phases are ordered so each one is independently useful and revertable, and
  each names the test that fails before it exists.
- Update the status line when a phase lands. A stale status is worse than no
  plan, because it makes the next reader trust the wrong parts.
- Supersede rather than delete. An abandoned plan is the record of why an
  approach was not worth it.

## Index

- [2026-12-05 — Wire tee: a byte-for-byte proxy](2026-12-05-wire-tee-proxy.md) —
  reopens one question from the 2026-10-25 plan: is the request the model sees
  different from what the harness store records? The mitmproxy reverse-mode tee
  is verified end to end (no added latency, exact cost parity); the diff against
  the store has not been run and decides whether anything gets built. Proposed.

- [2026-11-22 — A `Pi.app` with its own Dock icon](2026-11-22-pi-dock-app.md) —
  clone Ghostty.app into `Pi.app`, give it its own config via
  `LSEnvironment` + `XDG_CONFIG_HOME`, and sign the outer bundle only. The
  recipe is verified and the "damaged" trap is diagnosed; nothing is built.
  Proposed.
- [2026-10-26 — Doctor and the context budget](2026-10-26-doctor-and-budget.md) —
  `mem doctor`: six checks over the always-loaded budget, the skills layer, the
  learnings index and the archive; plus the 4,000-token target and the no-net-growth
  rule that enforces it. Complete (slices 1 and 2 built).
- [2026-10-25 — Agent memory pipeline](2026-10-25-agent-memory-pipeline.md) —
  ingest from the native harness stores, summaries, principles with evidence
  anchors, and the Osaurus Working Folder split. Phase 0 (a proxy) was built and
  then superseded once the stores turned out to hold the same data; phases 1, 3,
  3.5, 4 and 5 are complete. Complete, with phase 2 parked until the archive
  crosses 2 GB / 100k messages and phase 6 deferred until a promoted principle
  needs an A/B eval. **§5's "wire truth may be wanted later" is now being
  tested: see [2026-12-05](2026-12-05-wire-tee-proxy.md).**
