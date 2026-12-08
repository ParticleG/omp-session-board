// omp extension: every main session is listed on the session board with what
// its agent is doing; `/board` (or the board itself, or `autoTrack`) turns
// tracking on, which adds the columns of the active preset (see
// docs/contract.md). Subagents and advisors share this module but are ignored.

import * as fs from "node:fs";
import * as path from "node:path";
import { ConfigFile, defaultConfig } from "./config";
import { MODELS_SCHEMA } from "./contract";
import type { Entry } from "./delta";
import type { Baseline } from "./done";
import { isRecord } from "./guards";
import { createOmpRunner } from "./omp-runner";
import { boardPaths, boardRoot, controlFile, writeJsonAtomic, writerFile } from "./store";
import { type Persisted, type SessionMeta, Tracker } from "./tracker";

const STATE_ENTRY = "omp-session-board.tracking";
const HEARTBEAT_MS = 30_000;
/** Roles offered in the board's model picker when they resolve to a model. */
const ROLES = ["smol", "tiny", "default", "slow", "advisor", "commit", "plan", "task"];

/** This extension's version, from its package.json: the board tells sessions running an older one. */
function extensionVersion(): string {
	try {
		const parsed: unknown = JSON.parse(fs.readFileSync(path.join(import.meta.dir, "..", "package.json"), "utf8"));
		const version = isRecord(parsed) ? parsed.version : undefined;
		return typeof version === "string" ? version : "unknown";
	} catch {
		return "unknown";
	}
}

/**
 * The commit the Tern plugin around this extension was installed from: its
 * updater writes installed.json beside plugin.toml. Null for other copies (a
 * checkout, a plain `tern plugin install`).
 */
function extensionCommit(): string | null {
	try {
		const parsed: unknown = JSON.parse(fs.readFileSync(path.join(import.meta.dir, "..", "..", "installed.json"), "utf8"));
		const sha = isRecord(parsed) ? parsed.sha : undefined;
		return typeof sha === "string" && /^[0-9a-f]+$/.test(sha) ? sha : null;
	} catch {
		return null;
	}
}
const VERSION = extensionVersion();
const COMMIT = extensionCommit();

// The slice of omp's extension API this extension uses (docs: omp://extensions.md).
interface SessionManagerView {
	getSessionId(): string;
	getSessionFile(): string | undefined;
	getSessionName(): string | undefined;
	getCwd(): string;
	getBranch(): Entry[];
}

interface ModelInfo {
	provider: string;
	id: string;
}

interface Ctx {
	cwd: string;
	agent?: { kind: "main" | "sub" };
	sessionManager: SessionManagerView;
	models: { resolve(spec: string): unknown; list(): unknown[] };
	modelRegistry: unknown;
	ui: { notify(message: string, level?: "info" | "warning" | "error"): void };
	setInterval(fn: () => unknown, ms: number): unknown;
	clearTimer(handle: unknown): void;
}

interface InputEvent {
	text: string;
	source: string;
}

interface ToolEvent {
	toolName: string;
	args?: unknown;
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
	logger: { warn(message: string, meta?: unknown): void };
	/** omp's package exports; `settings` is the scope setting handles read. */
	pi: { settings: unknown };
}

/** `modelRoles.<role>` from omp's settings, read live so `/settings` edits apply. */
async function roleSelectorOf(pi: Pi): Promise<(role: string) => string | undefined> {
	try {
		// Dynamic: the module exists only inside the omp binary.
		const registry = await import("@oh-my-pi/pi-coding-agent/config/registry");
		const handle = registry.lookup("modelRoles");
		return role => {
			const roles = handle?.get(pi.pi.settings);
			const value = isRecord(roles) ? roles[role] : undefined;
			return typeof value === "string" ? value : undefined;
		};
	} catch {
		return () => undefined;
	}
}

function isModel(value: unknown): value is ModelInfo {
	return isRecord(value) && typeof value.provider === "string" && typeof value.id === "string";
}

const stringOrNull = (v: unknown): v is string | null => v === null || typeof v === "string";

function parseBaseline(value: unknown): Baseline | null {
	if (!isRecord(value)) return null;
	const { repo, head, untracked } = value;
	const snapshot = value.snapshot ?? null;
	if (!stringOrNull(repo) || !stringOrNull(head) || !stringOrNull(snapshot) || !Array.isArray(untracked)) return null;
	return { repo, head, snapshot, untracked: untracked.filter(u => typeof u === "string") };
}

/** The latest tracking settings recorded in the session branch. */
function restorePersisted(branch: readonly Entry[]): Persisted | null {
	for (let i = branch.length - 1; i >= 0; i--) {
		const entry = branch[i];
		if (entry?.type !== "custom" || entry.customType !== STATE_ENTRY) continue;
		const data = entry.data;
		if (!isRecord(data) || typeof data.enabled !== "boolean") return null;
		const baseline = parseBaseline(data.baseline);
		if (baseline === null) return null;
		// Version 1 stored the writer model it was turned on with as `model`; that
		// was the default, not a per-session choice, so it does not carry over.
		const modelOverride = typeof data.modelOverride === "string" ? data.modelOverride : null;
		return { enabled: data.enabled, modelOverride, baseline };
	}
	return null;
}

function ternPane(): number | null {
	const pane = Number(process.env.TERN_PANE);
	return Number.isSafeInteger(pane) ? pane : null;
}

/** What an `ask` form asks: its first legend, else label, else paragraph (often context). */
export function askQuestion(args: unknown): string {
	const html = isRecord(args) && typeof args.html === "string" ? args.html : "";
	const m = ["legend", "label", "p"]
		.map(tag => new RegExp(`<${tag}\\b[^>]*>([\\s\\S]*?)</${tag}>`, "i").exec(html))
		.find(found => found !== null);
	const text = (m?.[1] ?? "")
		.replace(/<[^>]+>/g, " ")
		.replace(/&nbsp;/g, " ")
		.replace(/&amp;/g, "&")
		.replace(/&lt;/g, "<")
		.replace(/&gt;/g, ">")
		.replace(/\s+/g, " ")
		.trim();
	return text.length > 200 ? `${text.slice(0, 199)}…` : text || "Question";
}

export default function sessionBoard(pi: Pi): void {
	const paths = boardPaths(boardRoot());
	const config = new ConfigFile(paths.config);
	const roleSelector = roleSelectorOf(pi);
	let tracker: Tracker | null = null;
	let heartbeat: { ctx: Ctx; handle: unknown } | null = null;
	let watcher: fs.FSWatcher | null = null;
	let runOpen = false;

	const log = (message: string) => pi.logger.warn(`[session-board] ${message}`);

	async function ensureConfig(): Promise<void> {
		if (config.exists()) return;
		try {
			await writeJsonAtomic(paths.config, defaultConfig());
		} catch (error) {
			log(`writing the default config failed: ${error instanceof Error ? error.message : String(error)}`);
		}
	}

	async function publishModels(ctx: Ctx): Promise<void> {
		const roles = ROLES.flatMap(role => {
			const model = ctx.models.resolve(`@${role}`);
			return isModel(model) ? [{ id: `@${role}`, model: `${model.provider}/${model.id}` }] : [];
		});
		const models = ctx.models
			.list()
			.filter(isModel)
			.map(m => `${m.provider}/${m.id}`)
			.sort()
			.slice(0, 300);
		try {
			await writeJsonAtomic(paths.models, { schema: MODELS_SCHEMA, updatedAt: new Date().toISOString(), roles, models });
		} catch (error) {
			log(`writing the model list failed: ${error instanceof Error ? error.message : String(error)}`);
		}
	}

	function metaOf(ctx: Ctx): SessionMeta {
		const sm = ctx.sessionManager;
		const cwd = sm.getCwd();
		return {
			sessionId: sm.getSessionId(),
			title: sm.getSessionName() || path.basename(cwd),
			cwd,
			sessionFile: sm.getSessionFile() ?? null,
			pid: process.pid,
			version: VERSION,
			commit: COMMIT,
			pane: ternPane(),
		};
	}

	function watchControl(sessionId: string): void {
		const file = path.basename(controlFile(paths, sessionId));
		try {
			fs.mkdirSync(paths.control, { recursive: true });
			watcher = fs.watch(paths.control, (_event, name) => {
				if (name === file) void tracker?.applyControl();
			});
			watcher.on("error", () => watcher?.close());
		} catch (error) {
			log(`watching board requests failed (they still apply every ${HEARTBEAT_MS / 1000}s): ${String(error)}`);
		}
	}

	async function attach(ctx: Ctx): Promise<void> {
		if (ctx.agent && ctx.agent.kind !== "main") return;
		await detach();
		await ensureConfig();
		const meta = metaOf(ctx);
		const t = new Tracker(
			{
				paths,
				now: () => new Date().toISOString(),
				branch: () => ctx.sessionManager.getBranch(),
				config: () => config.load(),
				createRunner: async (spec, sessionId) =>
					createOmpRunner(
						{ cwd: ctx.cwd, models: ctx.models, modelRegistry: ctx.modelRegistry, roleSelector: await roleSelector, log },
						spec,
						sessionId,
						writerFile(paths, sessionId),
						paths.writers,
					),
				persist: p => pi.appendEntry(STATE_ENTRY, p),
				log,
				// While this session is still omp's current one; after a switch the last path seen stands.
				sessionFile: () =>
					ctx.sessionManager.getSessionId() === meta.sessionId ? (ctx.sessionManager.getSessionFile() ?? null) : undefined,
			},
			meta,
			restorePersisted(ctx.sessionManager.getBranch()),
		);
		tracker = t;
		await t.start();
		heartbeat = { ctx, handle: ctx.setInterval(() => tracker?.heartbeat(), HEARTBEAT_MS) };
		watchControl(meta.sessionId);
		void publishModels(ctx);
	}

	async function detach(): Promise<void> {
		if (heartbeat) heartbeat.ctx.clearTimer(heartbeat.handle);
		heartbeat = null;
		watcher?.close();
		watcher = null;
		const old = tracker;
		tracker = null;
		runOpen = false;
		if (old) await old.shutdown();
	}

	async function endRun(ctx: Ctx): Promise<void> {
		if (!runOpen) return;
		runOpen = false;
		const name = ctx.sessionManager.getSessionName();
		if (name) tracker?.setTitle(name);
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
		return tracker?.onActivity("working");
	});
	// session_stop is awaited before the run settles; agent_end covers runs that
	// end without it (an interrupt).
	pi.on("session_stop", (_event: never, ctx: Ctx) => endRun(ctx));
	pi.on("agent_end", (_event: never, ctx: Ctx) => endRun(ctx));

	// What the agent waits on: an `ask` form, a tool approval, a plan review.
	pi.on("tool_execution_start", (event: ToolEvent, ctx: Ctx) => {
		if (event.toolName === "ask" && ctx.agent?.kind !== "sub") return tracker?.onActivity("waiting", askQuestion(event.args));
	});
	pi.on("tool_execution_end", (event: ToolEvent, ctx: Ctx) => {
		if (event.toolName === "ask" && ctx.agent?.kind !== "sub") return tracker?.onActivity("working");
	});
	pi.on("tool_approval_requested", (event: ToolEvent) => tracker?.onActivity("waiting", `Approve ${event.toolName}?`));
	pi.on("tool_approval_resolved", () => tracker?.onActivity("working"));
	pi.on("plan_review_requested", () => tracker?.onActivity("waiting", "Review the plan"));
	pi.on("plan_review_resolved", () => tracker?.onActivity("working"));

	pi.registerCommand("board", {
		description: "Session board tracking: /board [on [model]|off|status|model <selector>|model default]",
		getArgumentCompletions: prefix =>
			[
				{ value: "on", label: "on", description: "Track this session (optional writer model)" },
				{ value: "off", label: "off", description: "Stop tracking this session and forget its card" },
				{ value: "status", label: "status", description: "Show tracking and writer state" },
				{ value: "model", label: "model", description: "This session's writer model (e.g. @smol:high), or default" },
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
				case "on":
					await t.enable(arg || t.modelOverride);
					ctx.ui.notify(`Session board: tracking on (writer ${t.model}).`, "info");
					return;
				case "off":
					await t.disable();
					ctx.ui.notify("Session board: tracking off.", "info");
					return;
				case "model":
					if (!arg) {
						ctx.ui.notify(`Session board writer: ${t.model}${t.modelOverride ? "" : " (board default)"}`, "info");
						return;
					}
					if (!t.enabled) {
						ctx.ui.notify("Turn tracking on first: /board on [model].", "warning");
						return;
					}
					await t.setModel(arg === "default" ? null : arg);
					ctx.ui.notify(`Session board writer model: ${t.model}`, "info");
					return;
				case "status": {
					const s = t.state;
					const w = s?.writer;
					const line = t.enabled
						? `tracking on · preset ${s?.preset?.name ?? "?"} · turn ${s?.turn ?? 0} · writer ${w?.state ?? "idle"} (${w?.resolved ?? t.model}, covers turn ${w?.coveredTurn ?? 0})${w?.lastError ? ` · last error: ${w.lastError}` : ""}`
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
