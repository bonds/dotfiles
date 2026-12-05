/**
 * Auto Compact — compress context at a stopping point, never mid-task.
 *
 * pi's built-in auto-compaction is threshold-only and fires as soon as the
 * projection crosses `contextWindow - reserveTokens`: after a tool batch,
 * before the next assistant response — i.e. mid-task. On the 1M DeepSeek model
 * the default reserve (16384) puts that at ~1.03M, so it is a last-resort net
 * rather than a maintenance step.
 *
 * `agent_settled` fires only once a run is *fully* settled — no retry, no
 * queued continuation, no pending compaction — which is exactly "finished, or
 * waiting on the user". That is the moment worth paying a summary call at.
 * OMP has no `agent_settled`; its terminal run-end event is `agent_end` (skip
 * `willContinue` / `awaitingAsyncWork`, which are not terminal settles).
 *
 * Mechanics: `ctx.compact()` reaches `session.compact()`, which aborts first;
 * harmless here because the session has already cleared its run-active flag.
 * It does not consult `compaction.enabled`, so the built-in threshold stays
 * untouched as the safety net and `/compact` still works.
 *
 * Silent on success — the footer's context figure is the signal. Threshold is
 * max(100k, fraction of the window), capped at 80% of it. pi uses 10%, so the
 * 1M models compact at 100k; OMP uses 25% (250k on the same window), matching
 * the requested earlier maintenance point. `COMPACT_WINDOW_FRACTION` overrides
 * either for a one-off run or a test. The floor exists because a threshold
 * below 100k pays for summaries of contexts that were never large; the cap
 * exists because a floor above the window would compact on *every* settle.
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

/** Floor: never compact below this many tokens. */
const MIN_THRESHOLD = 100_000;

/** pi: 10% of the window (100k on the 1M models). */
const PI_WINDOW_FRACTION = 0.1;

/** OMP: 25% of the window, the requested earlier maintenance point. */
const OMP_WINDOW_FRACTION = 0.25;

/** A threshold above this share of the window would fire on every settle. */
const MAX_WINDOW_SHARE = 0.8;

export default function (pi: ExtensionAPI) {
	// OMP exposes its schema builders on the API; pi does not.
	const api: unknown = pi;
	const isOmp = api !== null && typeof api === "object" && "zod" in api;

	const override = Number(process.env.COMPACT_WINDOW_FRACTION);
	const fraction =
		Number.isFinite(override) && override > 0
			? override
			: isOmp
				? OMP_WINDOW_FRACTION
				: PI_WINDOW_FRACTION;
	// Test/one-off override for the floor; production keeps the 100k guard.
	const floorOverride = Number(process.env.COMPACT_MIN_THRESHOLD);
	const minThreshold =
		Number.isFinite(floorOverride) && floorOverride > 0 ? floorOverride : MIN_THRESHOLD;

	const maybeCompact = (event: unknown, ctx: ExtensionContext) => {
		try {
			// Escape: the user is steering, not stopping. Don't spend a call.
			// OMP's terminal-settle flags are `willContinue`/`awaitingAsyncWork`
			// instead of pi's `aborted`.
			if (event && typeof event === "object") {
				if ("aborted" in event && event.aborted === true) return;
				if ("willContinue" in event && event.willContinue === true) return;
				if ("awaitingAsyncWork" in event && event.awaitingAsyncWork === true) return;
			}

			// A `-p` / json / rpc run exits right after this event, so compacting
			// there buys nothing and costs a summary request.
			if (ctx.mode !== "tui") return;

			// Belt and braces: the whole point is to never compact mid-task, so
			// let the host's idleness flag enforce it rather than trusting the event.
			if (!ctx.isIdle()) return;

			const usage = ctx.getContextUsage();
			// `tokens` is null between a compaction and the next response.
			if (!usage || usage.tokens === null) return;

			const threshold = Math.min(
				Math.max(minThreshold, usage.contextWindow * fraction),
				usage.contextWindow * MAX_WINDOW_SHARE,
			);
			if (usage.tokens < threshold) return;

			// Async behind the scenes; onError is required to keep a failed
			// summary from surfacing as an unhandled rejection.
			void ctx.compact({ onError: () => {} });
		} catch {
			// Never throw into the run.
		}
	};

	pi.on("agent_settled", maybeCompact);
	if (isOmp) pi.on("agent_end", maybeCompact);
}
