#!/usr/bin/env bun
// hint test suite — the opencode failure hint (`.config/opencode/plugins/failure-hint.js`).
//
// The plugin is the only writer that puts a memory answer *into* an opencode
// session: `tool.execute.after` sees the failure, `session.hook("context")`
// carries the hint on the next request. Both halves are gated — one lookup per
// failure class, three per session, nothing for a search that found nothing —
// and a gate that slips turns every session into noise.
//
//   bash ~/bin/tests/hint-test.sh
//
// A fake `mem` on MEM_BIN answers the lookups, so the real store is never read.

import { mkdtempSync, writeFileSync, chmodSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = process.env.DOTFILES_ROOT ?? resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const PLUGIN = `${ROOT}/.config/opencode/plugins/failure-hint.js`;

if (!existsSync(PLUGIN)) {
	console.error(`hint-test: missing ${PLUGIN}`);
	process.exit(1);
}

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

// A fake `mem prior`: the fixture is one JSON document, so a case can change
// what the archive "knows" without touching the real store.
const dir = mkdtempSync(join(tmpdir(), "hint-test-"));
const mem = join(dir, "mem");
writeFileSync(
	mem,
	`#!/bin/sh
cat "${join(dir, "prior.json")}"
`,
);
chmodSync(mem, 0o755);
process.env.MEM_BIN = mem;

const setPrior = (payload) => writeFileSync(join(dir, "prior.json"), JSON.stringify(payload));

const fix = (body = "pass `-uall`") => ({
	class: "fatal: unrecognized argument: --showuntrackedfiles",
	fixes: [{ rel: "docs/learnings/2026-10-19-showuntrackedfiles-hides-worktree-files.md", fix: body }],
	summaries: [],
	seen: [],
});

const summaryOnly = () => ({
	class: "stat: cannot read file system information for '%Sm'",
	fixes: [],
	summaries: [{ heading: "Gotchas", text: "use plain `stat` output", when: "2026-09-08", anchor: "session://hermes/abc" }],
	seen: [],
});

const miss = () => ({ class: "nothing", fixes: [], summaries: [], seen: [] });

// The plugin under test, loaded after MEM_BIN is set (it reads it at import).
const { default: plugin } = await import(pathToFileURL(PLUGIN).href);

/** A ctx that records what the plugin registers, so a test can fire both hooks. */
function ctx() {
	const hooks = {};
	const registered = { tool: [], session: [] };
	const ctx = {
		tool: {
			hook: async (name, fn) => {
				hooks[`tool:${name}`] = fn;
				registered.tool.push(name);
			},
		},
		session: {
			hook: async (name, fn) => {
				hooks[`session:${name}`] = fn;
				registered.session.push(name);
			},
		},
	};
	plugin.setup(ctx);
	return { hooks, registered };
}

const shellResult = (text, exit) => ({
	output: { exitCode: exit, wallTimeSeconds: 0.01, output: text },
	content: [{ type: "text", text }, { type: "text", text: `Exit code: ${exit}` }],
	metadata: { status: "completed", truncated: false, exit },
});

const failed = (text, exit = 128, tool = "shell", sessionID = "ses_1") => ({
	tool,
	status: "completed",
	result: shellResult(text, exit),
	sessionID,
});

const inject = async (hooks, sessionID = "ses_1") => {
	// The hint is appended to messages, never to system: the system prompt is
	// the cached prefix and touching it re-bills the whole context as uncached.
	const event = { sessionID, system: [{ type: "text", text: "core" }], messages: [] };
	await hooks["session:context"](event);
	const last = event.messages.at(-1);
	return last ? String(last.content?.[0]?.text ?? "") : "";
};

// --- wiring ---------------------------------------------------------------
{
	const { registered } = ctx();
	ok("registers the two hooks it needs", `${registered.tool.join(",")}|${registered.session.join(",")}`);
	if (registered.tool[0] !== "execute.after" || registered.session[0] !== "context") {
		bad("registered the wrong hooks");
	}
}

// --- the hint reaches the next request -----------------------------------
{
	setPrior(fix());
	const { hooks } = ctx();
	await hooks["tool:execute.after"](failed('fatal: unrecognized argument: --showuntrackedfiles\n'));
	const text = await inject(hooks);
	text.includes("pass `-uall`") ? ok("carries the fix") : bad("no fix in the hint", text);
	text.includes("docs/learnings/2026-10-19") ? ok("names the entry to open") : bad("no path", text);
	(await inject(hooks)) === "" ? ok("injects once, not on every request") : bad("injected twice");
}

{
	setPrior(summaryOnly());
	const { hooks } = ctx();
	await hooks["tool:execute.after"](
		failed("stat: cannot read file system information for '%Sm': No such file or directory\n", 1),
	);
	const text = await inject(hooks);
	text.includes("session (Gotchas)") && text.includes("session://hermes/abc")
		? ok("cites a session summary when no lesson fits")
		: bad("no summary cited", text);
	!text.includes("fix:") ? ok("does not dress a summary as a fix") : bad("labelled it a fix", text);
}

// --- gates ----------------------------------------------------------------
{
	setPrior(fix());
	const { hooks } = ctx();
	await hooks["tool:execute.after"](failed("exit code 1", 1, "rg"));
	(await inject(hooks)) === "" ? ok("skips a search tool's exit 1") : bad("asked about a search result");
}

{
	setPrior(fix());
	const { hooks } = ctx();
	await hooks["tool:execute.after"](failed("exit code 141", 141));
	(await inject(hooks)) === "" ? ok("skips a silent negative exit") : bad("asked about exit 141");
}

{
	setPrior(fix());
	const { hooks } = ctx();
	await hooks["tool:execute.after"](failed("ok\n", 0));
	(await inject(hooks)) === "" ? ok("ignores a successful command") : bad("asked about a success");
}

{
	setPrior(miss());
	const { hooks } = ctx();
	await hooks["tool:execute.after"](failed("fatal: something unknown\n"));
	(await inject(hooks)) === "" ? ok("injects nothing when the archive is silent") : bad("injected a miss");
}

{
	setPrior(fix());
	const { hooks } = ctx();
	await hooks["tool:execute.after"](failed('fatal: unrecognized argument: --showuntrackedfiles\n'));
	await hooks["tool:execute.after"](failed('fatal: unrecognized argument: --showuntrackedfiles\n'));
	// The first failure queues one hint; the retry is the same class and adds none.
	const first = await inject(hooks);
	first.includes("--showuntrackedfiles") ? ok("answers the first failure") : bad("first failure unanswered", first);
	(await inject(hooks)) === "" ? ok("one hint per failure class") : bad("repeated the same hint");
}

{
	setPrior(fix());
	const { hooks } = ctx();
	const results = [];
	for (let i = 0; i < 4; i += 1) {
		await hooks["tool:execute.after"](failed(`rg: unrecognized flag --nope${i}\n`));
		results.push(await inject(hooks));
	}
	const injected = results.filter(Boolean).length;
	injected === 3 ? ok("caps injections per session", String(injected)) : bad("cap did not hold", String(injected));
}

{
	// A tool-level failure (status error) has no exit code; the error text is the
	// failure, and it must still be answered.
	setPrior(fix());
	const { hooks } = ctx();
	await hooks["tool:execute.after"]({
		tool: "read",
		status: "error",
		result: { metadata: {} },
		error: { message: "fatal: unrecognized argument: --showuntrackedfiles" },
		sessionID: "ses_2",
	});
	const text = await inject(hooks, "ses_2");
	text.includes("pass `-uall`") ? ok("answers a tool-level error") : bad("no hint for a failed read", text);
}

console.log(`\n== summarized: ${pass} passed, ${fail} failed ==\n`);
process.exit(fail === 0 ? 0 : 1);
