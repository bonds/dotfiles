/**
 * Learnings by path — the lesson that already names the file you are editing.
 *
 * The session brief lists the newest eight learnings titles, which is a good
 * advertisement and a bad index: with ~70 entries and a new one every couple of
 * days, an entry from October is never in view for the session that needs it,
 * and `docs/learnings/2026-10-19-pipe-masks-exit-code.md` is exactly the thing
 * to have in mind while editing a script that pipes to `tail`.
 *
 * So this extension closes the other half of the loop: when a file is read or
 * edited inside a repository, it looks for entries whose text already names that
 * path (or a distinctive basename), and says so once per session per entry.
 *
 * Deliberate limits:
 *   - invisible (`display: false`), so it costs a line of context, not a turn
 *   - never `continue: true`: a hint must not cost a request
 *   - at most MAX_HINTS per turn, once per session per entry
 *   - the corpus is read once per session, and only when a matching path appears
 *   - fail-open: an unreadable directory or a non-repo cwd means no hint
 */

import { existsSync, readdirSync, readFileSync } from "node:fs";
import { dirname, join, relative, sep } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

/** Tools whose `input.path` is a file the agent is about to reason about. */
const PATH_TOOLS = new Set(["read", "edit", "write"]);
const MAX_HINTS = 3;
/** Below this a basename is a word, not an identifier: `nr`, `fish`, `make`. */
const MIN_BASENAME = 6;

interface Entry {
	slug: string;
	title: string;
	text: string;
}

function repoRoot(from: string): string | undefined {
	let dir = from;
	for (;;) {
		if (existsSync(join(dir, ".git"))) return dir;
		const parent = dirname(dir);
		if (parent === dir) return undefined;
		dir = parent;
	}
}

function loadLearnings(dir: string): Entry[] {
	if (!existsSync(dir)) return [];
	const entries: Entry[] = [];
	for (const name of readdirSync(dir)) {
		if (!name.endsWith(".md") || name === "README.md") continue;
		try {
			const text = readFileSync(join(dir, name), "utf8");
			const heading = (text.split("\n")[0] ?? "").replace(/^#\s*/, "").trim();
			entries.push({
				slug: name.replace(/\.md$/, ""),
				title: heading.slice(0, 110) || name.replace(/\.md$/, ""),
				text,
			});
		} catch {
			// A single unreadable entry must not cost the whole hint.
		}
	}
	return entries;
}

export default function (pi: ExtensionAPI) {
	let entries: Entry[] | undefined;
	let root: string | undefined;
	let pending: Entry[] = [];
	const shown = new Set<string>();

	pi.on("session_start", async () => {
		entries = undefined;
		root = undefined;
		pending = [];
		shown.clear();
	});

	pi.on("tool_result", async (event, ctx) => {
		if (event.isError) return;
		if (!PATH_TOOLS.has(event.toolName)) return;
		const raw = (event.input as { path?: unknown } | undefined)?.path;
		if (typeof raw !== "string" || !raw) return;

		root ??= repoRoot(ctx.cwd);
		if (!root) return;
		const abs = raw.startsWith("/") ? raw : join(ctx.cwd, raw);
		const rel = relative(root, abs).split(sep).join("/");
		// Outside the repo there is no learnings directory to speak of, and the
		// entries themselves are not what to read before editing one.
		if (rel.startsWith("..") || rel.startsWith("docs/learnings/")) return;

		entries ??= loadLearnings(
			process.env.MEM_LEARNINGS_DIR ?? join(root, "docs", "learnings"),
		);
		if (!entries.length) return;

		const base = abs.slice(abs.lastIndexOf("/") + 1);
		for (const entry of entries) {
			if (shown.has(entry.slug)) continue;
			if (pending.some((queued) => queued.slug === entry.slug)) continue;
			const names =
				entry.text.includes(rel) ||
				(base.length >= MIN_BASENAME && entry.text.includes(base));
			if (!names) continue;
			pending.push(entry);
		}
	});

	pi.on("turn_end", async (event) => {
		if (!pending.length) return;
		// Only what is actually emitted counts as shown: the rest stays queued for
		// the next turn rather than being silently dropped by the cap.
		const batch = pending.slice(0, MAX_HINTS);
		pending = pending.slice(batch.length);
		for (const entry of batch) shown.add(entry.slug);
		const content = [
			"docs/learnings already records something about the file just touched:",
			...batch.map((entry) => `  ${entry.slug} — ${entry.title}`),
			"Read it before changing the behaviour it describes; `mem why <slug>` traces its evidence.",
		].join("\n");
		return {
			entries: [
				...(event.entries ?? []),
				{
					type: "custom_message",
					customType: "learnings-by-path",
					content,
					display: false,
				},
			],
		};
	});
}
