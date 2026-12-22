#!/usr/bin/env bun
// agent-model-test — the OpenCode agent-model plugin
// (`.config/opencode/plugins/agent-model/index.ts`).
//
// Two mechanisms: request hooks force the configured agent variant on context
// and generate requests (only when the request uses the agent's model), and
// event reconciliation switches/keeps a session's model in step with its
// agent, correcting a conflicting client selection only inside a short window.
//
//   bun ~/bin/tests/agent-model-test.mjs

import { existsSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = process.env.DOTFILES_ROOT ?? resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const PLUGINS = process.env.OPENCODE_PLUGINS ?? `${ROOT}/.config/opencode/plugins`;
const PLUGIN = `${PLUGINS}/agent-model/index.ts`;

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
async function waitFor(predicate, attempts = 100) {
  for (let i = 0; i < attempts; i += 1) {
    if (predicate()) return true;
    await sleep(5);
  }
  return false;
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
const MODEL_X = { providerID: "deepinfra", id: "model-x" };
const MODEL_Y = { providerID: "other", id: "model-y" };
const ref = (variant) => ({ ...MODEL_X, variant });
const defaultAgents = () => [
  { id: "plan", model: ref("high") },
  { id: "build", model: ref("low") },
  { id: "plain" },
];

async function setupPlugin({
  here = HERE,
  agents = defaultAgents(),
  session = { id: "ses_1", agent: "plan", model: ref("high"), location: { directory: here } },
  agentGet,
  agentList,
  get,
  switchModel,
} = {}) {
  const stream = eventStream();
  const hooks = {};
  const disposed = [];
  const switchCalls = [];
  let listCalls = 0;
  let agentState = agents;
  let sessionState = session;
  const ctx = {
    location: { directory: here },
    event: { subscribe: stream.subscribe },
    agent: {
      list: async () => {
        listCalls += 1;
        return agentList ? agentList() : agentState;
      },
      get: agentGet ?? (async ({ agentID }) => agentState.find((agent) => agent.id === agentID)),
    },
    session: {
      hook: async (kind, fn) => {
        hooks[kind] = fn;
        return {
          dispose: async () => {
            disposed.push(kind);
          },
        };
      },
      get: get ?? (async () => sessionState),
      switchModel:
        switchModel ??
        (async (args) => {
          switchCalls.push(args);
        }),
    },
  };
  const dispose = await plugin.setup(ctx);
  // The plugin's event loop awaits each handler before pulling the next event,
  // so an `agent.updated` round-trip is a reliable barrier: when list() is
  // called again, every earlier event has been fully handled.
  const sync = async () => {
    const before = listCalls;
    stream.push({ type: "agent.updated" });
    await waitFor(() => listCalls > before);
  };
  return {
    stream,
    hooks,
    disposed,
    switchCalls,
    sync,
    dispose,
    setAgents(next) {
      agentState = next;
    },
    setSession(next) {
      sessionState = next;
    },
  };
}

const selected = (agent, sessionID = "ses_1", directory = HERE) => ({
  type: "session.agent.selected",
  location: { directory },
  data: { sessionID, agent },
});
const modelSelected = (model, sessionID = "ses_1") => ({
  type: "session.model.selected",
  data: { sessionID, model },
});
const created = (data, directory = HERE) => ({
  type: "session.created",
  location: { directory },
  data,
});

console.log("agent-model — request hooks");
{
  const p = await setupPlugin();
  check("registers context and generate hooks", Boolean(p.hooks.context && p.hooks.generate));

  const plan = { agent: "plan", model: { ...MODEL_X }, options: {} };
  await p.hooks.context(plan);
  check("context hook sets the agent variant", plan.options.reasoningEffort === "high", plan.options.reasoningEffort);

  const build = { agent: "build", model: { ...MODEL_X }, options: {} };
  await p.hooks.generate(build);
  check("generate hook sets the agent variant", build.options.reasoningEffort === "low", build.options.reasoningEffort);

  const wrongModel = { agent: "plan", model: { ...MODEL_Y }, options: {} };
  await p.hooks.context(wrongModel);
  check("a different model is left alone", wrongModel.options.reasoningEffort === undefined);

  const noModel = { agent: "plain", model: { ...MODEL_X }, options: {} };
  await p.hooks.context(noModel);
  check("an agent with no configured model is left alone", noModel.options.reasoningEffort === undefined);

  const unknown = { agent: "nope", model: { ...MODEL_X }, options: {} };
  await p.hooks.generate(unknown);
  check("an unknown agent is left alone", unknown.options.reasoningEffort === undefined);

  await p.dispose();
  p.stream.close();
  check("cleanup disposes both hooks", p.disposed.sort().join(",") === "context,generate", p.disposed.join(","));
}

console.log("agent-model — agent selection");
{
  const p = await setupPlugin();
  p.stream.push(selected("build"));
  await p.sync();
  check(
    "switching agent switches the session model",
    p.switchCalls.length === 1 && p.switchCalls[0].model.variant === "low" && p.switchCalls[0].sessionID === "ses_1",
    JSON.stringify(p.switchCalls),
  );
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "build", model: ref("low"), location: { directory: HERE } },
  });
  p.stream.push(selected("build"));
  await p.sync();
  check("selecting the already-current model does not switch", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin();
  p.stream.push(selected("plain"));
  p.stream.push(modelSelected(ref("low")));
  await p.sync();
  check("agent without a model leaves the session alone and clears intent", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", parentID: "ses_parent", agent: "plan", model: ref("high"), location: { directory: HERE } },
  });
  p.stream.push(selected("build"));
  await p.sync();
  check("subagent sessions keep their own model", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin();
  p.stream.push(selected("build", "ses_1", "/tmp/other"));
  await p.sync();
  check("selection event from another location is ignored", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "plan", model: ref("high"), location: { directory: "/tmp/other" } },
  });
  p.stream.push(selected("build"));
  await p.sync();
  check("session owned by another location is ignored", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    agentGet: async () => {
      throw new Error("agent store down");
    },
  });
  p.stream.push(selected("build"));
  await p.sync();
  check("agent lookup failure is contained", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

console.log("agent-model — model selection correction");
{
  const p = await setupPlugin();
  p.stream.push(selected("build"));
  p.stream.push(modelSelected(ref("high")));
  p.stream.push(modelSelected(ref("high")));
  p.stream.push(modelSelected(ref("high")));
  await p.sync();
  check(
    "conflicting client selections are corrected twice, then left alone",
    p.switchCalls.length === 3 && p.switchCalls.every((call) => call.model.variant === "low"),
    `calls=${p.switchCalls.length}`,
  );
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin();
  p.stream.push(selected("build"));
  p.stream.push(modelSelected(ref("low")));
  p.stream.push(modelSelected(ref("high")));
  await p.sync();
  check(
    "a matching client selection is not corrected",
    p.switchCalls.length === 2 && p.switchCalls[1].model.variant === "low",
    `calls=${p.switchCalls.length}`,
  );
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin();
  p.stream.push(modelSelected(ref("low")));
  await p.sync();
  check("a manual model choice with no pending agent intent is respected", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const realNow = Date.now;
  let fakeNow = 1_000_000;
  Date.now = () => fakeNow;
  try {
    const p = await setupPlugin();
    p.stream.push(selected("build"));
    await p.sync();
    check("selection switched inside the correction window", p.switchCalls.length === 1);
    fakeNow += 1001;
    p.stream.push(modelSelected(ref("high")));
    await p.sync();
    check("a conflicting selection after the window expires is left alone", p.switchCalls.length === 1);
    await p.dispose();
    p.stream.close();
  } finally {
    Date.now = realNow;
  }
}

console.log("agent-model — session created");
{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "plan", model: { ...MODEL_X }, location: { directory: HERE } },
  });
  p.stream.push(created({ sessionID: "ses_1", agent: "plan" }));
  await p.sync();
  check(
    "new session model variant is corrected to the agent's",
    p.switchCalls.length === 1 && p.switchCalls[0].model.variant === "high",
    JSON.stringify(p.switchCalls),
  );
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "build", model: ref("high"), location: { directory: HERE } },
  });
  p.stream.push(created({ sessionID: "ses_1" }));
  await p.sync();
  check(
    "new session uses the stored agent when the event has none",
    p.switchCalls.length === 1 && p.switchCalls[0].model.variant === "low",
  );
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", parentID: "ses_parent", agent: "plan", model: { ...MODEL_X }, location: { directory: HERE } },
  });
  p.stream.push(created({ sessionID: "ses_1", agent: "plan" }));
  await p.sync();
  check("new subagent session keeps its own model", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "plan", model: { ...MODEL_Y, variant: "high" }, location: { directory: HERE } },
  });
  p.stream.push(created({ sessionID: "ses_1", agent: "plan" }));
  await p.sync();
  check("new session on a different model is left alone", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "plan", model: ref("high"), location: { directory: HERE } },
  });
  p.stream.push(created({ sessionID: "ses_1", agent: "plan" }));
  await p.sync();
  check("new session already at the agent's variant is left alone", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "plan", location: { directory: HERE } },
  });
  p.stream.push(created({ sessionID: "ses_1", agent: "plan" }));
  await p.sync();
  check("new session without a model is left alone", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "plan", model: { ...MODEL_X }, location: { directory: HERE } },
  });
  p.stream.push(created({ sessionID: "ses_1", agent: "plan" }, "/tmp/other"));
  await p.sync();
  check("created event from another location is ignored", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

{
  const p = await setupPlugin({
    session: { id: "ses_1", agent: "plan", model: { ...MODEL_X }, location: { directory: "/tmp/other" } },
  });
  p.stream.push(created({ sessionID: "ses_1", agent: "plan" }));
  await p.sync();
  check("created session owned by another location is ignored", p.switchCalls.length === 0);
  await p.dispose();
  p.stream.close();
}

console.log("agent-model — agent updates");
{
  const p = await setupPlugin();
  const first = { agent: "plan", model: { ...MODEL_X }, options: {} };
  await p.hooks.context(first);
  check("hook starts with the configured variant", first.options.reasoningEffort === "high");
  p.setAgents([
    { id: "plan", model: ref("medium") },
    { id: "build", model: { ...MODEL_X } },
  ]);
  await p.sync();
  const second = { agent: "plan", model: { ...MODEL_X }, options: {} };
  await p.hooks.context(second);
  check("agent.updated reloads variants", second.options.reasoningEffort === "medium", second.options.reasoningEffort);
  const noVariant = { agent: "build", model: { ...MODEL_X }, options: {} };
  await p.hooks.generate(noVariant);
  check("an agent model without a variant sets no effort", noVariant.options.reasoningEffort === undefined);
  await p.dispose();
  p.stream.close();
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
