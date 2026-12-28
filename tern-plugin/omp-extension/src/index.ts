// omp extension: every main session is listed on the session board with what
// its agent is doing; `/board` (or the board itself, or `autoTrack`) turns
// tracking on, which adds the columns of the active preset (see
// docs/contract.md). Subagents and advisors share this module but are ignored.

import * as fs from "node:fs";
import * as path from "node:path";
import { type Build, readBuild, restartNotice } from "./build";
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

/** The build this omp loaded; the board marks sessions on another one, and omp says so once the folder changes. */
const LOADED: Build | null = readBuild(path.join(import.meta.dir, ".."));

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
	getPendingToolApprovals?(): readonly ApprovalEvent[];
	getPendingPlanReview?(): ReviewEvent | undefined;
	models: { resolve(spec: string): unknown; list(): unknown[] };
	modelRegistry: unknown;
	ui: {
		notify(message: string, level?: "info" | "warning" | "error"): void;
		setStatus(key: string, text: string | undefined): void;
	};
	setInterval(fn: () => unknown, ms: number): unknown;
	clearTimer(handle: unknown): void;
}

interface InputEvent {
	text: string;
	source: string;
}

interface ToolEvent {
	toolCallId: string;
	toolName: string;
	args?: unknown;
}

interface ApprovalEvent {
	sessionId: string;
	approvalId: string;
	toolName: string;
}

interface ReviewEvent {
	sessionId: string;
	reviewId: string;
}

interface AgentEndEvent {
	messages: readonly unknown[];
	willContinue?: boolean;
	awaitingAsyncWork?: boolean;
}

// OMP 19.8.4 sends the whole active context, not the delta. A previous
// assistant reply before an unanswered user message is not this run's answer.
function answered(message: unknown): boolean {
	if (!isRecord(message) || message.role !== "assistant") return false;
	if (message.stopReason !== "stop" && message.stopReason !== "length") return false;
	return !Array.isArray(message.content) || !message.content.some(block => isRecord(block) && block.type === "toolCall");
}

function activeBranch(sm: SessionManagerView): Entry[] {
	const branch = sm.getBranch();
	// /clear keeps the file, tracking preferences and session id.
	const boundary = branch.findLastIndex(entry => entry.type === "reset_boundary");
	return boundary < 0 ? branch : branch.slice(boundary + 1);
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
		const trackingMode = data.trackingMode === "actions" ? "actions" : "full";
		const enabled = trackingMode === "actions" ? data.actionsEnabled === true
			: data.enabled && (!Object.hasOwn(data, "trackingMode") || data.trackingMode === "full");
		return { enabled, modelOverride, baseline, trackingMode };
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
	let run: { answered?: boolean; failed?: boolean; stopSignal: AbortSignal | null } | null = null;
	let restartShown = false;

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
			version: LOADED?.version ?? "unknown",
			commit: LOADED?.commit ?? null,
			pane: ternPane(),
		};
	}

	/** After an update replaced the extension's folder: says once that /restart loads it. */
	function checkBuild(ctx: Ctx): void {
		if (restartShown || !LOADED) return;
		const notice = restartNotice(LOADED, readBuild(path.join(import.meta.dir, "..")));
		if (!notice) return;
		restartShown = true;
		ctx.ui.notify(notice, "info");
		ctx.ui.setStatus("session-board", "board update: /restart");
	}

	function current(ctx: Ctx, sessionId?: string): Tracker | null {
		if (ctx.agent?.kind === "sub" || !tracker) return null;
		const id = ctx.sessionManager.getSessionId();
		return tracker.state?.sessionId === id && (sessionId === undefined || id === sessionId) ? tracker : null;
	}

	function watchControl(t: Tracker, sessionId: string): void {
		const file = path.basename(controlFile(paths, sessionId));
		try {
			fs.mkdirSync(paths.control, { recursive: true });
			watcher = fs.watch(paths.control, (_event, name) => {
				if (name === file) void t.applyControl();
			});
			watcher.on("error", () => watcher?.close());
		} catch (error) {
			log(`watching board requests failed (they still apply every ${HEARTBEAT_MS / 1000}s): ${String(error)}`);
		}
	}

	async function attach(ctx: Ctx, branched = false): Promise<void> {
		if (ctx.agent?.kind === "sub") return;
		const meta = metaOf(ctx);
		await detach();
		await ensureConfig();
		if (ctx.sessionManager.getSessionId() !== meta.sessionId) return;
		const t: Tracker = new Tracker(
			{
				paths,
				now: () => new Date().toISOString(),
				branch: () => activeBranch(ctx.sessionManager),
				isCurrent: () => tracker === t && ctx.sessionManager.getSessionId() === meta.sessionId,
				config: () => config.load(),
				createRunner: async (spec, sessionId) =>
					createOmpRunner(
						{ cwd: ctx.cwd, models: ctx.models, modelRegistry: ctx.modelRegistry, roleSelector: await roleSelector, log },
						spec,
						sessionId,
						writerFile(paths, sessionId),
						paths.writers,
					),
				// A running older extension must never resume an actions-only opt-in as a full preset.
				persist: p => pi.appendEntry(STATE_ENTRY, p.trackingMode === "actions" ? { ...p, enabled: false, actionsEnabled: p.enabled } : p),
				log,
				// While this session is still omp's current one; after a switch the last path seen stands.
				sessionFile: () =>
					ctx.sessionManager.getSessionId() === meta.sessionId ? (ctx.sessionManager.getSessionFile() ?? null) : undefined,
			},
			meta,
			restorePersisted(ctx.sessionManager.getBranch()),
		);
		tracker = t;
		await t.start(branched);
		if (current(ctx) !== t) return;
		for (const approval of ctx.getPendingToolApprovals?.() ?? []) await approvalRequested(approval, ctx);
		const review = ctx.getPendingPlanReview?.();
		if (review) await reviewRequested(review, ctx);
		if (current(ctx) !== t) return;
		heartbeat = {
			ctx,
			handle: ctx.setInterval(() => {
				checkBuild(ctx);
				return t.heartbeat();
			}, HEARTBEAT_MS),
		};
		watchControl(t, meta.sessionId);
		void publishModels(ctx);
	}

	async function detach(): Promise<void> {
		if (heartbeat) heartbeat.ctx.clearTimer(heartbeat.handle);
		heartbeat = null;
		watcher?.close();
		watcher = null;
		const old = tracker;
		tracker = null;
		run = null;
		if (old) await old.shutdown();
	}

	function resetContext(event: { type: "session_branch" | "session_tree" | "session_clear" }, ctx: Ctx): Promise<void> | undefined {
		if (ctx.agent?.kind === "sub") return;
		const t = current(ctx);
		if (!t) return attach(ctx, true);
		run = null;
		t.setTitle(metaOf(ctx).title);
		return t.resetContext(event.type !== "session_clear");
	}

	pi.on("session_start", (_event, ctx) => attach(ctx));
	pi.on("session_switch", (event: { reason: string }, ctx) => attach(ctx, event.reason === "fork"));
	pi.on("session_branch", resetContext);
	pi.on("session_tree", resetContext);
	pi.on("session_clear", resetContext);
	pi.on("session_shutdown", (_event, ctx) => {
		if (ctx.agent?.kind !== "sub") return detach();
	});

	pi.on("input", (event: InputEvent, ctx) => {
		if (event.source !== "extension") return current(ctx)?.onInput(event.text);
	});

	pi.on("agent_start", (_event, ctx) => {
		const t = current(ctx);
		if (!t) return;
		const opening = !run;
		run = { stopSignal: null };
		if (opening) return t.onRunStart();
	});
	// An interrupted turn can lack a reply, or OMP can prune its terminal
	// error from the active context before agent_end.
	pi.on("turn_start", (_event, ctx) => {
		if (!run || !current(ctx)) return;
		run.answered = false;
		run.failed = false;
		run.stopSignal = null;
	});
	pi.on("turn_end", (event: { message: unknown }, ctx) => {
		if (!run || !current(ctx)) return;
		run.answered = answered(event.message);
		run.failed = isRecord(event.message) && event.message.role === "assistant" && event.message.stopReason === "error";
	});
	// Other stop hooks may continue the run or be interrupted after a clean
	// reply. Keep the live signal until the next turn or the final agent_end.
	pi.on("session_stop", (event: { session_id: string; signal: AbortSignal }, ctx) => {
		if (run && current(ctx, event.session_id)) run.stopSignal = event.signal;
	});
	// The final agent_end can follow a pause without another agent_start.
	pi.on("agent_end", (event: AgentEndEvent, ctx) => {
		const t = current(ctx);
		if (!t || !run || event.willContinue || event.awaitingAsyncWork) return;
		const last = event.messages.findLast(m => isRecord(m) && (m.role === "assistant" || m.role === "user" || m.role === "toolResult"));
		const aborted = run.stopSignal?.aborted || (isRecord(last) && last.stopReason === "aborted");
		const success = !aborted && run.answered !== false && answered(last);
		// Prefer turn_end: a pruned error may leave an older reply at the end of the context.
		const failed = !aborted && (run.failed ?? (isRecord(last) && last.role === "assistant" && last.stopReason === "error"));
		run = null;
		const name = ctx.sessionManager.getSessionName();
		if (name) t.setTitle(name);
		return success ? t.onRunEnd() : t.onRunInterrupted(failed);
	});

	function approvalRequested(event: ApprovalEvent, ctx: Ctx) {
		return current(ctx, event.sessionId)?.onWait(`approval:${event.approvalId}`, `Approve ${event.toolName}?`);
	}

	function reviewRequested(event: ReviewEvent, ctx: Ctx) {
		return current(ctx, event.sessionId)?.onWait(`review:${event.reviewId}`, "Review the plan");
	}

	pi.on("tool_execution_start", (event: ToolEvent, ctx) => {
		if (event.toolName === "ask") return current(ctx)?.onWait(`ask:${event.toolCallId}`, askQuestion(event.args));
	});
	pi.on("tool_execution_end", (event: ToolEvent, ctx) => {
		if (event.toolName === "ask") return current(ctx)?.onWait(`ask:${event.toolCallId}`, null);
	});
	pi.on("tool_approval_requested", approvalRequested);
	pi.on("tool_approval_resolved", (event: ApprovalEvent, ctx) => current(ctx, event.sessionId)?.onWait(`approval:${event.approvalId}`, null));
	pi.on("plan_review_requested", reviewRequested);
	pi.on("plan_review_resolved", (event: ReviewEvent, ctx) => current(ctx, event.sessionId)?.onWait(`review:${event.reviewId}`, null));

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
			if (!current(ctx)) await attach(ctx);
			const t = current(ctx);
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
					ctx.ui.notify(`Session board: tracking on (${t.state?.trackingMode}, writer ${t.model}).`, "info");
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
						? `tracking on · ${s?.preset ? `preset ${s.preset.name || s.preset.id}` : "actions"} · turn ${s?.turn ?? 0} · writer ${w?.state ?? "idle"} (${w?.resolved ?? t.model}, covers turn ${w?.coveredTurn ?? 0})${w?.lastError ? ` · last error: ${w.lastError}` : ""}`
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
