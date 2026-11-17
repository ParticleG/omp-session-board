// omp extension: `/board` turns status tracking on or off for the current
// session; tracked sessions publish their state file every turn (see
// docs/contract.md). Only the main session is tracked; subagents and advisors
// share this module but are ignored.

import * as path from "node:path";
import type { Entry } from "./delta";
import type { Baseline } from "./done";
import { createOmpRunner } from "./omp-runner";
import { boardPaths, boardRoot, writerFile } from "./store";
import { type Persisted, type SessionMeta, Tracker } from "./tracker";

const STATE_ENTRY = "omp-session-board.tracking";
const HEARTBEAT_MS = 30_000;
const DEFAULT_MODEL = process.env.OMP_SESSION_BOARD_MODEL || "@smol";

// The slice of omp's extension API this extension uses (docs: omp://extensions.md).
interface SessionManagerView {
	getSessionId(): string;
	getSessionFile(): string | undefined;
	getSessionName(): string | undefined;
	getCwd(): string;
	getBranch(): Entry[];
}

interface Ctx {
	cwd: string;
	agent?: { kind: "main" | "sub" };
	sessionManager: SessionManagerView;
	models: { resolve(spec: string): unknown };
	modelRegistry: unknown;
	ui: { notify(message: string, level?: "info" | "warning" | "error"): void };
	setInterval(fn: () => unknown, ms: number): unknown;
	clearTimer(handle: unknown): void;
}

interface InputEvent {
	text: string;
	source: string;
}

interface Pi {
	on(event: string, handler: (event: never, ctx: Ctx) => unknown): void;
	registerCommand(
		name: string,
		options: {
			description: string;
			getArgumentCompletions?: (prefix: string) => { value: string; label: string; description?: string }[] | null;
			handler: (args: string, ctx: Ctx) => Promise<void>;
		},
	): void;
	appendEntry(customType: string, data: unknown): void;
	logger: { warn(message: string, meta?: unknown): void; debug(message: string, meta?: unknown): void };
}

const stringOrNull = (v: unknown): v is string | null => v === null || typeof v === "string";

function parseBaseline(value: unknown): Baseline | null {
	if (typeof value !== "object" || value === null) return null;
	if (!("repo" in value) || !("head" in value) || !("untracked" in value)) return null;
	const { repo, head, untracked } = value;
	const snapshot = "snapshot" in value ? value.snapshot : null;
	if (!stringOrNull(repo) || !stringOrNull(head) || !stringOrNull(snapshot) || !Array.isArray(untracked)) return null;
	return { repo, head, snapshot, untracked: untracked.filter(u => typeof u === "string") };
}

/** The latest tracking settings recorded in the session branch. */
function restorePersisted(branch: readonly Entry[]): Persisted | null {
	for (let i = branch.length - 1; i >= 0; i--) {
		const entry = branch[i];
		if (entry?.type !== "custom" || entry.customType !== STATE_ENTRY) continue;
		const data = entry.data;
		if (typeof data !== "object" || data === null || !("enabled" in data) || !("model" in data) || !("baseline" in data)) {
			return null;
		}
		const baseline = parseBaseline(data.baseline);
		if (typeof data.enabled !== "boolean" || typeof data.model !== "string" || baseline === null) return null;
		return { enabled: data.enabled, model: data.model, baseline };
	}
	return null;
}

function ternPane(): number | null {
	const pane = Number(process.env.TERN_PANE);
	return Number.isSafeInteger(pane) ? pane : null;
}

export default function sessionBoard(pi: Pi): void {
	const paths = boardPaths(boardRoot());
	let tracker: Tracker | null = null;
	let heartbeat: { ctx: Ctx; handle: unknown } | null = null;
	let runOpen = false;

	const log = (message: string) => pi.logger.warn(`[session-board] ${message}`);

	function metaOf(ctx: Ctx): SessionMeta {
		const sm = ctx.sessionManager;
		const cwd = sm.getCwd();
		return {
			sessionId: sm.getSessionId(),
			title: sm.getSessionName() || path.basename(cwd),
			cwd,
			sessionFile: sm.getSessionFile() ?? null,
			pid: process.pid,
			pane: ternPane(),
		};
	}

	async function attach(ctx: Ctx): Promise<void> {
		if (ctx.agent && ctx.agent.kind !== "main") return;
		await detach();
		const meta = metaOf(ctx);
		tracker = new Tracker(
			{
				paths,
				now: () => new Date().toISOString(),
				branch: () => ctx.sessionManager.getBranch(),
				createRunner: (model, sessionId) =>
					createOmpRunner(ctx, model, sessionId, writerFile(paths, sessionId), paths.writers),
				persist: p => pi.appendEntry(STATE_ENTRY, p),
				log,
			},
			meta,
			restorePersisted(ctx.sessionManager.getBranch()),
		);
		await tracker.resume();
		heartbeat = { ctx, handle: ctx.setInterval(() => tracker?.heartbeat(), HEARTBEAT_MS) };
	}

	async function detach(): Promise<void> {
		if (heartbeat) heartbeat.ctx.clearTimer(heartbeat.handle);
		heartbeat = null;
		const old = tracker;
		tracker = null;
		runOpen = false;
		if (old) await old.shutdown();
	}

	async function endRun(): Promise<void> {
		if (!runOpen) return;
		runOpen = false;
		await tracker?.onRunEnd();
	}

	pi.on("session_start", (_event: never, ctx: Ctx) => attach(ctx));
	pi.on("session_switch", (_event: never, ctx: Ctx) => attach(ctx));
	pi.on("session_shutdown", () => detach());

	pi.on("input", (event: InputEvent) => {
		if (event.source === "extension") return;
		return tracker?.onInput(event.text);
	});

	pi.on("agent_start", () => {
		runOpen = true;
	});
	// session_stop is awaited before the run settles; agent_end covers runs that
	// end without it (an interrupt).
	pi.on("session_stop", () => endRun());
	pi.on("agent_end", () => endRun());

	pi.registerCommand("board", {
		description: "Track this session on the session board: /board [on [model]|off|status|model <selector>]",
		getArgumentCompletions: prefix =>
			[
				{ value: "on", label: "on", description: "Track this session (optional writer model)" },
				{ value: "off", label: "off", description: "Stop tracking this session" },
				{ value: "status", label: "status", description: "Show tracking and writer state" },
				{ value: "model", label: "model", description: "Set the writer model (e.g. @smol:high)" },
			].filter(item => item.value.startsWith(prefix.trim())),
		handler: async (args, ctx) => {
			if (!tracker) await attach(ctx);
			const t = tracker;
			if (!t) {
				ctx.ui.notify("The session board tracks the main session only.", "warning");
				return;
			}
			const [verb = "", ...rest] = args.trim().split(/\s+/).filter(Boolean);
			const arg = rest.join(" ");
			const action = verb === "" ? (t.enabled ? "off" : "on") : verb;
			switch (action) {
				case "on": {
					const model = arg || t.model || DEFAULT_MODEL;
					await t.enable(model);
					ctx.ui.notify(`Session board: tracking on (writer ${model}).`, "info");
					return;
				}
				case "off":
					await t.disable();
					ctx.ui.notify("Session board: tracking off.", "info");
					return;
				case "model":
					if (!arg) {
						ctx.ui.notify(`Session board writer: ${t.model ?? DEFAULT_MODEL}`, "info");
						return;
					}
					await t.setModel(arg);
					ctx.ui.notify(`Session board writer model: ${arg}`, "info");
					return;
				case "status": {
					const s = t.state;
					const w = s?.writer;
					const line = t.enabled
						? `tracking on · turn ${s?.turn ?? 0} · writer ${w?.state ?? "idle"} (${w?.resolved ?? w?.model ?? DEFAULT_MODEL}, covers turn ${w?.coveredTurn ?? 0})${w?.lastError ? ` · last error: ${w.lastError}` : ""}`
						: "tracking off";
					ctx.ui.notify(`Session board: ${line}`, "info");
					return;
				}
				default:
					ctx.ui.notify(`Unknown /board action "${verb}". Use on, off, status or model.`, "warning");
			}
		},
	});
}
