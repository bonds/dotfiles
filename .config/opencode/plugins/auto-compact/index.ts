// Auto Compact for OpenCode — mirror pi's auto-compact.ts: compress context at
// a stopping point, never mid-task, once the context reaches
// max(100k, 10% of the window). OpenCode's built-in compaction only fires at
// 85% of the window (891k on the 1M model), so a long session otherwise
// carries 180-325k context per step and pays for it on every request
// (measured 2026-12-19: OpenCode $0.00139/step vs pi $0.00072/step, avg
// context 174k vs 127k; the Dec-16 pi session that ran with auto-compact
// disabled averaged 348k and $0.00144/step, i.e. looked like OpenCode).
//
// Trigger: `session.execution.succeeded` — the run has fully settled. Failed
// and interrupted runs are skipped, like pi's `aborted` guard. OpenCode's own
// automatic compaction stays untouched as the last-resort net; set
// `compaction.background: false` in opencode.jsonc so summaries are never
// written speculatively.

const MIN_THRESHOLD = 100_000;
const WINDOW_FRACTION = 0.1;
const MAX_WINDOW_SHARE = 0.8;

export default {
  id: "auto-compact",

  async setup(ctx) {
    const controller = new AbortController();
    const here = ctx?.location?.directory;
    const inFlight = new Set();

    const payload = (value) => value?.data ?? value;

    // Same env overrides as pi's extension, for one-off runs and tests.
    const fraction = (() => {
      const value = Number(process.env.COMPACT_WINDOW_FRACTION);
      return Number.isFinite(value) && value > 0 ? value : WINDOW_FRACTION;
    })();
    const floor = (() => {
      const value = Number(process.env.COMPACT_MIN_THRESHOLD);
      return Number.isFinite(value) && value > 0 ? value : MIN_THRESHOLD;
    })();

    const contextUsage = async (sessionID) => {
      // `ctx.session.context` gives the stored context messages. The last
      // assistant message's token usage is what the next request carries
      // (input + cache.read + cache.write = the prompt; add output + reasoning
      // because the assistant turn itself is replayed), and its model's
      // `limit.context` is the window.
      try {
        const messages = payload(await ctx.session.context({ sessionID })) ?? [];
        for (let i = messages.length - 1; i >= 0; i--) {
          const message = messages[i];
          if (message?.type !== "assistant" || !message.tokens) continue;
          const tokens = message.tokens;
          const measured =
            (tokens.input ?? 0) +
            (tokens.cache?.read ?? 0) +
            (tokens.cache?.write ?? 0) +
            (tokens.output ?? 0) +
            (tokens.reasoning ?? 0);
          let limit;
          try {
            const models = payload(await ctx.model.list()) ?? [];
            const info = models.find(
              (model) =>
                model.providerID === message.model?.providerID &&
                model.id === message.model?.id,
            );
            limit = info?.limit?.context;
          } catch {
            // Without a window we cannot choose a safe threshold.
          }
          return limit ? { measured, limit } : undefined;
        }
      } catch {
        // A failed read must never break a session.
      }
      return undefined;
    };

    const maybeCompact = async (sessionID) => {
      if (!sessionID || inFlight.has(sessionID)) return;
      // One event reaches every loaded location's instance; only the owner acts.
      if (here) {
        try {
          const session = payload(await ctx.session.get({ sessionID }));
          if (!session?.id) return;
          if (session.location?.directory && session.location.directory !== here) return;
        } catch {
          return;
        }
      }
      inFlight.add(sessionID);
      try {
        const usage = await contextUsage(sessionID);
        if (!usage) return;
        const threshold = Math.min(
          Math.max(floor, usage.limit * fraction),
          usage.limit * MAX_WINDOW_SHARE,
        );
        if (usage.measured < threshold) return;
        await ctx.session.compact({ sessionID });
      } catch {
        // Never break a session.
      } finally {
        inFlight.delete(sessionID);
      }
    };

    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({ signal: controller.signal })) {
          if (event.type !== "session.execution.succeeded") continue;
          if (event.location?.directory && here && event.location.directory !== here) continue;
          const sessionID = event.data?.sessionID;
          if (sessionID) void maybeCompact(sessionID);
        }
      } catch {
        // Subscription ends when the plugin unloads.
      }
    })();

    return () => controller.abort();
  },
};
