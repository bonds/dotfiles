// OMP-style composer predictions for OpenCode Desktop.
//
// After a turn completes cleanly — or after a completed compaction — the GUI
// asks this server plugin for the user's likely next message. The prediction
// runs through `ctx.session.generate`, which builds the request from the
// session's own agent, model, tools, system prompt and history and appends the
// prediction prompt as the next user message. With prompt-cache and
// agent-model also hooking `generate`, the request keeps the exact cached
// prefix and reasoning effort of the primary turn, like OMP's
// `runEphemeralTurn`. After compaction the compacted context is cold; the
// prediction pays that miss and warms the cache for the next real message.
//
// The request leaves generation options untouched so Deep Infra keys the same
// prompt cache as the primary turn (a 1024 maxTokens cap, like OMP's when it
// preserves the request, misses the cache here: 4224/8245 cached capped vs
// 7936/8051 uncapped). It is bounded by a 15-second deadline; a new prompt,
// execution, compaction, revert, move or delete aborts it; the GUI drops late
// answers.

import { Plugin } from "@opencode/plugin";
import { Rpc } from "@opencode/plugin/rpc";

const SENTINEL = "NO_PREDICTION";
const MAX_LENGTH = 200; // Desktop's ghost-text sanitizer caps at 200 chars.
const DEADLINE_MS = 15_000;
const PROMPT_TAG = "<composer-prediction>";

const PROMPT = [
  PROMPT_TAG,
  "Predict the user's next message in this conversation. Reply with that message only, exactly as the user would type it.",
  "- Write as the user: their voice, language, tone, and typical length, judged only from messages they typed themselves. Mirror how they phrase requests.",
  "- Follow up on the latest assistant reply: approve, redirect, ask for the next step, or report a result.",
  "- One line. No quotes, preamble, or markdown.",
  "- Keep it short; usually under 20 words.",
  '- The user is the person at the keyboard. Messages attributed to another agent, session, or tool are relayed, not theirs: `<irc>` blocks, and pasted notes headed with a sender (e.g. "Note from the build session: …", "From LEAD: …"). Never predict a relay or write in its sender\'s voice.',
  `- No confident guess: reply exactly ${SENTINEL}`,
  "</composer-prediction>",
].join("\n");

const WRAPPING_QUOTES = /^(?:"([^"]*)"|“([^“”]*)”|`([^`]*)`)$/;
const ANSI = /\x1b\[[0-9;?]*[ -/]*[@-~]/g;
const CONTROL = /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f-\u009f]/g;

export function parsePrediction(reply) {
  if (typeof reply !== "string") return undefined;
  let text = reply.replace(ANSI, "").replace(CONTROL, "").replace(/\s+/g, " ").trim();
  const quoted = WRAPPING_QUOTES.exec(text);
  if (quoted) text = (quoted[1] ?? quoted[2] ?? quoted[3] ?? "").trim();
  if (!text || text.includes(SENTINEL) || text.length > MAX_LENGTH) return undefined;
  return text;
}

const CONVERSATION_TYPES = new Set(["user", "assistant", "shell", "compaction", "synthetic"]);

function completedAssistant(message) {
  if (message.error !== undefined || message.time?.completed === undefined || message.finish === "error") return false;
  const content = Array.isArray(message.content) ? message.content : [];
  return content.some((part) => part?.type === "text" && typeof part.text === "string" && part.text.trim().length > 0);
}

function completedCompaction(message) {
  if (message.status !== "completed") return false;
  if (typeof message.summary === "string" && message.summary.trim().length > 0) return true;
  const native = message.native;
  return Boolean(native && typeof native === "object" && Array.isArray(native.messages) && native.messages.length > 0);
}

export function eligible(messages) {
  if (!Array.isArray(messages)) return false;
  let latest;
  for (let index = messages.length - 1; index >= 0; index--) {
    const message = messages[index];
    if (CONVERSATION_TYPES.has(message?.type)) {
      latest = message;
      break;
    }
  }
  if (!latest) return false;
  if (latest.type === "compaction") return completedCompaction(latest);
  if (latest.type !== "assistant") return false;
  if (!messages.some((message) => message?.type === "user")) return false;
  return completedAssistant(latest);
}

export const ComposerPrediction = Rpc.define({
  id: "composer-prediction",
  methods: {
    predict: {
      input: {
        type: "object",
        properties: { sessionID: { type: "string", minLength: 1 } },
        required: ["sessionID"],
        additionalProperties: false,
      },
      output: {
        type: "object",
        properties: { text: { type: "string" } },
        required: ["text"],
        additionalProperties: false,
      },
    },
  },
  events: {},
});

export default Plugin.define({
  id: "composer-prediction",
  async setup(ctx) {
    const lifetime = new AbortController();
    const inflight = new Map();
    const payload = (value) => value?.data ?? value;

    const abortSession = (sessionID) => {
      const controller = inflight.get(sessionID);
      if (!controller) return;
      inflight.delete(sessionID);
      controller.abort();
    };

    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({ signal: lifetime.signal })) {
          const sessionID = event?.data?.sessionID;
          if (!sessionID) continue;
          if (
            event.type === "session.execution.started" ||
            event.type === "session.compaction.started" ||
            event.type === "session.inbox.enqueued" ||
            event.type === "session.revert.staged" ||
            event.type === "session.revert.committed" ||
            event.type === "session.deleted" ||
            event.type === "session.moved"
          ) {
            abortSession(sessionID);
          }
        }
      } catch {
        // Subscription ends when the plugin unloads.
      }
    })();

    const registration = await ctx.rpc.register(ComposerPrediction, {
      predict: async (input, context) => {
        const sessionID = typeof input?.sessionID === "string" ? input.sessionID : "";
        if (!sessionID) return { text: "" };
        abortSession(sessionID);
        const controller = new AbortController();
        inflight.set(sessionID, controller);
        try {
          const session = payload(await ctx.session.get({ sessionID }, { signal: context.signal }));
          if (!session?.id || session.parentID || session.revert) return { text: "" };
          const messages = payload(await ctx.session.context({ sessionID }, { signal: context.signal })) ?? [];
          if (!eligible(messages)) return { text: "" };
          const signal = AbortSignal.any([
            context.signal,
            lifetime.signal,
            controller.signal,
            AbortSignal.timeout(DEADLINE_MS),
          ]);
          const result = await ctx.session.generate({ sessionID, prompt: PROMPT }, { signal });
          if (signal.aborted) return { text: "" };
          return { text: parsePrediction(result?.text) ?? "" };
        } catch {
          return { text: "" };
        } finally {
          if (inflight.get(sessionID) === controller) inflight.delete(sessionID);
        }
      },
    });

    return async () => {
      lifetime.abort();
      for (const controller of inflight.values()) controller.abort();
      inflight.clear();
      await registration?.dispose?.();
    };
  },
});
