/**
 * Permission Gate — confirm dangerous shell commands.
 *
 * Based on pi's examples/extensions/permission-gate.ts, extended with the
 * commands this setup actually uses:
 *   - `doas` (sophrosyne's privilege escalation; `sudo` is rare here)
 *   - forced pushes (AGENTS.md forbids them on any remote)
 *   - destructive disk operations
 *
 * Activating rebuilds are deliberately NOT gated: agents run `nr` themselves,
 * including the switch (AGENTS.md → Conventions). Osaurus is the exception and
 * not because of a rule — its own sandbox blocks the switch, so it asks Scott.
 *
 * Non-interactive runs block by default rather than silently proceeding.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const dangerous: { pattern: RegExp; unless?: RegExp; why: string }[] = [
	{ pattern: /\brm\s+(-[a-z]*r[a-z]*|--recursive|--no-preserve-root)/i, why: "recursive delete" },
	{
		pattern: /\b(sudo|doas)\b/i,
		// The noPass doas commands agents use routinely (see AGENTS.md → doas).
		unless: /\bdoas\s+\S*\/?(systemctl|journalctl)\b/,
		why: "privilege escalation",
	},
	{ pattern: /\b(chmod|chown)\b.*\b777\b/i, why: "world-writable permissions" },
	{ pattern: /\bgit\s+push\b.*(\s-f\b|--force)/i, why: "forced push (forbidden on every remote here)" },
	{ pattern: /\b(mkfs(\.\w+)?|dd\s+if=|diskutil\s+(erase|reformat))\b/i, why: "destructive disk operation" },
];

export default function (pi: ExtensionAPI) {
	pi.on("tool_call", async (event, ctx) => {
		if (event.toolName !== "bash") return undefined;

		const command = event.input.command as string;
		const hit = dangerous.find(
			({ pattern, unless }) => pattern.test(command) && !unless?.test(command),
		);
		if (!hit) return undefined;

		if (!ctx.hasUI) {
			return {
				block: true,
				reason: `Blocked (${hit.why}) with no UI to confirm: ${command}`,
			};
		}

		const choice = await ctx.ui.select(
			`⚠️ Dangerous command (${hit.why}):\n\n  ${command}\n\nAllow?`,
			["Yes", "No"],
		);

		if (choice !== "Yes") {
			return { block: true, reason: `Blocked by user: ${hit.why}` };
		}

		return undefined;
	});
}
