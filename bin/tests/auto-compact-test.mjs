#!/usr/bin/env bun
// auto-compact-test — the OpenCode auto-compact plugin
// (`.config/opencode/plugins/auto-compact/index.ts`).
//
// It compacts on `session.execution.succeeded` once the last assistant
// message's measured prompt reaches max(floor, window * fraction), capped at
// 80% of the window. Failed/interrupted events, other locations, missing
// usage/model info and concurrent events for the same session must not compact.
//
//   bun ~/bin/tests/auto-compact-test.mjs

import { existsSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = process.env.DOTFILES_ROOT ?? resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const PLUGINS = process.env.OPENCODE_PLUGINS ?? `${ROOT}/.config/opencode/plugins`;
const PLUGIN = `${PLUGINS}/auto-compact/index.ts`;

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

if (!existsSync(PLUGIN)) {
  bad("plugin exists", PLUGIN);
  process.exit(1);
}

const { default: plugin } = await import(pathToFileURL(PLUGIN).href);

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function waitFor(predicate, timeoutMs = 500) {
  const start = Date.now();
  while (!predicate()) {
    if (Date.now() - start > timeoutMs) return false;
    await sleep(5);
  }
  return true;
}

function eventStream() {
  const queue = [];
  let wake;
  let closed = false;
  const signalWake = () => {
    const w = wake;
    wake = undefined;
    w?.();
  };
  return {
    push(event) {
      queue.push(event);
      signalWake();
    },
    close() {
      closed = true;
      signalWake();
    },
    subscribe: async function* ({ signal } = {}) {
      while (!closed && !signal?.aborted) {
        if (queue.length) {
          yield queue.shift();
          continue;
        }
        await new Promise((resolve) => {
          wake = resolve;
          signal?.addEventListener("abort", resolve, { once: true });
        });
      }
    },
  };
}

const HERE = "/tmp/project";
const MODEL = { providerID: "deepinfra", id: "model-x" };
const tokens = ({ input = 0, read = 0, write = 0, output = 0, reasoning = 0 }) => ({
  input,
  output,
  reasoning,
  cache: { read, write },
});
const assistant = (t = { input: 0 }, model = MODEL) => ({ type: "assistant", tokens: t, model });
const succeeded = (sessionID = "ses_1", directory = HERE) => ({
  type: "session.execution.succeeded",
  location: { directory },
  data: { sessionID },
});

async function setupPlugin({
  here = HERE,
  messages = [],
  modelLimit = 10000,
  modelList,
  session,
  get,
  context,
  compact,
} = {}) {
  const stream = eventStream();
  const compactCalls = [];
  const ctx = {
    location: { directory: here },
    event: { subscribe: stream.subscribe },
    session: {
      context: context ?? (async () => messages),
      get:
        get ??
        (async ({ sessionID }) => ({
          id: sessionID,
          location: { directory: here },
          ...(session ?? {}),
        })),
      compact:
        compact ??
        (async (args) => {
          compactCalls.push(args);
        }),
    },
    model: {
      list:
        modelList ??
        (async () => [{ ...MODEL, limit: { context: modelLimit } }]),
    },
  };
  const dispose = await plugin.setup(ctx);
  return { stream, compactCalls, dispose };
}

const savedEnv = {
  COMPACT_MIN_THRESHOLD: process.env.COMPACT_MIN_THRESHOLD,
  COMPACT_WINDOW_FRACTION: process.env.COMPACT_WINDOW_FRACTION,
};
function setThresholds({ floor, fraction }) {
  if (floor === undefined) delete process.env.COMPACT_MIN_THRESHOLD;
  else process.env.COMPACT_MIN_THRESHOLD = String(floor);
  if (fraction === undefined) delete process.env.COMPACT_WINDOW_FRACTION;
  else process.env.COMPACT_WINDOW_FRACTION = String(fraction);
}
function restoreEnv() {
  for (const [key, value] of Object.entries(savedEnv)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
}

console.log("auto-compact");
// Default test thresholds: floor 1000, window 10000 * 0.1 = 1000 -> threshold 1000.
setThresholds({ floor: 1000, fraction: 0.1 });

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 999 }))],
  });
  stream.push(succeeded());
  await sleep(30);
  check("below threshold does not compact", compactCalls.length === 0, `calls=${compactCalls.length}`);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [
      assistant(tokens({ input: 500, read: 300, write: 100, output: 50, reasoning: 50 })),
    ],
  });
  stream.push(succeeded("ses_1"));
  await waitFor(() => compactCalls.length > 0);
  check(
    "at threshold compacts (input+cache+output+reasoning)",
    compactCalls.length === 1 && compactCalls[0].sessionID === "ses_1",
    JSON.stringify(compactCalls),
  );
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 }))],
  });
  stream.push({ type: "session.execution.failed", location: { directory: HERE }, data: { sessionID: "ses_1" } });
  stream.push({ type: "session.execution.started", location: { directory: HERE }, data: { sessionID: "ses_1" } });
  await sleep(30);
  check("non-succeeded execution events are ignored", compactCalls.length === 0);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 }))],
  });
  stream.push(succeeded("ses_1", "/tmp/other"));
  await sleep(30);
  check("event from another location is ignored", compactCalls.length === 0);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 }))],
    session: { location: { directory: "/tmp/other" } },
  });
  stream.push(succeeded());
  await sleep(30);
  check("session owned by another location is ignored", compactCalls.length === 0);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 }))],
    get: async () => ({ location: { directory: HERE } }),
  });
  stream.push(succeeded());
  await sleep(30);
  check("session without an id is ignored", compactCalls.length === 0);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 }))],
    get: async () => {
      throw new Error("session store down");
    },
  });
  stream.push(succeeded());
  await sleep(30);
  check("session.get failure is contained", compactCalls.length === 0);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    context: async () => {
      throw new Error("context unavailable");
    },
  });
  stream.push(succeeded());
  await sleep(30);
  check("context failure is contained", compactCalls.length === 0);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 }))],
    modelList: async () => [],
  });
  stream.push(succeeded());
  await sleep(30);
  check("unknown model window does not compact", compactCalls.length === 0);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 })), { type: "user" }, assistant(tokens({ input: 10 }))],
  });
  stream.push(succeeded());
  await sleep(30);
  check("latest assistant message decides usage", compactCalls.length === 0);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 })), { type: "user" }],
  });
  stream.push(succeeded());
  await waitFor(() => compactCalls.length > 0);
  check("trailing non-assistant messages are skipped", compactCalls.length === 1);
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 5000 })), { type: "assistant" }],
  });
  stream.push(succeeded());
  await waitFor(() => compactCalls.length > 0);
  check("assistant without tokens is skipped", compactCalls.length === 1);
  await dispose();
  stream.close();
}

{
  setThresholds({ floor: 1000, fraction: 0.95 });
  // threshold = min(max(1000, 10000 * 0.95), 10000 * 0.8) = 8000
  const below = await setupPlugin({ messages: [assistant(tokens({ input: 7999 }))] });
  below.stream.push(succeeded());
  await sleep(30);
  check("80% window cap holds below", below.compactCalls.length === 0);
  await below.dispose();
  below.stream.close();

  const at = await setupPlugin({ messages: [assistant(tokens({ input: 8000 }))] });
  at.stream.push(succeeded());
  await waitFor(() => at.compactCalls.length > 0);
  check("80% window cap compacts at 8000", at.compactCalls.length === 1);
  await at.dispose();
  at.stream.close();
  setThresholds({ floor: 1000, fraction: 0.1 });
}

{
  let release;
  let contextCalls = 0;
  const gate = new Promise((resolve) => {
    release = resolve;
  });
  const { stream, compactCalls, dispose } = await setupPlugin({
    context: async () => {
      contextCalls += 1;
      await gate;
      return [assistant(tokens({ input: 1000 }))];
    },
  });
  stream.push(succeeded("ses_1"));
  stream.push(succeeded("ses_1"));
  await sleep(10);
  release();
  await waitFor(() => compactCalls.length > 0);
  await sleep(20);
  check(
    "concurrent events for one session compact once",
    compactCalls.length === 1 && contextCalls === 1,
    `compact=${compactCalls.length} context=${contextCalls}`,
  );
  await dispose();
  stream.close();
}

{
  const { stream, compactCalls, dispose } = await setupPlugin({
    messages: [assistant(tokens({ input: 1000 }))],
  });
  stream.push({ type: "session.execution.succeeded", location: { directory: HERE }, data: {} });
  stream.push(succeeded("ses_1"));
  stream.push(succeeded("ses_2"));
  await waitFor(() => compactCalls.length >= 2);
  const ids = compactCalls.map((call) => call.sessionID).sort();
  check("events without a sessionID are ignored; distinct sessions both compact", ids.join(",") === "ses_1,ses_2", ids.join(","));
  await dispose();
  stream.close();
}

restoreEnv();
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
