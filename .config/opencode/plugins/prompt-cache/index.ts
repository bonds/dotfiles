// Prompt cache stability for OpenCode — keep the cached system prefix identical
// across agent switches and midnight.
//
// OpenCode builds the system prompt as `[harness prompt][instructions part]`,
// and records each instruction source in
// `part.metadata.experimental.instructions` as `{ key, text }`. Two sources
// move on their own and invalidate everything after them:
//
//   - `core/agent`: an agent's selected instructions live in the system
//     prompt (plan has one; build has none). A switch plan <-> build then
//     changes the system prefix and re-bills the whole conversation as
//     uncached input (measured 2026-12-20: 48.7k uncached on one switch; 409k
//     in a long session). Note the instruction state can be sticky across a
//     switch (a build request still carries plan's `core/agent` entry in the
//     system part), so this hook keys off the current agent's configured
//     `instructions.selected`, not the entry's presence: it always removes
//     `core/agent` from the system part and appends the selected instruction
//     for the current agent as a transient trailing user message (same
//     pattern as failure-hint). OpenCode already appends its own "You are in
//     Plan mode" notice to history on a build -> plan switch; the tail check
//     skips the transient copy when that notice is present.
//   - `core/date`: flips at midnight, changing the system prefix for every
//     later request in the session. Pin the first text seen for a session
//     (persisted in plugin storage so a reload keeps the same date).
//
// Registered on `context` (agent loop), `compaction` (checkpoint summaries),
// and `generate` (transient requests such as composer predictions) so all
// three share the same cached prefix — a request with a different system
// prompt re-bills the transcript uncached.
//
// Note: Deep Infra keys its prompt cache by `reasoning_effort` (verified
// 2026-12-20: same prompt at high -> low re-billed fully, high -> high and
// low -> low hit). No prompt-prefix change can make a switch cache-neutral if
// the two agents use different variants; align the agents' variants if that
// cost matters more than their different efforts.
//
// The system part is the joined instruction texts (`\n` between entries), so
// removing an entry rebuilds the text from the remaining list.

const MAX_SESSIONS = 500;

function messageText(message) {
  if (!message) return "";
  if (typeof message === "string") return message;
  if (typeof message.content === "string") return message.content;
  if (Array.isArray(message.content)) {
    return message.content
      .map((block) =>
        typeof block === "string"
          ? block
          : typeof block?.text === "string"
            ? block.text
            : "",
      )
      .join("\n");
  }
  if (typeof message.text === "string") return message.text;
  return "";
}

function tailHasText(messages, text) {
  if (!Array.isArray(messages) || !text) return false;
  // The notice lands near the tail on a switch; scan a bounded window and
  // skip huge tool results (the instruction is small).
  const start = Math.max(0, messages.length - 40);
  for (let i = start; i < messages.length; i++) {
    const body = messageText(messages[i]);
    if (body && body.length < 20_000 && body.includes(text)) return true;
  }
  return false;
}

export default {
  id: "prompt-cache",

  async setup(ctx) {
    const controller = new AbortController();
    const store = ctx?.storage;
    const payload = (value) => value?.data ?? value;

    // agentID -> its selected instruction text (if any). Source of truth for
    // whether a `core/agent` entry is active for the request being built.
    const selected = new Map();
    const loadAgents = async () => {
      try {
        const list = payload(await ctx.agent.list()) ?? [];
        selected.clear();
        for (const agent of list) {
          const text =
            typeof agent?.instructions === "string"
              ? agent.instructions
              : agent?.instructions?.selected;
          if (agent?.id && typeof text === "string" && text.trim()) {
            selected.set(agent.id, text);
          }
        }
      } catch {
        // Keep the previous map; an empty map is refreshed on demand below.
      }
    };
    await loadAgents();

    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({
          types: ["agent.updated"],
          signal: controller.signal,
        })) {
          if (event.type === "agent.updated") await loadAgents();
        }
      } catch {
        // Subscription ends when the plugin unloads.
      }
    })();

    // sessionID -> promise for the pinned core/date text.
    const dates = new Map();

    const pinnedDate = (sessionID, current) => {
      const key = String(sessionID || "");
      if (!key || !current) return Promise.resolve(current);
      const cached = dates.get(key);
      if (cached) return cached;
      const pending = (async () => {
        try {
          const saved = await store?.get(`date/${key}`);
          if (typeof saved === "string" && saved) return saved;
        } catch {
          // Fall through and pin what we see now.
        }
        try {
          await store?.set(`date/${key}`, current);
        } catch {
          // A failed write only loses reload persistence.
        }
        return current;
      })();
      dates.set(key, pending);
      if (dates.size > MAX_SESSIONS) dates.delete(dates.keys().next().value);
      return pending;
    };

    const stabilize = async (event) => {
      const system = event?.system;
      if (!Array.isArray(system)) return;
      const part = system.find((candidate) =>
        Array.isArray(candidate?.metadata?.experimental?.instructions),
      );
      if (!part) return;
      if (selected.size === 0) await loadAgents();
      const original = part.metadata.experimental.instructions;
      const entries = original.map((entry) =>
        entry && typeof entry === "object" ? { ...entry } : entry,
      );

      let changed = false;

      const date = entries.find((entry) => entry?.key === "core/date");
      if (date && typeof date.text === "string") {
        const pinned = await pinnedDate(event.sessionID, date.text);
        if (typeof pinned === "string" && pinned !== date.text) {
          date.text = pinned;
          changed = true;
        }
      }

      const remaining = entries.filter((entry) => entry?.key !== "core/agent");
      if (remaining.length !== entries.length) changed = true;

      if (changed) {
        part.text = remaining
          .map((entry) => (typeof entry?.text === "string" ? entry.text : ""))
          .join("\n");
        try {
          part.metadata = {
            ...part.metadata,
            experimental: {
              ...part.metadata.experimental,
              instructions: remaining,
            },
          };
        } catch {
          // The metadata list is a read-only copy on some hosts; the text is
          // what the model receives.
        }
      }

      const active = selected.get(event.agent);
      const text = typeof active === "string" ? active.trim() : "";
      if (!text || !Array.isArray(event.messages)) return;
      if (tailHasText(event.messages, text)) return;
      event.messages.push({
        role: "user",
        content: [{ type: "text", text }],
      });
    };

    const hooks = [];
    for (const name of ["context", "compaction", "generate"]) {
      try {
        hooks.push(await ctx.session.hook(name, stabilize));
      } catch {
        // Without the hook that kind of request is left alone.
      }
    }

    return async () => {
      controller.abort();
      for (const hook of hooks) await hook?.dispose?.();
    };
  },
};
