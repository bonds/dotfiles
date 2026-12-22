# Wire tee: a byte-for-byte proxy in front of the provider

**Status:** parked (2026-12-22) — not being pursued. Do not resume or raise
this again unless Scott explicitly asks to resurrect it. Spike verified
2026-12-05; the deciding test was never run and nothing is packaged.

## Why this exists at all

The 2026-10-25 plan settled *no proxy* (D2 there): all four harnesses already
record the system prompt, tool schemas, sampling parameters, tokens and cost, so
capture became **ingest**. That argument still holds for the memory store, and
this plan does not overturn it.

It reopens exactly one narrow question:

> **Is the bytes-on-the-wire different from the bytes-in-the-store?**

pi's extensions rewrite the request before it leaves the process — the memory
brief, plan mode, tidy-tools all mutate the system prompt and the tool list —
and the store is written by pi's session layer, at a different point in that
pipeline. If the store holds the post-extension body, the proxy is worth nothing
and this plan dies at phase 0, cheaply. If it does not, the tee is the only way
to answer "what did the model actually see", which is the question every
recall-quality measurement depends on.

That is the whole justification. It buys plumbing, not memory quality: none of
the four known weaknesses (unregulated growth, missing semantic revision,
capacity-driven forgetting, read-only retrieval) is improved by a proxy.

## Verified on this machine, 2026-12-05 (do not re-derive)

Setup: `mitmproxy` 12.3.1 from nixpkgs, reverse mode, tee-only addon
(`mitm-tee.py` in this directory).

```sh
mitmdump --mode reverse:https://api.deepinfra.com@8790 \
         -s mitm-tee.py --set confdir=/tmp/wire/conf -q
```

| Claim | Evidence |
|---|---|
| Streaming is preserved | proxied `ttfb=0.318s total=0.579s` vs direct `0.372s / 0.661s` — no added latency |
| The full request is captured | 67,554-char system prompt containing the `<memory>` brief, all messages, 8 tool schemas |
| The full response is captured | SSE reassembled to text, plus the `usage` object |
| Cost survives the hop, exactly | `usage.estimated_cost = 7.393904e-05` on the wire record **and** in pi's own report; `cost.totalFromProvider: true` |
| pi honours `models.json` `baseUrl` | verified with all extensions loaded — the earlier "extensions bypass it" reading was wrong (see trap 3) |

Two traps, both now in `docs/learnings/`:

1. **mitmproxy 12 has no `done` hook.** A tee that accumulates SSE and writes on
   `done` writes *nothing*, silently, with no error in the log.
   `docs/learnings/2026-12-05-mitmproxy-stream-tee-needs-terminator.md`.
2. **Buffering is not the fallback.** Leaving `stream` unset logs correctly but
   moves TTFB to the end of the response (`ttfb 0.521 == total 0.521`), which
   would freeze the TUI on any long answer.
3. **pi exits 0 on a connection failure** (`stopReason: error` in the JSONL), so
   `rc=0` is not evidence a model call succeeded. Two runs in the spike looked
   like successes for this reason.
4. **The first redactor leaked.** All five patterns captured the whole token and
   re-emitted it before the `«redacted»` label, so the log read
   `Bearer sk-abc…«redacted»` with the key intact. Fixed to capture the prefix
   only, verified against six cases.
   `docs/learnings/2026-12-05-redaction-regex-capture-prefix-not-token.md`.
   No secret reached a log during the spike — the addon never logs headers, and
   the request body carries no key — but the scrubber would have leaked one the
   moment a harness put a token in a message.

## Decisions

| # | Decision | Rejected alternative |
|---|---|---|
| D1 | **Reverse mode**, one upstream baked into the command | Explicit proxy mode — the same proxy then serves every harness with no per-harness config, but needs a CA cert trusted by each runtime. Revisit only if more than two harnesses move. |
| D2 | **mitmproxy + a small addon**, not the archived Bun proxy in this directory | Extending `proxy.ts` — it would need its own SSE tee (the exact thing trap 1 is about) plus TLS termination for the `https` upstream. mitmproxy already has both, maintained. |
| D3 | **Tee only. Never transform a body.** | Any rewriting proxy — a proxy that makes its own calls hides its spend from the harness's usage stream (the billion-context defect, `pkgs/pi/decisions.md`). |
| D4 | **JSONL out**, one record per request | mitmproxy's `-w flows.mitm` — complete by construction, but needs a second converter pass and is not greppable. Keep it as a debug fallback, not the primary. |
| D5 | **Port 8790** | 8787, which the archived proxy defaults to. |
| D6 | **Osaurus is never a client** | Pointing it at the tee — its `activity.sqlite` already holds wire bodies behind a hash chain (prior plan D11). |
| D7 | **No automatic fallback to the direct endpoint.** A dead proxy must fail loudly. | Silent reroute — hides outages and loses capture without anyone noticing. |
| D8 | **Session identity is deferred to phase 1**, and the cheap answer is one port per harness. | Inferring sessions from conversation-prefix growth — works, but it is inference on data that a port makes exact. |

## Phase 0 — the deciding test (~20 minutes, do this first)

If this fails, the plan is abandoned and nothing below matters.

1. Start the tee on `:8790`, point an isolated pi config dir at it
   (`PI_CODING_AGENT_DIR=/tmp/pi-spike`), run one turn.
2. Take the `req.messages` from the wire record for that turn.
3. Find the same session in `~/.pi/agent/sessions/` and pull its system prompt
   and tool list.
4. Diff them: system prompt text, tool schema list, and the message array.
5. **Identical → abandon this plan.** Record the diff command and the result
   here, and point the 2026-10-25 plan at it as confirming evidence.
   **Different → the delta is the deliverable.** Write it down before building
   anything: if the delta is only the memory brief, ask whether the store can be
   taught to record it instead of running a service.

The isolated config dir used in the spike, still valid:

```
/tmp/pi-spike       all extensions, baseUrl -> :8790
/tmp/pi-spike-b     no extensions   (control)
/tmp/pi-spike-c     extensions minus model-prices.ts
```

They are in `/tmp` and will not survive a reboot. Recreating one is four
symlinks plus a `models.json` copy — see the spike log in the session history.

## Phase 1 — land it (only if phase 0 shows a delta)

1. **Package**: nix module + launchd agent under `modules/`, the addon installed
   from `pkgs/agent-proxy/mitm-tee.py`. Development stays outside nix until the
   phase-0 test passes, or every iteration costs a rebuild.
2. **Point pi at it**: `providers.deepinfra.baseUrl` →
   `http://127.0.0.1:8790/v1/openai`, and keep a `deepinfra-direct` provider
   entry as the one-line switch for when the tee is down.
3. **Redact at write time**, reusing the archive's existing redactor
   (`~/.local/share/agents/raw`) rather than a second pattern list. The addon's
   own `scrub()` is correct as of 2026-12-05 (prefix-capture, six cases) but it
   is the third copy of the pattern list in this repo — collapse them.
4. **Session identity**: one port per harness, so the port is the harness and
   the harness's own store supplies the session key by timestamp.
5. **Supervision**: `launchd` `KeepAlive`. A tee that dies mid-session takes the
   harness with it — that is the accepted cost of D7, and it must be written in
   the module's comment so nobody "fixes" it into a silent reroute.
6. **Disk growth must be measured before a week of use**: every request carries
   the whole conversation, so a 40-turn session writes the history 40 times.
   `MAX_BODY` (4 MB) currently caps only the non-JSON fallback path — a parsed
   JSON body is dumped whole, so the cap is not yet a real limit. Fix it before
   measuring, then decide whether to store the first occurrence of each message
   and deltas after it (the prior plan's D3, applied to the wire log).

## Phase 2 — the other harnesses, one at a time

Only after pi's log has been diffed against pi's store for a week and found to
be a superset.

- **opencode** and **hermes** are worth it for one reason: both *predict* cost
  from a discount catalogue (`deepinfra-billed-cost.ts`, hermes' provider
  plugin). A tee sees `usage.estimated_cost`, which is provider truth. pi does
  not need this — it already reports `totalFromProvider: true`.
- Keep the old ingesters running until `mem recall`'s eval holds 18/22 top-1
  (`pkgs/pi/evals/recall.sh`).

## Open questions

- **Does the store already hold the post-extension body?** That is phase 0, and
  it decides everything.
- **Is `store: true` in the request body a server-side conversation the tee
  cannot see?** pi sends it; if Deep Infra retains state, the message array on
  the wire may not be the whole context. Check before trusting the log as
  complete.
- **Does the tee survive a 200k-token context** without stalling, at the 4 MB
  cap and beyond?
- **Where do non-wire events go** — compaction, permission decisions, plan-mode
  transitions? They exist only in the harness store, so the wire log can never
  be the sole source. That constrains how far "one proxy for all harnesses" can
  go, and is the strongest argument for keeping ingest as the system of record.

## Relations

- Supersedes nothing; reopens one question from
  `2026-10-25-agent-memory-pipeline.md` §5, which predicted "wire truth may be
  wanted later".
- Findings: `docs/learnings/2026-12-05-mitmproxy-stream-tee-needs-terminator.md`.
- Rejected-proxy reasoning that still stands: `pkgs/pi/decisions.md`.
- Cost model the tee makes measurable: the `harness-cost-accounting` skill.
