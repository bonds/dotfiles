/**
 * Logic tests for the memory extensions — the parts that can be wrong without
 * anything visibly breaking.
 *
 * `nr` never typechecks an extension and pi never unit-tests one, so these two
 * were verified by driving a model and reading what it said, which is slow,
 * costs money, and hides a false positive behind the model's goodwill (a nudge
 * claiming "then succeeded" over a retry that also failed was noticed by the
 * model, not by any check).
 *
 * The extension only needs an object with `on`, so the whole test is a fake
 * `pi` that records handlers. Run it with:
 *
 *   bun .config/nix/pkgs/pi/extensions/tests/extensions-test.ts
 *
 * `import type` is erased, so bun needs none of pi's types to run this.
 */

import brief from "../memory-brief.ts";
import compact from "../auto-compact.ts";
import recall from "../memory-recall.ts";
import nudge from "../learning-nudge.ts";
import failureHint from "../failure-hint.ts";
import gate from "../permission-gate.ts";
import learningsByPath from "../learnings-by-path.ts";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

type Handler = (event: any, ctx: any) => Promise<any> | any;
// A fixture repository, not the checkout: git-ancestry checks need a `.git`
// marker and the extensions only care that the paths exist. This keeps the
// suite hermetic in an archived tree (push-both/CI) as well as a worktree.
const REPO = mkdtempSync(join(tmpdir(), "extensions-repo-"));
mkdirSync(join(REPO, ".git"));
mkdirSync(join(REPO, "bin"));
mkdirSync(join(REPO, "docs", "learnings"), { recursive: true });
writeFileSync(join(REPO, "bin/mem"), "");
writeFileSync(join(REPO, "bin/wifi_qrcode"), "");
writeFileSync(join(REPO, "docs/learnings/2026-10-19-pipe-masks-exit-code.md"), "");

let pass = 0;
let fail = 0;
function ok(label: string, condition: boolean, detail = "") {
	if (condition) {
		pass += 1;
		console.log(`  PASS  ${label}`);
	} else {
		fail += 1;
		console.log(`  FAIL  ${label}${detail ? ` — ${detail}` : ""}`);
	}
}

/** A fake pi: collects handlers, and records (or stubs) exec calls. */
function harness(
	extension: (pi: any) => void,
	exec?: (cmd: string, args: string[]) => any,
	extra: Record<string, unknown> = {},
) {
	const handlers: Record<string, Handler[]> = {};
	const calls: string[][] = [];
	const statuses: Array<[string, string | undefined]> = [];
	const pi = {
		on: (name: string, fn: Handler) => {
			(handlers[name] ??= []).push(fn);
		},
		exec: async (cmd: string, args: string[]) => {
			calls.push([cmd, ...args]);
			if (exec) return exec(cmd, args);
			return { code: 1, stdout: "", stderr: "" };
		},
		...extra,
	};
	extension(pi);
	const fire = async (name: string, event: any, ctx: any = {}) => {
		const context = {
			cwd: REPO,
			hasUI: true,
			signal: undefined,
			ui: { setStatus: (key: string, value: string | undefined) => statuses.push([key, value]) },
			...ctx,
		};
		for (const fn of handlers[name] ?? []) {
			const result = await fn(event, context);
			if (result !== undefined) return result;
		}
		return undefined;
	};
	return { fire, calls, statuses };
}

const text = (body: string) => [{ type: "text", text: body }];
const failure = (command: string, message: string) => ({
	toolName: "bash",
	isError: true,
	input: { command },
	content: text(message),
});
const success = (command: string, output: string) => ({
	toolName: "bash",
	isError: false,
	input: { command },
	content: text(output),
});

console.log("\n== learning-nudge: one line when a retry fixes a failure ==");

{
	const h = harness(nudge);
	await h.fire("session_start", { reason: "startup" });
	await h.fire("tool_result", failure("cat /etc/hostname", "cat: /etc/hostname: No such file or directory"));
	await h.fire("tool_result", success("cat /etc/hosts", "127.0.0.1 localhost"));
	const out = await h.fire("turn_end", { entries: [] });
	const content = out?.entries?.at(-1)?.content ?? "";
	ok("fires on a failure then a changed retry", content.includes("succeeded with different arguments"), content);
	ok("quotes the failure", content.includes("/etc/hostname"), content);
	ok("quotes what the retry printed", content.includes("127.0.0.1 localhost"), content);
	ok("points at `learning`, not the inbox alone", content.includes("`learning`"), content);
	ok("does not display in the transcript", out?.entries?.at(-1)?.display === false);

	const again = await h.fire("turn_end", { entries: [] });
	ok("never nudges twice in a session", again === undefined);
}

{
	// The false positive that a model caught and no check did: a retry that
	// failed too must not be reported as a fix.
	const h = harness(nudge);
	await h.fire("session_start", { reason: "startup" });
	await h.fire("tool_result", failure("cat /etc/hostname", "cat: /etc/hostname: No such file or directory"));
	await h.fire("tool_result", {
		toolName: "bash",
		isError: true,
		input: { command: "cat /etc/hostname2" },
		content: text("cat: /etc/hostname2: No such file or directory"),
	});
	ok("a failure that failed again is not a fix", (await h.fire("turn_end", { entries: [] })) === undefined);
}

{
	const h = harness(nudge);
	await h.fire("session_start", { reason: "startup" });
	await h.fire("tool_result", failure("rg nope", "exit code 1"));
	await h.fire("tool_result", success("rg yep", "found"));
	ok("a search that found nothing is a result", (await h.fire("turn_end", { entries: [] })) === undefined);
}

{
	const h = harness(nudge);
	await h.fire("session_start", { reason: "startup" });
	await h.fire("tool_result", failure("cat /nope", "cat: /nope: No such file or directory"));
	await h.fire("tool_result", success("cat /nope", "same command"));
	ok("the same command twice is not a retry", (await h.fire("turn_end", { entries: [] })) === undefined);
}

{
	const h = harness(nudge);
	await h.fire("session_start", { reason: "startup" });
	await h.fire("tool_result", failure("cat /nope", "cat: /nope: No such file or directory"));
	await h.fire("tool_result", { toolName: "learning", isError: false, input: {}, content: text("wrote it") });
	await h.fire("tool_result", success("cat /nope2", "ok"));
	ok("an entry already written this session silences it", (await h.fire("turn_end", { entries: [] })) === undefined);
}

{
	const h = harness(nudge);
	await h.fire("session_start", { reason: "startup" });
	await h.fire("tool_result", failure("cat /nope", "cat: /nope: No such file or directory"));
	await h.fire("tool_result", success("cat /tmp", "files"));
	const out = await h.fire("turn_end", { entries: [] }, { cwd: "/tmp" });
	ok("no nudge outside a git repository", out === undefined);
}

console.log("\n== memory-recall: gated per-prompt recall ==");

const hits = JSON.stringify([
	{ when: "2026-11-11T21:13", source: "docs/learnings", session: "photo-backup", text: "the wrapper reported success while the SFTP login never happened", score: 0.65 },
]);

{
	const h = harness(recall, () => ({ code: 0, stdout: hits, stderr: "" }));
	await h.fire("session_start", { reason: "startup" });
	await h.fire("input", { text: "How did we fix the photo backup that did nothing?", source: "interactive" });
	await new Promise((resolve) => setTimeout(resolve, 20));
	const out = await h.fire("before_agent_start", {
		messageType: "user",
		prompt: "How did we fix the photo backup that did nothing?",
		systemPromptOptions: { sections: {} },
	});
	ok("a question about the past triggers a recall", h.calls.length === 1, JSON.stringify(h.calls));
	ok("the call asks for semantic mode", (h.calls[0] ?? []).includes("semantic"), JSON.stringify(h.calls[0]));
	const content = out?.message?.content ?? "";
	ok("injects the hit", content.includes("SFTP login never happened"), content);
	ok("injects it invisibly", out?.message?.display === false);
	ok("names the source so it can be checked", content.includes("docs/learnings"), content);
	ok("shows the footer badge", h.statuses.some(([key, value]) => key === "recall" && !!value));
}

{
	const h = harness(recall, () => ({ code: 0, stdout: hits, stderr: "" }));
	await h.fire("session_start", { reason: "startup" });
	await h.fire("input", { text: "Fix the failing test in mem-test.sh", source: "interactive" });
	await new Promise((resolve) => setTimeout(resolve, 20));
	const out = await h.fire("before_agent_start", {
		messageType: "user",
		prompt: "Fix the failing test in mem-test.sh",
		systemPromptOptions: { sections: {} },
	});
	ok("an ordinary prompt never queries", h.calls.length === 0, JSON.stringify(h.calls));
	ok("and injects nothing", out === undefined);
}

{
	const h = harness(recall, () => ({ code: 1, stdout: "", stderr: "no index" }));
	await h.fire("session_start", { reason: "startup" });
	await h.fire("input", { text: "last time we hit this error, what did we do?", source: "interactive" });
	await new Promise((resolve) => setTimeout(resolve, 20));
	const out = await h.fire("before_agent_start", {
		messageType: "user",
		prompt: "last time we hit this error, what did we do?",
		systemPromptOptions: { sections: {} },
	});
	ok("a failing recall injects nothing", out === undefined);
}

console.log("\n== memory-brief: the badge says what is broken, and nothing else ==");

/** One `mem brief --json` payload, shaped like the real one. */
function briefPayload(options: { inbox?: number; contradicting?: number; alarm?: string | null }) {
	return {
		code: 0,
		stdout: JSON.stringify({
			cwd: REPO,
			repo: "dotfiles",
			text: "memory brief",
			inbox: { count: options.inbox ?? 0, oldest_days: null },
			distill: { contradicting: options.contradicting ?? 0 },
			nightly: { alarm: options.alarm ?? null },
		}),
		stderr: "",
	};
}

async function badge(options: { inbox?: number; contradicting?: number; alarm?: string | null }) {
	const h = harness(brief, () => briefPayload(options));
	await h.fire("session_start", { reason: "startup" });
	const last = h.statuses.at(-1);
	return last?.[1];
}

ok("a healthy night with an empty inbox shows nothing", (await badge({})) === undefined);
ok(
	"a failing night job shows first",
	(await badge({ inbox: 3, alarm: "fail" })) === "nightly fail · inbox 3",
);
ok("a stale night job says how stale", (await badge({ alarm: "5d" })) === "nightly 5d");
ok(
	"the clash count still rides along",
	(await badge({ inbox: 28, contradicting: 5 })) === "inbox 28 · 5 clash",
);
ok(
	"alarm and backlog share one line",
	(await badge({ inbox: 2, contradicting: 1, alarm: "3d" })) === "nightly 3d · inbox 2 · 1 clash",
);

/** Drive a session whose inbox count changes between the start and the turns. */
async function drain(options: { start: number; then: number; turns?: number }) {
	let call = 0;
	const h = harness(brief, () => briefPayload({ inbox: call++ === 0 ? options.start : options.then }));
	await h.fire("session_start", { reason: "startup" });
	for (let i = 0; i < (options.turns ?? 1); i += 1) await h.fire("turn_end", {});
	const event = { prompt: "hi", systemPromptOptions: { sections: {} as Record<string, string> } };
	await h.fire("before_agent_start", event);
	return { status: h.statuses.at(-1)?.[1], calls: h.calls.length, text: event.systemPromptOptions.sections.memory };
}

const drained = await drain({ start: 34, then: 0 });
ok("a drained inbox clears the badge mid-session", drained.status === undefined, String(drained.status));
ok("...after exactly one corrective `mem brief`", drained.calls === 2, String(drained.calls));
ok(
	"...and the injected text stays the session-start snapshot",
	drained.text === "memory brief",
	String(drained.text),
);

const quiet = await drain({ start: 0, then: 0 });
ok("an empty badge costs no extra call", quiet.calls === 1, String(quiet.calls));

const throttled = await drain({ start: 34, then: 34, turns: 3 });
ok("a badge that cannot be corrected is not re-polled", throttled.calls === 2, String(throttled.calls));
ok("...and it still reads the backlog", throttled.status === "inbox 34", String(throttled.status));

console.log("\n== permission-gate: activating rebuilds are allowed ==");

/** A ctx whose confirm dialog answers `answer` and records how often it was asked. */
function gateCtx(answer: "Yes" | "No" = "No") {
	const asked: string[] = [];
	return {
		cwd: REPO,
		hasUI: true,
		ui: {
			setStatus: () => {},
			select: async (title: string) => {
				asked.push(title);
				return answer;
			},
		},
		asked,
	};
}

async function gateRun(command: string, answer: "Yes" | "No" = "No") {
	const h = harness(gate);
	const ctx = gateCtx(answer);
	const result = await h.fire("tool_call", { toolName: "bash", input: { command } }, ctx);
	return { blocked: Boolean(result?.block), asked: ctx.asked.length };
}

ok("`nr` runs without a prompt", (await gateRun("nr")).asked === 0);
ok(
	"a remote nr runs too",
	(await gateRun("ssh sophrosyne \"fish -c 'nr'\"")).asked === 0,
);
ok("nixos-rebuild switch runs", (await gateRun("nixos-rebuild switch --flake .#sophrosyne")).asked === 0);
ok("rm -rf is still confirmed", (await gateRun("rm -rf /tmp/x")).asked === 1);
ok("...and answering No blocks it", (await gateRun("rm -rf /tmp/x", "No")).blocked === true);
ok("force-push is still confirmed", (await gateRun("git push -f origin main")).asked === 1);

console.log("\n== auto-compact: 100k, and never mid-task ==");

/** Drive one `agent_settled` with a chosen context size and mode. */
async function settled(options: {
	tokens: number;
	window?: number;
	mode?: string;
	aborted?: boolean;
	idle?: boolean;
}) {
	let compacted = 0;
	const h = harness(compact);
	await h.fire("agent_settled", { aborted: options.aborted ?? false }, {
		mode: options.mode ?? "tui",
		isIdle: () => options.idle ?? true,
		getContextUsage: () => ({ tokens: options.tokens, contextWindow: options.window ?? 1_000_000 }),
		compact: () => {
			compacted += 1;
		},
	});
	return compacted;
}

ok("a small context is left alone", (await settled({ tokens: 60_000 })) === 0);
ok("99k is still under the floor", (await settled({ tokens: 99_000 })) === 0);
ok("100k compacts", (await settled({ tokens: 100_000 })) === 1);
ok("the 1M window keeps the floor, not 10% of it", (await settled({ tokens: 120_000 })) === 1);
ok("a 128k window still uses 100k", (await settled({ tokens: 100_000, window: 128_000 })) === 1);
ok("a tiny window caps at 80% of itself", (await settled({ tokens: 63_000, window: 80_000 })) === 0);
ok("...and fires just above the cap", (await settled({ tokens: 65_000, window: 80_000 })) === 1);
ok("an aborted run is not compacted", (await settled({ tokens: 400_000, aborted: true })) === 0);
ok("a print run is not compacted", (await settled({ tokens: 400_000, mode: "print" })) === 0);
ok("a busy session is not compacted", (await settled({ tokens: 400_000, idle: false })) === 0);

console.log("\n== learnings-by-path: the entry that names the file you touched ==");

// A fixture corpus, not the real one: a hint test that depends on what this
// machine happens to have learned is a test that changes meaning every day.
const learnDir = mkdtempSync(join(tmpdir(), "learnings-"));
writeFileSync(
	join(learnDir, "2026-10-19-pipe-masks-exit-code.md"),
	"# Piping a command to `tail` hides the exit code\n\n`bin/mem` piped to `tail` reports success.\n",
);
writeFileSync(
	join(learnDir, "2026-12-04-doas-uses-the-last-matching-rule.md"),
	"# `doas` applies the last matching rule\n\n`.config/doas.conf` order matters.\n",
);
writeFileSync(join(learnDir, "README.md"), "# Learnings\n\n- a link\n");
process.env.MEM_LEARNINGS_DIR = learnDir;

const readOf = (path: string, isError = false) => ({
	toolName: "read",
	isError,
	input: { path },
	content: text("ok"),
});
const hintOf = (result: any) =>
	(result?.entries ?? []).find((entry: any) => entry.customType === "learnings-by-path");

{
	const h = harness(learningsByPath);
	await h.fire("session_start", {});
	await h.fire("tool_result", readOf(join(REPO, "bin/mem")));
	const hint = hintOf(await h.fire("turn_end", {}));
	ok("hints when an entry names the path", Boolean(hint));
	ok("quotes the entry's title", String(hint?.content).includes("Piping a command"));
	ok("invisibly", hint?.display === false);
	ok("and never asks for another turn", hint?.continue === undefined);

	const again = await h.fire("tool_result", readOf(join(REPO, "bin/mem")));
	ok("the same entry is not hinted twice", hintOf(await h.fire("turn_end", {})) === undefined, String(again));
}

{
	const h = harness(learningsByPath);
	await h.fire("session_start", {});
	await h.fire("tool_result", readOf(join(REPO, "bin/wifi_qrcode")));
	ok("an unrelated path says nothing", hintOf(await h.fire("turn_end", {})) === undefined);
}

{
	const h = harness(learningsByPath);
	await h.fire("session_start", {});
	await h.fire("tool_result", readOf(join(REPO, "bin/mem"), true));
	ok("a failed read says nothing", hintOf(await h.fire("turn_end", {})) === undefined);
}

{
	const h = harness(learningsByPath);
	await h.fire("session_start", {});
	await h.fire("tool_result", readOf("/tmp/elsewhere/mem"));
	ok("a path outside the repo says nothing", hintOf(await h.fire("turn_end", {})) === undefined);
}

{
	const h = harness(learningsByPath);
	await h.fire("session_start", {});
	await h.fire("tool_result", readOf(join(REPO, "docs/learnings/2026-10-19-pipe-masks-exit-code.md")));
	ok("reading a learnings entry does not hint at itself", hintOf(await h.fire("turn_end", {})) === undefined);
}

{
	// Four matching entries, one turn: the cap holds, and the overflow is queued
	// for the next turn rather than dropped.
	const many = mkdtempSync(join(tmpdir(), "learnings-many-"));
	for (let i = 0; i < 4; i += 1) {
		writeFileSync(join(many, `2026-01-0${i + 1}-trap-${i}.md`), `# Trap ${i}\n\n\`bin/mem\` again.\n`);
	}
	process.env.MEM_LEARNINGS_DIR = many;
	const h = harness(learningsByPath);
	await h.fire("session_start", {});
	await h.fire("tool_result", readOf(join(REPO, "bin/mem")));
	const first = hintOf(await h.fire("turn_end", {}));
	ok("caps at three entries per turn", (String(first?.content).match(/Trap \d/g) ?? []).length === 3);
	const second = hintOf(await h.fire("turn_end", {}));
	ok("queues the overflow for the next turn", (String(second?.content).match(/Trap \d/g) ?? []).length === 1);
	process.env.MEM_LEARNINGS_DIR = learnDir;
}


console.log("\n== failure-hint: the archive answers a failed call ==");

const priorJson = (fix: string | undefined, seen: boolean) =>
	JSON.stringify({
		class: "zsh: command not found: launcHtl",
		fixes: fix ? [{ rel: "docs/learnings/2026-12-04-emitted-commands.md", fix }] : [],
		seen: seen ? [{ anchor: "session://pi/abc#turn-3", when: "2026-12-04", hits: 2 }] : [],
	});
const priorWithSummary = (fix: string | undefined) =>
	JSON.stringify({
		class: "zsh: command not found: launcHtl",
		fixes: fix ? [{ rel: "docs/learnings/2026-12-04-emitted-commands.md", fix }] : [],
		summaries: [
			{
				heading: "What failed",
				text: "`launcHtl` printed `zsh: command not found: launcHtl` — the wrapper was on PATH only for login shells [turn-9].",
				when: "2026-12-01",
				anchor: "session://pi/sum1",
			},
		],
		seen: [],
	});
const failing = (message: string, toolName = "bash") => ({
	toolName,
	isError: true,
	input: { command: "launcHtl kickstart" },
	content: text(message),
});

{
	// OMP: the hint rides on the tool result, before the next provider request.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("emit the command to a file", true) }), { zod: {} });
	await h.fire("session_start", {});
	const out = await h.fire("tool_result", failing("zsh: command not found: launcHtl"));
	const context = String(out?.additionalContext ?? "");
	ok("injects on a failed call", context.includes("prior session hit"), context);
	ok("names the fix", context.includes("emit the command to a file"), context);
	ok("carries the doc to open", context.includes("docs/learnings/2026-12-04"), context);
	ok("carries the prior session anchor", context.includes("session://pi/abc"), context);
	ok("asks mem prior with the harness", h.calls[0]?.includes("--harness"), JSON.stringify(h.calls));
	ok("does not inject twice for one class", (await h.fire("tool_result", failing("zsh: command not found: launcHtl"))) === undefined);
	ok("the lookup is cached", h.calls.length === 1, JSON.stringify(h.calls));
}

{
	// pi: no additionalContext, so the hint is a custom message at turn_end.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("emit the command to a file", false) }));
	await h.fire("session_start", {});
	ok("pi injects nothing on the tool result", (await h.fire("tool_result", failing("zsh: command not found: launcHtl"))) === undefined);
	const out = await h.fire("turn_end", { entries: [] });
	ok("pi delivers it at turn_end", String(out?.entries?.at(-1)?.content ?? "").includes("prior session hit"));
	ok("and does not display it", out?.entries?.at(-1)?.display === false);
	ok("once per turn only", (await h.fire("turn_end", { entries: [] })) === undefined);
}

{
	// A search that found nothing is a result: no lookup at all.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("x", true) }), { zod: {} });
	await h.fire("session_start", {});
	ok("skips a search tool's exit 1", (await h.fire("tool_result", failing("exit code 1", "rg"))) === undefined);
	ok("and never calls mem", h.calls.length === 0, JSON.stringify(h.calls));
	ok("skips a silent negative exit", (await h.fire("tool_result", failing("exit code 141"))) === undefined);
}

{
	// Nothing prior: the hint must cost nothing.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson(undefined, false) }), { zod: {} });
	await h.fire("session_start", {});
	ok("injects nothing when the archive is silent", (await h.fire("tool_result", failing("zsh: command not found: launcHtl"))) === undefined);
	ok("but still asked once", h.calls.length === 1);
}

{
	// Four distinct failures: the cap holds at three.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("fix it", true) }), { zod: {} });
	await h.fire("session_start", {});
	const results = [];
	for (let i = 0; i < 4; i += 1) {
		results.push(await h.fire("tool_result", failing(`rg: unrecognized flag --nope${i}`)));
	}
	ok("caps injections per session", results.filter(Boolean).length === 3, String(results.filter(Boolean).length));
}

{
	// No curated entry: the prior session's own account is the answer, and it
	// says which section of the summary it came from.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorWithSummary(undefined) }), { zod: {} });
	await h.fire("session_start", {});
	const context = String((await h.fire("tool_result", failing("zsh: command not found: launcHtl")))?.additionalContext ?? "");
	ok("cites a session summary when no lesson fits", context.includes("session (What failed)"), context);
	ok("quotes what that session recorded", context.includes("wrapper was on PATH only for login shells"), context);
	ok("carries the summary's session", context.includes("session://pi/sum1"), context);
	ok("does not dress it as a fix", !context.includes("fix:"), context);
}

{
	// A settled fix and a session account for the same class: one answer only.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorWithSummary("emit the command to a file") }), { zod: {} });
	await h.fire("session_start", {});
	const context = String((await h.fire("tool_result", failing("zsh: command not found: launcHtl")))?.additionalContext ?? "");
	ok("the fix wins over the summary", context.includes("emit the command to a file") && !context.includes("session://pi/sum1"), context);
}

{
	// A failing test runner prints no tool prefix and exits 1: `FAIL` is the
	// line that names the class, and the gate must fire on it.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("fix the fixture", true) }), { zod: {} });
	await h.fire("session_start", {});
	const context = String((await h.fire("tool_result",
		failing("FAIL src/sum.test.ts\n  ● adds two numbers\n\n  expect(received).toBe(expected)\n\nTests: 1 failed, 2 passed")))?.additionalContext ?? "");
	ok("fires on a test runner's FAIL line", context.includes("prior session hit"), context);
	ok("asks mem once", h.calls.length === 1, JSON.stringify(h.calls));
}

{
	// A language error is a failure even though no tool name prefixes it.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("x", true) }), { zod: {} });
	await h.fire("session_start", {});
	const context = String((await h.fire("tool_result", failing("TypeError: cannot read properties of undefined")))?.additionalContext ?? "");
	ok("fires on a TypeError", context.includes("prior session hit"), context);
}

{
	// No banner at all: the last line is the verdict, so the key still exists.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("x", true) }), { zod: {} });
	await h.fire("session_start", {});
	const context = String((await h.fire("tool_result", failing("step 1\nstep 2\nmake: *** [all] Error 1")))?.additionalContext ?? "");
	ok("fires on a build with no banner line", context.includes("prior session hit"), context);
}

{
	// Every Python crash carries the same banner, so the key is the exception
	// it ends with: two crashes in one session are two classes.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("x", true) }), { zod: {} });
	await h.fire("session_start", {});
	const first = 'Traceback (most recent call last):\n  File "/tmp/x.py", line 3, in <module>\n    int("x")\nValueError: invalid literal for int() with base 10: \'x\'';
	const second = 'Traceback (most recent call last):\n  File "/tmp/y.py", line 1, in <module>\n    {}\nKeyError: \'k\'';
	const a = String((await h.fire("tool_result", failing(first)))?.additionalContext ?? "");
	const b = String((await h.fire("tool_result", failing(second)))?.additionalContext ?? "");
	ok("fires on a traceback", a.includes("prior session hit"), a);
	ok("classes each traceback by its exception", b.includes("prior session hit"), b);
	ok("asks mem once per exception", h.calls.length === 2, JSON.stringify(h.calls));
}

{
	// A negative exit with no error line is still a search's result: silence.
	const h = harness(failureHint, () => ({ code: 0, stdout: priorJson("x", true) }), { zod: {} });
	await h.fire("session_start", {});
	ok("stays silent on a bare exit 1", (await h.fire("tool_result", failing("exit code 1"))) === undefined);
	ok("and never calls mem", h.calls.length === 0, JSON.stringify(h.calls));
}

console.log(`\n== summarized: ${pass} passed, ${fail} failed ==\n`);
process.exit(fail === 0 ? 0 : 1);
