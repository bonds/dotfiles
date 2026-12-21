/**
 * Learnings capture — write down surprises at the moment they happen.
 *
 * The failure mode this fixes: the moment a lesson exists (a tool call just
 * failed in a non-obvious way) is the moment the agent is least likely to
 * record it, because it is mid-debugging and distracted. `~/AGENTS.md` says
 * "log surprises next to the code" and `/learn` exists, but nothing catches
 * the surprise, so those instructions are aspirational.
 *
 * This extension appends a one-line candidate to `<agent-dir>/inbox.md` when a
 * tool call fails. `/distill` then clusters the inbox and promotes each item
 * up the ladder (AGENTS.md line -> skill -> hook -> automation).
 *
 * Deliberately cheap and dumb:
 *   - no model calls, no network, no judgment
 *   - capture immediately for "deliberate" failures (blocked by policy,
 *     permission denied, missing command); capture everything else only on
 *     its SECOND occurrence in a session, which filters out the noise of an
 *     agent probing paths that were never there
 *   - one line per distinct signature: the inbox is a set of unresolved
 *     lessons, not a log, so re-seeing the same error does not grow it
 *   - a silent exit 1 is a negative result, not a failure: `rg`, `grep`, `fd`
 *     and `diff` all report "nothing matched" that way, which is the normal
 *     outcome of a search. Capturing those filled the inbox with `(no output)`
 *     lines that also shared a single signature with every other silent
 *     failure, so a real one would dedupe away against search noise
 *   - rotates at 64 KiB so a forgotten inbox cannot grow without bound
 */

import { appendFile, mkdir, readFile, rename, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

// The inbox is shared with every other harness (see `mem`), so it lives in a
// neutral directory instead of pi's own agent dir. PI_CODING_AGENT_DIR no longer
// decides where it goes — one inbox, whoever captured the lesson.
// XDG_DATA_HOME by default, matching `mem` — the store is agent-neutral data.
const DATA_HOME = process.env.XDG_DATA_HOME ?? join(homedir(), ".local", "share");
const MEMORY_DIR = process.env.MEMORY_DIR ?? join(DATA_HOME, "agents", "memory");
const INBOX = join(MEMORY_DIR, "inbox.md");
const ROTATE_BYTES = 64 * 1024;
const MAX_SIGNATURE = 140;
// OMP is a pi fork and loads this same file, but its sessions are archived under
// `omp`; PI_CONFIG_DIR is the one thing the two wrappers differ on (omp.nix sets
// `.config/omp`, pi sets nothing). A wrong harness in an anchor is worse than
// none: `mem show` would look in a directory the session is not in.
const HARNESS = (process.env.PI_CONFIG_DIR ?? "").includes("omp") ? "omp" : "pi";

const HEADER = `# Learnings inbox

Candidates appended by every agent harness — pi and omp (\`learnings-capture\`
and \`corrections-capture\`), opencode and hermes hooks, or \`mem inbox add\` — when a
tool call failed, or when the user corrected the agent or stated a rule.

Run \`mem distill\` (or \`/distill\`) to cluster these and promote each one up the
ladder: AGENTS.md line -> skill -> hook/extension -> automation. Then empty this
file. Do not edit by hand: delete lines instead.
`;

/**
 * Failures worth recording on first sight: they are decisions, not accidents.
 * A blocked write, a denied sudo, or a missing binary will recur in exactly
 * the same shape until something above rung 1 of the ladder changes.
 */
const IMMEDIATE = [
	/refusing to modify/i,
	/not approved/i,
	/permission denied/i,
	/operation not permitted/i,
	/publickey/i,
	/command not found/i,
	/cannot find module/i,
	/is not a function/i,
	/unknown option/i,
	/invalid option/i,
];

interface Failure {
	/** Human-readable one-liner, kept close to the original wording. */
	display: string;
	/** Normalized text used for dedupe, lowercased. */
	key: string;
	/** The tool printed nothing but its exit banner. */
	silent: boolean;
	/** Exit code parsed out of that banner, when the tool reported one. */
	exitCode?: number;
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

/** Lines that carry no signal on their own: bash's own exit-code banner. */
const NOISE = [
	/^exit code \d+$/i,
	/^exit status \d+$/i,
	/^command exited with/i,
	/^\(no output\)$/i,
];

/** "Command exited with code 1" — the only signal a silent failure carries. */
const EXIT_CODE = /(?:exited with code|exit code|exit status)\s+(\d+)/i;

/**
 * A line that *reports* a failure, rather than merely mentioning one: a
 * `fatal: …` / `error: …` banner or a tool-name prefix (`rg: unrecognized
 * flag`, `ls: /x: No such file`). A bare keyword scan is not enough — a dump
 * of a file or a log contains "fail" and "error" in prose, and the line it
 * picks then names nothing (2026-10-24: "11: * tool call fails. …"). `usage:`
 * is excluded: it is the banner a bad invocation prints, never the reason.
 */
const ERROR_PREFIX = /^(?!usage:)[a-z][\w.+-]*:\s/i;
const ERROR_PHRASE =
	/No such file or directory|Permission denied|command not found|operation not permitted|\b(unknown|unrecognized|invalid) (option|flag|argument)/i;
/** Results, not lessons: 1 is a search that found nothing, 141 is `… | head` SIGPIPE. */
const NEGATIVE_EXIT = new Set([1, 141]);
/** The shell tool's "output was too large, read the file" placeholder is not the error. */
const PLACEHOLDER = /^\[no output; output file: /i;

function describe(raw: string): Failure {
	const exitCode = Number(EXIT_CODE.exec(raw)?.[1]);
	const allLines = raw
		.replace(/\x1b\[[0-9;]*m/g, "") // ANSI colors
		.split("\n")
		.map((line) => line.trim())
		.filter((line) => line.length > 0);
	const sawPlaceholder = allLines.some((line) => PLACEHOLDER.test(line));
	const lines = allLines.filter(
		(line) => !NOISE.some((pattern) => pattern.test(line)) && !PLACEHOLDER.test(line),
	);

	// Prefer a line that reports the failure. If none does, a negative exit
	// means the output is the result of a search — the first line of a dump
	// names nothing, so record nothing at all. A placeholder with no other
	// error line is a dead end, not a lesson.
	const errorLine = lines.find((line) => ERROR_PREFIX.test(line) || ERROR_PHRASE.test(line));
	if (!errorLine && sawPlaceholder) return { display: "", key: "", silent: true };
	const chosen =
		errorLine ??
		(exitCode !== undefined && NEGATIVE_EXIT.has(exitCode) ? undefined : lines[0]);
	const silent = chosen === undefined;
	// Carry the exit code into the signature when there is no text: otherwise
	// every silent failure — a denied operation, a failed assertion, a missing
	// remote — normalizes to the same `(no output)` key and only one of them
	// ever survives dedupe.
	const display = (
		silent ? `(no output${Number.isFinite(exitCode) ? `, exit ${exitCode}` : ""})` : chosen
	).slice(0, MAX_SIGNATURE);
	const key = display
		.replace(/(?:\/[\w.@+-]+){2,}/g, "<path>") // absolute paths
		.replace(/\b[0-9a-f]{8}-[0-9a-f-]{20,}\b/gi, "<id>")
		.replace(/\b0x[0-9a-f]+\b/gi, "<addr>")
		.replace(/\s+/g, " ")
		.toLowerCase();
	return { display, key, silent, exitCode: Number.isFinite(exitCode) ? exitCode : undefined };
}

/** FNV-1a; only used to tag a line so later sessions can dedupe against it. */
function hash(input: string): string {
	let h = 0x811c9dc5;
	for (let i = 0; i < input.length; i++) {
		h ^= input.charCodeAt(i);
		h = Math.imul(h, 0x01000193) >>> 0;
	}
	return h.toString(16).padStart(8, "0");
}

function stamp(): string {
	const now = new Date();
	const pad = (n: number) => String(n).padStart(2, "0");
	return `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())} ${pad(now.getHours())}:${pad(now.getMinutes())}`;
}

function shortPath(path: string): string {
	const home = homedir();
	return path.startsWith(home) ? `~${path.slice(home.length)}` : path;
}

/** Read the inbox, rotating it first if it has grown too large. */
async function readInbox(): Promise<string> {
	try {
		const info = await stat(INBOX);
		if (info.size > ROTATE_BYTES) {
			await rename(INBOX, `${INBOX}.1`).catch(() => undefined);
			return "";
		}
		return await readFile(INBOX, "utf8");
	} catch {
		return "";
	}
}

async function record(
	failure: Failure,
	toolName: string,
	count: number,
	ctx: ExtensionContext,
): Promise<void> {
	const tag = `<!--k:${hash(failure.key)}-->`;
	const existing = await readInbox();
	if (existing.includes(tag)) return; // already an unresolved candidate

	await mkdir(MEMORY_DIR, { recursive: true });
	const sessionId = ctx.sessionManager.getSessionId();
	// The full id and the harness: this line is a pointer, and `mem why` follows
	// it into the archive. The old eight-character prefix matched nothing, so a
	// candidate could only be re-found by searching for its words again.
	const anchor = sessionId ? ` — session://${HARNESS}/${sessionId}` : "";
	const times = count > 1 ? ` x${count}` : "";
	const line = `- [${stamp()}] \`${toolName}\`${times} — ${failure.display} — ${shortPath(ctx.cwd)}${anchor} ${tag}\n`;

	// Append only the new line: `existing` is read to dedupe, not to rewrite.
	const separator = existing.length > 0 ? (existing.endsWith("\n") ? "" : "\n") : `${HEADER}\n`;
	await appendFile(INBOX, separator + line, "utf8");

	if (ctx.hasUI) {
		ctx.ui.notify(`inbox: ${failure.display}`, "info");
	}
}

export default function (pi: ExtensionAPI) {
	// Signatures seen in THIS session, so the two-strike rule is session-local.
	const counts = new Map<string, number>();

	pi.on("session_start", async () => {
		counts.clear();
	});

	pi.on("tool_result", async (event, ctx) => {
		if (!event.isError) return;

		const failure = describe(textOf(event.content));
		if (failure.key.length === 0) return;

		// Nothing matched is a result, not a lesson. Agents search for strings
		// that are not there constantly (`rg`/`grep` exit 1, `fd` and `diff`
		// too, and `… | head` exits 141 on SIGPIPE), so this is the single
		// biggest source of inbox noise.
		if (failure.silent && NEGATIVE_EXIT.has(failure.exitCode ?? -1)) return;

		const seen = (counts.get(failure.key) ?? 0) + 1;
		counts.set(failure.key, seen);

		const deliberate = IMMEDIATE.some((pattern) => pattern.test(failure.display));
		if (!deliberate && seen < 2) return;

		// Never let bookkeeping break the run.
		try {
			await record(failure, event.toolName, seen, ctx);
		} catch {
			return;
		}
	});
}
