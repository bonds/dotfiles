// Memory brief for OpenCode — put what this repository already knows into the
// prompt.
//
// Mirrors pi's extensions/memory-brief.ts: every session starts from zero
// unless something tells the model that the repo's learnings, the archive and
// the inbox backlog exist. One `mem brief --cwd <dir> --json` call per
// session, wrapped in <memory> and appended to the request's system parts.
// `mem brief` is local and deterministic (counts and titles off disk, no
// network, no archive scan), which is what makes it safe to run per session.
//
// Deliberately a per-session snapshot: the brief is computed once and injected
// unchanged on every request of that session. The system prompt is the cached
// prefix, so a brief that moved mid-session would re-bill the whole context as
// uncached input (measured 2026-12-19: one system-prompt flip at 158k context
// cost $0.0157; failure-hint hit the same trap). The snapshot is persisted in
// plugin storage by session ID so a plugin or location reload reuses the same
// brief instead of re-running `mem brief` and re-billing the context.
//
// Registered on both `context` (agent loop) and `compaction` (checkpoint
// summaries): each kind of request has its own hook, and a compaction request
// whose system prompt lacked this part was billed almost entirely uncached
// (measured 2026-12-20: 104k uncached of 110k). Any plugin that adds to the
// system prompt must hook both or normal requests and compaction diverge at
// the end of the system prompt.
//
// A failed lookup (missing `mem`, timeout) is cached too: one spawn per
// session, never one per request, and nothing breaks the turn.

import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";

const MEM = process.env.MEM_BIN ?? join(homedir(), "bin", "mem");
const TIMEOUT_MS = 2500;
// The server is long-lived; bound the per-session snapshot map.
const MAX_SESSIONS = 500;

function runBrief(cwd) {
  return new Promise((resolve) => {
    try {
      execFile(
        MEM,
        ["brief", "--cwd", cwd, "--json"],
        { timeout: TIMEOUT_MS, maxBuffer: 1024 * 1024 },
        (error, stdout) => {
          if (error) return resolve(undefined);
          try {
            const data = JSON.parse(String(stdout));
            const text = typeof data?.text === "string" ? data.text.trim() : "";
            resolve(text ? `<memory>\n${text}\n</memory>` : undefined);
          } catch {
            resolve(undefined);
          }
        },
      );
    } catch {
      resolve(undefined);
    }
  });
}

export default {
  id: "memory-brief",

  async setup(ctx) {
    const here = ctx?.location?.directory;
    const payload = (value) => value?.data ?? value;
    const store = ctx?.storage;
    const keyFor = (sessionID) => `brief/${sessionID}`;
    // sessionID -> promise for that session's wrapped brief (or undefined).
    const briefs = new Map();

    const stored = async (sessionID) => {
      try {
        const value = await store?.get(keyFor(sessionID));
        if (typeof value === "string") return { body: value };
        if (value && typeof value === "object" && "body" in value) {
          return { body: typeof value.body === "string" && value.body ? value.body : undefined };
        }
      } catch {
        // Storage is an optimization; fall back to computing the brief.
      }
      return undefined;
    };

    const briefFor = (sessionID) => {
      const key = String(sessionID || "");
      if (!key) return Promise.resolve(undefined);
      const cached = briefs.get(key);
      if (cached) return cached;
      const pending = (async () => {
        const saved = await stored(key);
        if (saved) return saved.body;
        let cwd = here;
        try {
          const session = payload(await ctx.session.get({ sessionID: key }));
          if (session?.location?.directory) cwd = session.location.directory;
        } catch {
          // Fall back to the plugin location's directory.
        }
        const body = await runBrief(cwd || process.cwd());
        try {
          await store?.set(keyFor(key), { body: body ?? null });
        } catch {
          // A failed write only loses reload persistence.
        }
        return body;
      })();
      briefs.set(key, pending);
      if (briefs.size > MAX_SESSIONS) briefs.delete(briefs.keys().next().value);
      return pending;
    };

    const inject = async (event) => {
      const body = await briefFor(event?.sessionID);
      if (!body || !Array.isArray(event?.system)) return;
      // Defensive: if the host ever reuses a system array across calls, do
      // not accumulate copies of the same snapshot.
      if (
        event.system.some(
          (part) =>
            part?.type === "text" &&
            typeof part.text === "string" &&
            part.text.startsWith("<memory>\n"),
        )
      ) {
        return;
      }
      event.system.push({ type: "text", text: body });
    };

    const hooks = [];
    for (const name of ["context", "compaction"]) {
      try {
        hooks.push(await ctx.session.hook(name, inject));
      } catch {
        // Without the hook that kind of request is left alone.
      }
    }

    return async () => {
      for (const hook of hooks) await hook?.dispose?.();
    };
  },
};
