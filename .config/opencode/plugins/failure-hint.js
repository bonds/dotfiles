// Memory hint for OpenCode — put the archive's answer to a failed tool call in
// front of the model before its next request.
//
// V2 has no hook that rewrites a tool result, but it has two that together are
// the same thing: `tool.execute.after` sees the failure (a shell command that
// exits non-zero *completes* in V2, with the code in `result.metadata.exit`),
// and `session.hook("context")` can append a user message at the end of the
// outgoing request's `messages`. One computes, the other attaches, exactly once.
//
// Append to `messages`, never to `system`: the system prompt is the cached
// prefix, so touching it re-bills the whole context as uncached input on the
// next request (measured 2026-12-19: one hint at 158k context cost $0.0157,
// the same one-shot flip Pi's turn_end custom_message avoids). Appended at the
// end, only the hint itself is uncached.
//
// Gated like the pi/omp extension, because recall costs a subprocess and a hint
// costs attention: one lookup per failure class per session, three per session,
// none for a search that found nothing (`rg` exit 1, `| head` exit 141), and a
// miss injects nothing at all.

import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";

const MEM = process.env.MEM_BIN ?? join(homedir(), "bin", "mem");
const MAX_PER_SESSION = 3;
const MAX_QUERY = 4000;
const MAX_CHARS = 1200;
const TIMEOUT_MS = 1500;

// A search that found nothing is a result, not a failure.
const SEARCH_TOOLS = { grep: 1, glob: 1, rg: 1, find: 1, fd: 1, ag: 1, ack: 1, search: 1 };
const NEGATIVE_EXIT = new Set([1, 141]);

// A line that reports a failure rather than mentioning one: a tool-name prefix
// (`rg: unrecognized flag`), a language error (`TypeError:`), a test runner's
// verdict (`FAIL`, `FAILED`, `npm ERR!`), or a stock phrase.
const ERROR_LINE =
	/^[a-z][\w.+-]*:\s|fatal:|error:|Error:|panic:|Traceback|Exception|No such file|Permission denied|command not found|operation not permitted|unrecognized|invalid option|unknown option|FAIL(?:ED)?\b|npm ERR!|error\[[A-Z]\d+\]/m;
// A traceback's banner is the same for every Python crash; the failure is the
// exception line it ends with.
const TRACEBACK = /^traceback \(most recent call last\):/i;
const EXCEPTION_LINE = /^[A-Za-z_][\w.]*: \S/;
const EXIT = /exit(?:ed)?(?: with)?(?: code)?[:= ]+(-?\d+)/i;

function textOf(result) {
	if (!result) return "";
	if (typeof result === "string") {
		// A tool result can arrive as a JSON string; its `output` is the text.
		if (result.trimStart().startsWith("{")) {
			try {
				return textOf(JSON.parse(result));
			} catch {
				return result;
			}
		}
		return result;
	}
	// A shell result nests its text twice: `{output: {exitCode, output}, content: [...]}`.
	if (typeof result.output === "string") return textOf(result.output);
	if (result.output && typeof result.output.output === "string") return textOf(result.output.output);
	if (Array.isArray(result.content)) {
		return result.content
			.map((block) => (block && block.type === "text" && typeof block.text === "string" ? block.text : ""))
			.join("\n");
	}
	if (typeof result.content === "string") return result.content;
	return "";
}

/** The line that reports the failure, or "" when the output has no failure. */
function failureLine(text, exit) {
	const cleaned = String(text ?? "").replace(/\x1b\[[0-9;]*m/g, "");
	const lines = cleaned
		.split("\n")
		.map((line) => line.trim())
		.filter((line) => line.length > 0);
	const errorLine = lines.find((line) => ERROR_LINE.test(line));
	if (errorLine) {
		const at = lines.indexOf(errorLine);
		if (TRACEBACK.test(errorLine)) {
			for (let i = lines.length - 1; i > at; i -= 1) {
				if (EXCEPTION_LINE.test(lines[i])) return lines[i];
			}
		}
		return errorLine;
	}
	// Nothing error-shaped: on a negative exit the output is a search's result.
	if (Number.isFinite(exit) && NEGATIVE_EXIT.has(exit)) return "";
	return lines[0] ?? "";
}

/** The cache/dedupe key: the error line minus what varies per occurrence. */
function signature(text) {
	return String(text ?? "")
		.toLowerCase()
		.replace(/(?:\/[\w.@+-]+){2,}/g, "<path>")
		.replace(/\b[0-9a-f]{8}-[0-9a-f-]{20,}\b/g, "<id>")
		.replace(/\b\d+\b/g, "<n>")
		.slice(0, 160);
}

function format(prior) {
	const fixes = (prior?.fixes ?? []).slice(0, 1);
	const accounts = fixes.length > 0 ? [] : (prior?.summaries ?? []).slice(0, 1);
	const seen = (prior?.seen ?? []).slice(0, 2);
	if (fixes.length === 0 && accounts.length === 0 && seen.length === 0) return "";
	const lines = [
		`A prior session hit this same failure ("${(prior.class ?? "").slice(0, 100)}").`,
		"From the memory archive — verify before trusting it:",
	];
	for (const fix of fixes) {
		const body = (fix.fix ?? fix.symptom ?? fix.text ?? "").replace(/\s+/g, " ").slice(0, 320);
		if (body) lines.push(`  fix: ${body}`);
		if (fix.rel) lines.push(`       (${fix.rel})`);
	}
	for (const hit of accounts) {
		const body = (hit.text ?? "").replace(/\s+/g, " ").slice(0, 320);
		if (!body) continue;
		lines.push(`  session${hit.heading ? ` (${hit.heading})` : ""}: ${body}`);
		if (hit.anchor) lines.push(`       (${hit.anchor})`);
	}
	for (const hit of seen) {
		const times = hit.hits && hit.hits > 1 ? ` ${hit.hits}x` : "";
		lines.push(`  seen${times}${hit.when ? `, last ${hit.when}` : ""} — ${hit.anchor}`);
	}
	lines.push("Open one with `mem show <anchor>`; `recall` searches further.");
	return lines.join("\n").slice(0, MAX_CHARS);
}

function lookup(line, sessionID) {
	return new Promise((resolve) => {
		const args = ["prior", line.slice(0, MAX_QUERY), "--harness", "opencode", "--json"];
		if (sessionID) args.push("--session", String(sessionID));
		try {
			execFile(MEM, args, { timeout: TIMEOUT_MS }, (error, stdout) => {
				if (error) return resolve(undefined);
				try {
					const parsed = JSON.parse(String(stdout));
					const useful =
						(parsed.fixes?.length ?? 0) > 0 ||
						(parsed.summaries?.length ?? 0) > 0 ||
						(parsed.seen?.length ?? 0) > 0;
					resolve(useful ? parsed : undefined);
				} catch {
					resolve(undefined);
				}
			});
		} catch {
			resolve(undefined);
		}
	});
}

export default {
	id: "failure-hint",

	setup(ctx) {
		// Per session: how many hints went out, which classes were answered, the
		// lookups already paid for (a miss is cached too), and hints waiting for
		// the next request to carry them.
		const sessions = new Map();
		const state = (id) => {
			const key = String(id || "");
			if (!sessions.has(key)) {
				sessions.set(key, { count: 0, injected: new Set(), cache: new Map(), pending: [] });
				if (sessions.size > 64) sessions.delete(sessions.keys().next().value);
			}
			return sessions.get(key);
		};

		// The failure is seen here; the hint is computed now so the next request
		// can carry it without waiting.
		void ctx.tool.hook("execute.after", async (event) => {
			const exit = event?.result?.metadata?.exit;
			let line = "";
			if (event?.status === "error") {
				line = failureLine(textOf(event.error) || event?.error?.message || textOf(event.result), exit);
			} else if (typeof exit === "number" && exit !== 0) {
				if (SEARCH_TOOLS[event?.tool]) return;
				line = failureLine(textOf(event.result), exit);
			} else {
				return;
			}
			if (!line) return;
			const st = state(event?.sessionID);
			if (st.count >= MAX_PER_SESSION) return;
			const key = signature(line);
			if (!key || st.injected.has(key)) return;
			let prior;
			if (st.cache.has(key)) {
				prior = st.cache.get(key);
			} else {
				prior = await lookup(line, event?.sessionID);
				st.cache.set(key, prior);
			}
			if (!prior) return;
			const hint = format(prior);
			if (!hint) return;
			st.injected.add(key);
			st.count += 1;
			st.pending.push(hint);
		});

		// The next request carries it, once, as a user message at the end of the
		// conversation. It is not persisted history, and because it lands after
		// the cached prefix only the hint itself is billed uncached.
		void ctx.session.hook("context", (event) => {
			const st = sessions.get(String(event?.sessionID || ""));
			if (!st || st.pending.length === 0) return;
			const hint = st.pending.shift();
			if (!Array.isArray(event.messages)) return;
			event.messages.push({
				role: "user",
				content: [{ type: "text", text: hint }],
			});
		});
	},
};
