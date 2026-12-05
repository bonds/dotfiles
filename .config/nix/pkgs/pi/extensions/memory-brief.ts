/**
 * Memory brief — put what this repository already knows into the prompt.
 *
 * The failure mode this fixes: every session starts from zero. `~/AGENTS.md`
 * says "read `DECISIONS.md` before proposing to change one" and "log surprises
 * next to the code", but nothing tells the model that 44 learnings already
 * exist for this repo, what they are about, or that 28 inbox candidates are
 * waiting to be distilled. So it re-derives, or re-litigates, what the last
 * forty sessions already settled.
 *
 * The fix is one `mem brief` call per session, injected as a `<memory>` prompt
 * section. Pi diffs prompt sections and patches only what changed, so an
 * unchanged brief costs nothing after the first run — and `mem brief` is local
 * and deterministic (counts and titles off disk, no network, no archive scan),
 * which is what makes it safe to run on every session start.
 *
 * Deliberately a snapshot: the brief is taken when the session starts and does
 * not follow captures made during it. A brief that shifted mid-session would
 * rewrite the system prompt for no new information.
 *
 * The footer shows the inbox backlog (`ctx.ui.setStatus`) so a growing inbox is
 * visible rather than a surprise at the next distill.
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

/** `mem` is on PATH via home-manager; MEM_BIN overrides it for a checkout. */
const MEM_BIN = process.env.MEM_BIN ?? "mem";
/** Generous for a command that reads four small files; a hang must not block the run. */
const TIMEOUT_MS = 2500;
/** How often a visible badge may be re-checked; `mem brief` is ~120 ms and local. */
const REFRESH_MS = 30_000;
const STATUS_KEY = "memory";

interface Brief {
	/** The working directory this brief describes; a stale one is not reused. */
	cwd: string;
	/** The text injected into the prompt, already budgeted by `mem`. */
	text: string;
	inbox: number;
	/** Candidates that look like they contradict a rule that already exists. */
	contradicting: number;
	/** `fail` or `Nd` when the night job broke or stopped; null when healthy. */
	alarm: string | null;
	repo: string | null;
}

function parse(raw: string, cwd: string): Brief | undefined {
	const data = JSON.parse(raw) as {
		text?: unknown;
		repo?: unknown;
		inbox?: { count?: unknown };
		distill?: { contradicting?: unknown };
		nightly?: { alarm?: unknown };
	};
	if (typeof data.text !== "string" || data.text.trim() === "") return undefined;
	return {
		cwd,
		text: data.text.trim(),
		inbox: typeof data.inbox?.count === "number" ? data.inbox.count : 0,
		contradicting:
			typeof data.distill?.contradicting === "number" ? data.distill.contradicting : 0,
		// `mem` owns the threshold and the wording; this only decides to show it.
		alarm: typeof data.nightly?.alarm === "string" ? data.nightly.alarm : null,
		repo: typeof data.repo === "string" ? data.repo : null,
	};
}

/**
 * The footer badge. "28" alone reads as somebody else's problem; the count that
 * makes a backlog actionable is the one the audit already computed, so show it
 * when it is not zero.
 *
 * A broken night job comes first, because it is the only entry here that means
 * the rest of this block may be out of date. On a healthy day with an empty
 * inbox the badge is absent altogether — the status row costs no space unless
 * there is something to say.
 */
function statusOf(brief: Brief | undefined): string | undefined {
	if (!brief) return undefined;
	const parts: string[] = [];
	if (brief.alarm) parts.push(`nightly ${brief.alarm}`);
	if (brief.inbox > 0) {
		const clash = brief.contradicting > 0 ? ` · ${brief.contradicting} clash` : "";
		parts.push(`inbox ${brief.inbox}${clash}`);
	}
	return parts.length > 0 ? parts.join(" · ") : undefined;
}

export default function (pi: ExtensionAPI) {
	let brief: Brief | undefined;
	let pending: Promise<Brief | undefined> | undefined;
	let pendingFor: string | undefined;
	let lastRefresh = 0;

	/**
	 * The brief for this working directory, loading it at most once. Never
	 * throws: a missing `mem` or a slow disk must not break a run, it just
	 * means no injected context.
	 */
	const ensure = async (ctx: ExtensionContext): Promise<Brief | undefined> => {
		if (brief && brief.cwd === ctx.cwd) return brief;
		if (!pending || pendingFor !== ctx.cwd) {
			pendingFor = ctx.cwd;
			pending = (async () => {
				try {
					const result = await pi.exec(
						MEM_BIN,
						["brief", "--cwd", ctx.cwd, "--json"],
						{ timeout: TIMEOUT_MS, signal: ctx.signal },
					);
					if (result.code !== 0) return undefined;
					return parse(result.stdout, ctx.cwd);
				} catch {
					return undefined;
				}
			})().then((loaded) => {
				if (loaded) brief = loaded;
				if (ctx.hasUI) ctx.ui.setStatus(STATUS_KEY, statusOf(loaded));
				return loaded;
			});
		}
		return pending;
	};

	/**
	 * Correct the badge without touching the injected text. The snapshot rule
	 * applies to the prompt, not to the status row: an inbox drained by `mem
	 * distill` mid-session leaves a count that is no longer true, and a badge
	 * nobody can trust is worse than no badge. Only the three counts are
	 * updated, so `<memory>` keeps the session-start text.
	 *
	 * Free when there is nothing to correct (no badge = no call), and throttled
	 * otherwise, so a drained inbox costs one `mem brief` and then stops.
	 */
	const refresh = async (ctx: ExtensionContext): Promise<void> => {
		if (!brief || statusOf(brief) === undefined) return;
		if (Date.now() - lastRefresh < REFRESH_MS) return;
		lastRefresh = Date.now();
		try {
			const result = await pi.exec(MEM_BIN, ["brief", "--cwd", ctx.cwd, "--json"], {
				timeout: TIMEOUT_MS,
				signal: ctx.signal,
			});
			if (result.code !== 0) return;
			const fresh = parse(result.stdout, ctx.cwd);
			if (!fresh) return;
			brief.inbox = fresh.inbox;
			brief.contradicting = fresh.contradicting;
			brief.alarm = fresh.alarm;
			if (ctx.hasUI) ctx.ui.setStatus(STATUS_KEY, statusOf(brief));
		} catch {
			// A badge that cannot be corrected is not worth a failed turn.
		}
	};

	pi.on("session_start", async (_event, ctx) => {
		// A new session gets a fresh snapshot: captures from the last one may
		// have changed the inbox count.
		brief = undefined;
		pending = undefined;
		pendingFor = undefined;
		lastRefresh = 0;
		void ensure(ctx);
	});

	pi.on("turn_end", async (_event, ctx) => {
		await refresh(ctx);
	});

	pi.on("before_agent_start", async (event, ctx) => {
		const loaded = await ensure(ctx);
		if (!loaded) return;
		// OMP (a pi fork) passes the prompt as a section array and expects the
		// replacement array back; pi passes a rendered string plus mutable
		// sections. The host types describe pi only, so this one boundary cast
		// carries the fork's shape.
		const current: unknown = event.systemPrompt;
		if (Array.isArray(current)) {
			const sections = current.filter((section): section is string => typeof section === "string");
			// pi renders the section as `<memory>…</memory>`; OMP takes the text
			// verbatim, so name it here for the same noticeability.
			return { systemPrompt: [...sections, `<memory>\n${loaded.text}\n</memory>`] } as unknown as {
				systemPrompt: string;
			};
		}
		// Mutating the collection is the documented way to add a section: pi
		// renders it as <memory>…</memory> and patches only what changed.
		event.systemPromptOptions.sections.memory = loaded.text;
	});
}
