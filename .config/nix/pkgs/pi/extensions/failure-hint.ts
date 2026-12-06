/**
 * Failure hint — the archive answers a failed call before the model asks.
 *
 * Everything else in the store is open-loop: `memory-brief` is injected at
 * session start, before the model knows what it needs, and `recall` runs only
 * when the model thinks to ask. The one moment it is guaranteed to be looking
 * for an answer is a tool call that just failed — and until now that moment
 * produced an inbox line and nothing else.
 *
 * So: on a failed tool call, ask `mem prior` whether the archive already knows
 * this failure class, and put the fix in front of the model. That is the closed
 * loop: one hop, at the moment the search has value.
 *
 * Three decisions keep it from becoming noise:
 *   - a search that found nothing is not a failure (`rg`/`grep`/`fd` exit 1,
 *     `… | head` exits 141), and those are skipped outright;
 *   - one injection per failure class, at most MAX_PER_SESSION in total;
 *   - a miss injects nothing and costs nothing — no continuation, no request.
 *
 * Cost: one local subprocess (~130 ms, no network) per *distinct* failure per
 * session, cached. Read-only, and every failure is silent: a missing `mem`, no
 * index or a timeout all mean "no injected context".
 */

import type { ExtensionAPI, ExtensionContext, ToolResultEventResult } from "@earendil-works/pi-coding-agent";

const MEM_BIN = process.env.MEM_BIN ?? "mem";
/** `mem prior` is local and measured at 130 ms; this is the cold-disk ceiling. */
const TIMEOUT_MS = 900;
const MAX_PER_SESSION = 3;
const MAX_CHARS = 700;
/** The failure text handed to `mem prior`; it only reads the first error line. */
const MAX_QUERY = 4000;

/** Tools whose "nothing found" exit is a result, not a failure. */
const SEARCH_TOOLS: Record<string, true> = {
	grep: true,
	find: true,
	rg: true,
	fd: true,
	glob: true,
	ls: true,
};
const NEGATIVE_EXIT = new Set([1, 141]);
const EXIT = /(?:exited with code|exit code|exit status)\s+(\d+)/i;
/**
 * A line that *reports* a failure: a tool prefix (`rg: unrecognized flag`), a
 * language error (`TypeError:`, `panic:`, `Traceback`, `error[E0308]`), a test
 * runner's verdict (`FAIL`, `FAILED`, `npm ERR!`), or a stock phrase. Each
 * alternative is anchored, because a bare keyword scan would fire on a log that
 * merely discusses errors.
 */
const ERROR_LINE =
	/^(?!usage:)(?:[a-z][\w.+-]*:\s|Error:\s|[A-Z]\w*(?:Error|Exception):\s|Traceback \(most recent call last\)|panic:|FAIL(?:ED)?\b|npm ERR!|error\[[A-Z]\d+\]|Segmentation fault)|No such file or directory|Permission denied|command not found|operation not permitted|\b(?:unknown|unrecognized|invalid) (?:option|flag|argument)/im;

/** A traceback's banner: every Python crash carries it, so it is no class. */
const TRACEBACK = /^traceback \(most recent call last\):/i;
/** The line a traceback ends with — the exception, at column 0. */
const EXCEPTION_LINE = /^[A-Za-z_][\w.]*: \S/;

// OMP is a pi fork and loads this same file, but its sessions are archived
// under `omp`; a wrong harness would make `mem prior --session` exclude nothing.
const HARNESS = (process.env.PI_CONFIG_DIR ?? "").includes("omp") ? "omp" : "pi";

interface Fix {
	slug?: string;
	rel?: string;
	dated?: string;
	heading?: string;
	text?: string;
	fix?: string;
	symptom?: string;
}

interface Seen {
	harness?: string;
	session?: string;
	when?: string;
	hits?: number;
	anchor?: string;
}

interface Account {
	harness?: string;
	session?: string;
	when?: string;
	heading?: string;
	text?: string;
	anchor?: string;
}

interface Prior {
	class?: string;
	fixes?: Fix[];
	/** A prior session's own summary, cited only when no curated entry fits. */
	summaries?: Account[];
	seen?: Seen[];
}

function textOf(content: unknown): string {
	if (!Array.isArray(content)) return "";
	return content
		.map((block) => {
			if (block && typeof block === "object" && "type" in block) {
				const b = block as { type: string; text?: string };
				if (b.type === "text" && typeof b.text === "string") return b.text;
			}
			return "";
		})
		.join("\n");
}

/** Only ask when the text reports a failure the archive could recognise. */
function worthAsking(text: string): boolean {
	if (ERROR_LINE.test(text)) return true;
	const code = Number(EXIT.exec(text)?.[1]);
	// No error-shaped line and a negative exit: the output of a search that
	// found nothing. Nothing to look up.
	return !(Number.isFinite(code) && NEGATIVE_EXIT.has(code));
}

/**
 * A traceback names every Python crash with the same banner; the failure is
 * the exception line that ends it. Anything else is returned unchanged.
 */
function advancePastTraceback(lines: string[], line: string): string {
	if (!TRACEBACK.test(line)) return line;
	const at = lines.indexOf(line);
	for (let i = lines.length - 1; i > at; i -= 1) {
		if (EXCEPTION_LINE.test(lines[i])) return lines[i];
	}
	return line;
}

/**
 * The cache/dedupe key: the error line with what varies per occurrence
 * stripped. Two retries of the same broken command share one key, so one
 * lookup serves both.
 */
function signature(text: string): string {
	const lines = text.split("\n").map((l) => l.trim()).filter((l) => l.length > 0);
	// The class is the error line. When the output has no banner — a build that
	// prints `FAIL` and a diff, `make: *** … Error 1` — the last line is the
	// verdict, while the first is only the command that was run.
	const line = lines.find((l) => ERROR_LINE.test(l)) ?? lines[lines.length - 1] ?? "";
	return advancePastTraceback(lines, line)
		.toLowerCase()
		.replace(/(?:\/[\w.@+-]+){2,}/g, "<path>")
		.replace(/\b[0-9a-f]{8}-[0-9a-f-]{20,}\b/g, "<id>")
		.replace(/\b\d+\b/g, "<n>")
		.slice(0, 160);
}

function format(prior: Prior): string | undefined {
	const fixes = (prior.fixes ?? []).slice(0, 1);
	// `mem prior` already refuses to send both, but the hint must not cite two
	// answers for one failure even if it did: the settled fix wins.
	const accounts = fixes.length > 0 ? [] : (prior.summaries ?? []).slice(0, 1);
	const seen = (prior.seen ?? []).slice(0, 2);
	if (fixes.length === 0 && accounts.length === 0 && seen.length === 0) return undefined;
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

export default function (pi: ExtensionAPI) {
	// One lookup per failure class per session; `undefined` is a cached miss.
	const cache = new Map<string, Prior | undefined>();
	const injected = new Set<string>();
	let count = 0;
	let pending: string | undefined;

	// OMP exposes its schema builders on the extension API; pi does not. OMP's
	// `tool_result` accepts `additionalContext` and pi's does not, so pi's hint
	// rides on `turn_end` entries instead (same split as learning-nudge).
	const api: unknown = pi;
	const isOmp = api !== null && typeof api === "object" && "zod" in api;

	pi.on("session_start", async () => {
		cache.clear();
		injected.clear();
		count = 0;
		pending = undefined;
	});

	pi.on("tool_result", async (event, ctx) => {
		if (!event.isError) return;
		if (count >= MAX_PER_SESSION) return;
		if (SEARCH_TOOLS[event.toolName]) return;
		const text = textOf(event.content);
		if (!text || !worthAsking(text)) return;
		const key = signature(text);
		if (!key || injected.has(key)) return;

		let prior: Prior | undefined;
		if (cache.has(key)) {
			prior = cache.get(key);
		} else {
			try {
				const session = ctx.sessionManager?.getSessionId?.() ?? "";
				const args = ["prior", text.slice(0, MAX_QUERY), "--harness", HARNESS, "--json"];
				if (session) args.push("--session", session);
				const result = await pi.exec(MEM_BIN, args, {
					timeout: TIMEOUT_MS,
					signal: ctx.signal,
				});
				if (result.code === 0 && result.stdout.trim()) {
					const parsed = JSON.parse(result.stdout) as Prior;
					if (
						(parsed.fixes?.length ?? 0) > 0 ||
						(parsed.summaries?.length ?? 0) > 0 ||
						(parsed.seen?.length ?? 0) > 0
					) {
						prior = parsed;
					}
				}
			} catch {
				prior = undefined;
			}
			cache.set(key, prior);
		}
		if (!prior) return;
		const hint = format(prior);
		if (!hint) return;

		injected.add(key);
		count += 1;
		if (isOmp) {
			if (ctx.hasUI) ctx.ui.setStatus("hint", `prior ${count}`);
			// Delivered before the next provider request, so the model sees it
			// while the failure is still the thing it is working on.
			return { additionalContext: hint } as unknown as ToolResultEventResult;
		}
		pending = pending ? `${pending}\n\n${hint}` : hint;
	});

	pi.on("turn_end", async (event) => {
		if (!pending) return;
		const content = pending;
		pending = undefined;
		return {
			entries: [
				...(event.entries ?? []),
				{
					type: "custom_message",
					customType: "failure-hint",
					content,
					display: false,
				},
			],
		};
	});

	const clearStatus = async (_event: unknown, ctx: ExtensionContext) => {
		if (ctx.hasUI) ctx.ui.setStatus("hint", undefined);
	};

	pi.on("agent_settled", clearStatus);
	if (isOmp) pi.on("agent_end", clearStatus);
}
