#!/usr/bin/env bun
// composer-prediction-test — the OpenCode composer-prediction server plugin
// (`.config/opencode/plugins/composer-prediction/index.ts`).
//
// eligible(): a clean completed assistant text reply (after at least one user
// message) or a completed compaction, never a running/failed compaction or a
// non-text reply. parsePrediction(): trim/sanitise, strip one layer of wrapping
// quotes, reject the NO_PREDICTION sentinel and the 200-char cap. The RPC
// handler gates sessions, aborts in-flight predictions on lifecycle events and
// maps generate results/errors to `{ text }`.
//
//   bun ~/bin/tests/composer-prediction-test.mjs

import { mock } from "bun:test";
import { existsSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = process.env.DOTFILES_ROOT ?? resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const PLUGINS = process.env.OPENCODE_PLUGINS ?? `${ROOT}/.config/opencode/plugins`;
const PLUGIN = `${PLUGINS}/composer-prediction/index.ts`;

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

// Stub the OpenCode runtime imports so the test never needs @opencode/plugin
// installed (and never touches the network/cache).
mock.module("@opencode/plugin", () => ({ Plugin: { define: (spec) => spec } }));
mock.module("@opencode/plugin/rpc", () => ({ Rpc: { define: (spec) => spec } }));

const { eligible, parsePrediction, default: plugin } = await import(pathToFileURL(PLUGIN).href);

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

// ---------------------------------------------------------------- parsePrediction
console.log("parsePrediction");
check("plain reply is trimmed and whitespace-collapsed", parsePrediction("  Do   the\nnext thing.  ") === "Do the next thing.");
check("double-quoted reply loses its wrapping quotes", parsePrediction('"Run the tests."') === "Run the tests.");
check("curly-quoted reply loses its wrapping quotes", parsePrediction("“Run the tests.”") === "Run the tests.");
check("backtick-wrapped reply loses its backticks", parsePrediction("`Run the tests.`") === "Run the tests.");
check("ANSI escapes and control chars are stripped", parsePrediction("\x1b[31mFix\x1b[0m the\x07 build") === "Fix the build");
check("empty reply is rejected", parsePrediction("") === undefined);
check("whitespace-only reply is rejected", parsePrediction("  \n\t ") === undefined);
check("non-string reply is rejected", parsePrediction(null) === undefined && parsePrediction(42) === undefined);
check("NO_PREDICTION sentinel is rejected", parsePrediction("NO_PREDICTION") === undefined);
check("a reply containing the sentinel is rejected", parsePrediction("maybe NO_PREDICTION later") === undefined);
const maxReply = "x".repeat(200);
const overReply = "x".repeat(201);
check("200-char reply is accepted", parsePrediction(maxReply) === maxReply);
check("201-char reply is rejected", parsePrediction(overReply) === undefined);

// ---------------------------------------------------------------- eligible
console.log("eligible");
const user = { type: "user", content: [{ type: "text", text: "hi" }] };
const assistant = (overrides = {}) => ({
  type: "assistant",
  time: { completed: 1 },
  content: [{ type: "text", text: "done" }],
  ...overrides,
});
const compaction = (overrides = {}) => ({ type: "compaction", status: "completed", summary: "summary", ...overrides });

check("empty list is ineligible", eligible([]) === false);
check("non-array is ineligible", eligible(null) === false && eligible({}) === false);
check("a user message is not eligible", eligible([user]) === false);
check("completed assistant text after user is eligible", eligible([user, assistant()]) === true);
check("assistant without completed time is ineligible", eligible([user, assistant({ time: {} })]) === false);
check("assistant with error is ineligible", eligible([user, assistant({ error: { message: "boom" } })]) === false);
check("assistant with finish=error is ineligible", eligible([user, assistant({ finish: "error" })]) === false);
check(
  "assistant with only tool/reasoning content is ineligible",
  eligible([user, assistant({ content: [{ type: "reasoning", text: "thinking" }, { type: "tool_use" }] })]) === false,
);
check(
  "assistant with empty text is ineligible",
  eligible([user, assistant({ content: [{ type: "text", text: "   " }] })]) === false,
);
check("assistant without any user message is ineligible", eligible([assistant()]) === false);
check(
  "trailing non-conversation entries are ignored",
  eligible([user, assistant(), { type: "system" }, { type: "tool" }]) === true,
);
check("a later synthetic entry makes it ineligible", eligible([user, assistant(), { type: "synthetic" }]) === false);
check("a later shell entry makes it ineligible", eligible([user, assistant(), { type: "shell" }]) === false);
check("a later user entry makes it ineligible", eligible([user, assistant(), user]) === false);
check("completed compaction is eligible", eligible([user, assistant(), compaction()]) === true);
check(
  "completed compaction with native.messages is eligible",
  eligible([user, compaction({ summary: "", native: { messages: [{ role: "user" }] } })]) === true,
);
check(
  "completed compaction with empty summary and no native is ineligible",
  eligible([user, compaction({ summary: "  " })]) === false,
);
check(
  "completed compaction with empty native.messages is ineligible",
  eligible([user, compaction({ summary: "", native: { messages: [] } })]) === false,
);
check("running compaction is ineligible", eligible([user, compaction({ status: "running" })]) === false);
check("failed compaction is ineligible", eligible([user, compaction({ status: "failed" })]) === false);
check(
  "trailing non-conversation entries after compaction are ignored",
  eligible([user, compaction(), { type: "system" }]) === true,
);

// ---------------------------------------------------------------- RPC handler
console.log("RPC handler");
const eligibleMessages = [user, assistant()];

async function setupPlugin({ session = { id: "ses_1" }, messages = eligibleMessages, generate } = {}) {
  let handler;
  const calls = [];
  const stream = eventStream();
  const ctx = {
    event: { subscribe: stream.subscribe },
    rpc: {
      register: async (_spec, handlers) => {
        handler = handlers.predict;
        return { dispose: async () => {} };
      },
    },
    session: {
      get: async () => session,
      context: async () => messages,
      generate: async (args, opts) => {
        calls.push({ args, opts });
        return generate ? generate(args, opts) : { text: "Next step." };
      },
    },
  };
  const dispose = await plugin.setup(ctx);
  return { handler, calls, stream, dispose };
}

{
  const { handler, calls, stream, dispose } = await setupPlugin();
  const empty = await handler({ sessionID: "" }, { signal: new AbortController().signal });
  check("empty sessionID returns empty text", empty.text === "" && calls.length === 0);
  const missing = await handler({}, { signal: new AbortController().signal });
  check("missing sessionID returns empty text", missing.text === "" && calls.length === 0);
  const good = await handler({ sessionID: "ses_1" }, { signal: new AbortController().signal });
  check("eligible session returns parsed prediction", good.text === "Next step." && calls.length === 1);
  check(
    "generate gets the sessionID and prediction prompt",
    calls[0].args.sessionID === "ses_1" && calls[0].args.prompt.includes("<composer-prediction>"),
  );
  await dispose();
  stream.close();
}

{
  const { handler, calls, stream, dispose } = await setupPlugin({
    session: { id: "ses_1", parentID: "ses_parent" },
  });
  const res = await handler({ sessionID: "ses_1" }, { signal: new AbortController().signal });
  check("subagent session is skipped", res.text === "" && calls.length === 0);
  await dispose();
  stream.close();
}

{
  const { handler, calls, stream, dispose } = await setupPlugin({
    session: { id: "ses_1", revert: { messageID: "msg_1" } },
  });
  const res = await handler({ sessionID: "ses_1" }, { signal: new AbortController().signal });
  check("reverted session is skipped", res.text === "" && calls.length === 0);
  await dispose();
  stream.close();
}

{
  const { handler, calls, stream, dispose } = await setupPlugin({ messages: [user] });
  const res = await handler({ sessionID: "ses_1" }, { signal: new AbortController().signal });
  check("ineligible conversation is skipped", res.text === "" && calls.length === 0);
  await dispose();
  stream.close();
}

{
  const { handler, stream, dispose } = await setupPlugin({ generate: async () => ({ text: "NO_PREDICTION" }) });
  const res = await handler({ sessionID: "ses_1" }, { signal: new AbortController().signal });
  check("sentinel reply becomes empty text", res.text === "");
  await dispose();
  stream.close();
}

{
  const { handler, stream, dispose } = await setupPlugin({
    generate: async () => {
      throw new Error("provider down");
    },
  });
  const res = await handler({ sessionID: "ses_1" }, { signal: new AbortController().signal });
  check("generate failure becomes empty text", res.text === "");
  await dispose();
  stream.close();
}

{
  const { handler, calls, stream, dispose } = await setupPlugin();
  const result = await handler({ sessionID: "ses_1" }, { signal: new AbortController().signal });
  check("successful generate is parsed", result.text === "Next step." && calls.length === 1);
  await dispose();
  stream.close();
}

{
  let aborted = false;
  const { handler, stream, dispose } = await setupPlugin({
    generate: (_args, opts) =>
      new Promise((_resolve, reject) => {
        opts.signal.addEventListener("abort", () => {
          aborted = true;
          reject(new Error("aborted"));
        });
      }),
  });
  const pending = handler({ sessionID: "ses_1" }, { signal: new AbortController().signal });
  await sleep(10);
  stream.push({ type: "session.execution.started", data: { sessionID: "ses_1" } });
  await waitFor(() => aborted);
  const res = await pending;
  check("execution start aborts an in-flight prediction", aborted && res.text === "");
  await dispose();
  stream.close();
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
