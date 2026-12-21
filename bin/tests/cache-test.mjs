#!/usr/bin/env bun
// cache-test — prompt-cache and memory-brief plugins
// (`.config/opencode/plugins/{prompt-cache,memory-brief}/index.ts`).
//
// prompt-cache: move plan instructions out of the cached system prefix onto a
// transient tail message, pin core/date per session across reloads.
// memory-brief: inject the same <memory> snapshot on context AND compaction,
// persist it per session, cache failures.
//
//   bun ~/bin/tests/cache-test.mjs

import { mkdtempSync, writeFileSync, chmodSync, readFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = process.env.DOTFILES_ROOT ?? resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const PLUGINS = process.env.OPENCODE_PLUGINS ?? `${ROOT}/.config/opencode/plugins`;

let pass = 0;
let fail = 0;
const ok = (label, extra = "") => {
  pass += 1;
  console.log(`  PASS  ${label}${extra ? ` (${extra})` : ""}`);
};
const bad = (label, extra = "") => {
  fail += 1;
  console.log(`  FAIL  ${label}${extra ? ` (${extra})` : ""}`);
};
const check = (label, condition, detail = "") => (condition ? ok(label) : bad(label, detail));

function mockCtx(location = "/tmp/project") {
  const hooks = {};
  const storage = new Map();
  const ctx = {
    location: { directory: location },
    session: {
      hook: async (name, fn) => {
        hooks[name] = fn;
        return { dispose: async () => {} };
      },
      get: async ({ sessionID }) => ({ id: sessionID, location: { directory: location } }),
    },
    agent: {
      list: async () => [
        { id: "plan", instructions: { selected: PLAN, unselected: "no longer" } },
        { id: "build", instructions: null },
      ],
    },
    event: {
      subscribe: async function* () {},
    },
    storage: {
      get: async (key) => storage.get(key),
      set: async (key, value) => storage.set(key, value),
      remove: async (key) => storage.delete(key),
    },
  };
  return { ctx, hooks, storage };
}

const PLAN =
  "You are in Plan mode. Discuss the plan with the user directly in the conversation. Do not create or update plan files.";
const ENV = "Here is some useful information about the environment you are running in:\nplatform: darwin";
const BASE = "Base harness prompt";

function systemEvent({ date = "Today's date: Sun Dec 20 2026", agentText = undefined } = {}) {
  const instructions = [
    { key: "core/date", text: date },
    { key: "core/environment", text: ENV },
  ];
  if (agentText) instructions.push({ key: "core/agent", text: agentText });
  instructions.push({ key: "core/instructions", text: "Project instructions" });
  return {
    sessionID: "ses_test",
    agent: agentText ? "plan" : "build",
    system: [
      { type: "text", text: BASE },
      {
        type: "text",
        text: instructions.map((i) => i.text).join("\n"),
        metadata: { experimental: { instructions: instructions.map((i) => ({ ...i })) } },
      },
    ],
    messages: [{ role: "user", content: [{ type: "text", text: "hi" }] }],
    options: {},
  };
}

// ---------------------------------------------------------------- prompt-cache
console.log("prompt-cache");
if (!existsSync(`${PLUGINS}/prompt-cache/index.ts`)) {
  bad("plugin exists");
} else {
  const { default: plugin } = await import(pathToFileURL(`${PLUGINS}/prompt-cache/index.ts`).href);
  const { ctx, hooks, storage } = mockCtx();
  await plugin.setup(ctx);

  check("registers context and compaction hooks", Boolean(hooks.context && hooks.compaction));

  const planEvent = systemEvent({ agentText: PLAN });
  await hooks.context(planEvent);
  const part = planEvent.system[1];
  const entries = part.metadata.experimental.instructions;
  check(
    "plan instruction removed from system text",
    !part.text.includes("You are in Plan mode") && part.text === [entries[0].text, entries[1].text, entries[2].text].join("\n"),
  );
  check("core/agent removed from metadata list", !entries.some((e) => e.key === "core/agent"));
  const tail = planEvent.messages.at(-1);
  const tailText = tail?.content?.[0]?.text;
  check("plan instruction appended as trailing user message", tailText === PLAN);

  // build request has no core/agent and the same remaining instructions.
  const buildEvent = systemEvent();
  await hooks.context(buildEvent);
  check("build system text identical to normalized plan text", buildEvent.system[1].text === part.text);
  check("build request gets no trailing plan message", buildEvent.messages.length === 1);

  // OpenCode's instruction state can be sticky across a switch: a build
  // request may still carry plan's core/agent entry in the system part. Strip
  // it, and do not append a transient plan instruction for the build agent.
  const stickyBuild = systemEvent({ agentText: PLAN });
  stickyBuild.agent = "build";
  await hooks.context(stickyBuild);
  check(
    "sticky build strips core/agent from system",
    !stickyBuild.system[1].text.includes("You are in Plan mode"),
  );
  check(
    "sticky build gets no transient plan instruction",
    stickyBuild.messages.length === 1,
    `len=${stickyBuild.messages.length}`,
  );
  check("sticky build system text matches normalized plan text", stickyBuild.system[1].text === part.text);

  // Compaction gets the same normalization.
  const compactEvent = systemEvent({ agentText: PLAN });
  await hooks.compaction(compactEvent);
  check(
    "compaction system text matches normalized context text",
    compactEvent.system[1].text === part.text,
  );

  // Switch notice already in history: don't append a duplicate.
  const noticed = systemEvent({ agentText: PLAN });
  noticed.messages.push({ role: "user", content: [{ type: "text", text: PLAN }] });
  await hooks.context(noticed);
  check(
    "no duplicate tail when plan notice is already in history",
    noticed.messages.length === 2,
    `len=${noticed.messages.length}`,
  );

  // Date pin: next day in the same session is restored to the first seen text.
  const day2 = systemEvent({ date: "Today's date is now: Sun Dec 21 2026" });
  await hooks.context(day2);
  const dateEntry = day2.system[1].metadata.experimental.instructions.find((e) => e.key === "core/date");
  check("core/date pinned to session's first date", dateEntry.text === "Today's date: Sun Dec 20 2026", dateEntry.text);
  check("normalized system text uses pinned date", day2.system[1].text === part.text);

  // Another session keeps its own date.
  const other = systemEvent({ date: "Today's date: Mon Dec 21 2026" });
  other.sessionID = "ses_other";
  await hooks.context(other);
  const otherDate = other.system[1].metadata.experimental.instructions.find((e) => e.key === "core/date");
  check("pinned date is per session", otherDate.text === "Today's date: Mon Dec 21 2026", otherDate.text);

  // Reload: new plugin instance + same storage reuses the stored date.
  const second = mockCtx();
  for (const [k, v] of storage) second.storage.set(k, v);
  await plugin.setup(second.ctx);
  const reloadDay3 = systemEvent({ date: "Today's date is now: Tue Dec 22 2026" });
  await second.hooks.context(reloadDay3);
  const reloadDate = reloadDay3.system[1].metadata.experimental.instructions.find((e) => e.key === "core/date");
  check("pinned date survives plugin reload", reloadDate.text === "Today's date: Sun Dec 20 2026", reloadDate.text);
}

// ----------------------------------------------------------------- memory-brief
console.log("memory-brief");
if (!existsSync(`${PLUGINS}/memory-brief/index.ts`)) {
  bad("plugin exists");
} else {
  const dir = mkdtempSync(join(tmpdir(), "cache-test-"));
  const countFile = join(dir, "count");
  const mem = join(dir, "mem");
  writeFileSync(countFile, "0");
  writeFileSync(
    mem,
    `#!/bin/sh
echo x >> "${countFile}"
printf '%s' '{"text":"docs/learnings: 1 entry"}'
`,
  );
  chmodSync(mem, 0o755);
  process.env.MEM_BIN = mem;
  const calls = () => readFileSync(countFile, "utf8").split("\n").filter(Boolean).length;

  const { default: plugin } = await import(pathToFileURL(`${PLUGINS}/memory-brief/index.ts`).href);
  const { ctx, hooks, storage } = mockCtx();
  await plugin.setup(ctx);

  check("registers context and compaction hooks", Boolean(hooks.context && hooks.compaction));

  const ctxEvent = systemEvent();
  await hooks.context(ctxEvent);
  const memoryPart = ctxEvent.system.find((p) => p.type === "text" && p.text.startsWith("<memory>\n"));
  check("context request gets <memory> part", memoryPart?.text === "<memory>\ndocs/learnings: 1 entry\n</memory>", memoryPart?.text);

  const compactEvent = systemEvent();
  await hooks.compaction(compactEvent);
  check(
    "compaction request gets the same <memory> part",
    compactEvent.system.some((p) => p.text === memoryPart?.text),
  );

  const again = systemEvent();
  await hooks.context(again);
  check("one mem brief spawn per session", calls() === 1, `calls=${calls()}`);
  check(
    "no duplicate <memory> part on reuse",
    again.system.filter((p) => p.text?.startsWith("<memory>\n")).length === 1,
  );

  // Reload with the same storage: reuse the persisted snapshot, do not spawn.
  const second = mockCtx();
  for (const [k, v] of storage) second.storage.set(k, v);
  await plugin.setup(second.ctx);
  const reloaded = systemEvent();
  await second.hooks.context(reloaded);
  check("reload reuses persisted snapshot without spawning", calls() === 1, `calls=${calls()}`);
  const reloadedPart = reloaded.system.find((p) => p.text?.startsWith("<memory>\n"));
  check("reloaded snapshot text is identical", reloadedPart?.text === memoryPart?.text);

  // Failure is cached too (no repeated spawn per request in a session).
  writeFileSync(mem, "#!/bin/sh\necho fail >&2\nexit 1\n");
  const failEvent = systemEvent();
  failEvent.sessionID = "ses_fail";
  await hooks.context(failEvent);
  check("failed lookup injects nothing", !failEvent.system.some((p) => p.text?.startsWith("<memory>\n")));
  const failAgain = systemEvent();
  failAgain.sessionID = "ses_fail";
  await hooks.context(failAgain);
  check("failed lookup still injects nothing", !failAgain.system.some((p) => p.text?.startsWith("<memory>\n")));
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
