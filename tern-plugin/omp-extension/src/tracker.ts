// One omp main session on the board. Every session publishes its presence
// (identity, liveness, what the agent is doing); a tracked one also keeps the
// columns its preset defines: raw and command columns from deterministic
// sources, prompt columns from the asynchronous writer model. omp events
// reach it through src/index.ts; everything it touches outside memory is
// injected so tests can drive it without omp or a model.

import * as fs from "node:fs";
import { COMMAND_TIMEOUT_MS, runCommand, type CommandResult, type CommandRunner } from "./command";
import { activePreset, type BoardConfig, type ColumnDef, type ContentMode, type Preset, retryWaitMs } from "./config";
import {
	applyColumns,
	applyPreset,
	clearTracking,
	failWriter,
	markTurn,
	matchesWriter,
	newState,
	presetChanged,
	recordMessage,
	refreshStatuses,
	setActivity,
	type Activity,
	type ColumnState,
	type MessageItem,
	type SessionState,
} from "./contract";
import { computeDelta, DEFAULT_DELTA_OPTIONS, type DeltaOptions, type Entry } from "./delta";
import { type Baseline, captureBaseline, collectDone, type Done, type GitRunner, repoOf, runGit } from "./done";
import { isRecord } from "./guards";
import { lastAssistantLine, readSource, type SourceInput } from "./sources";
import { type BoardPaths, readState, removeState, removeWriter, takeControl, writeState } from "./store";
import { buildUpdatePrompt, parseWriterReply, type PromptColumn } from "./summary";

/** How a writer runner is set up; a change to any of it starts a new runner. */
export interface RunnerSpec {
	/** Writer model or role selector. */
	model: string;
	/** Selector omp moves to when the model fails a request; null for none. */
	fallback: string | null;
	/** Writer history tokens before omp compacts it; 0 for omp's default. */
	historyTokens: number;
}

/** A model conversation that persists across updates (see src/omp-runner.ts). */
export interface ModelRunner {
	/** `provider/id` that wrote the last reply: the fallback's after omp switched to it. */
	readonly resolved: string;
	/** Sends one user turn and returns the assistant's text. */
	run(prompt: string): Promise<string>;
	/** The conversation's position now. */
	checkpoint(): string | null;
	/** Takes every turn after `checkpoint` out of the conversation, durably; close the runner after. */
	rollback(checkpoint: string | null): Promise<void>;
	dispose(): Promise<void>;
}

/** Tracking settings stored in the omp session itself, so resuming it resumes tracking. */
export interface Persisted {
	enabled: boolean;
	/** Enabled settings from before separate modes are full tracking. */
	trackingMode?: ContentMode;
	/** This session's own writer model (`/board model`); null follows the board config. */
	modelOverride: string | null;
	baseline: Baseline;
}

export interface SessionMeta {
	sessionId: string;
	title: string;
	cwd: string;
	sessionFile: string | null;
	pid: number;
	/** The extension's version, and the commit its plugin was installed from when known: the state file names them for the board. */
	version: string;
	commit?: string | null;
	pane: number | null;
}

export interface TrackerDeps {
	paths: BoardPaths;
	now: () => string;
	branch: () => readonly Entry[];
	/** The manager can already point at another session before its switch event. */
	isCurrent?: () => boolean;
	config: () => BoardConfig;
	createRunner: (spec: RunnerSpec, sessionId: string) => Promise<ModelRunner>;
	persist: (p: Persisted) => void;
	log: (message: string) => void;
	git?: GitRunner;
	command?: CommandRunner;
	sleep?: (ms: number) => Promise<void>;
	/** Whether a file exists (the omp session file, at exit). */
	exists?: (file: string) => boolean;
	/**
	 * The omp session file now (omp may move it to another folder), or
	 * undefined once omp has switched to another session.
	 */
	sessionFile?: () => string | null | undefined;
	/** Waits before the 2nd, 3rd, … attempt of one writer update: after an unparsable reply, or a refused request. */
	retryDelaysMs?: readonly number[];
	delta?: DeltaOptions;
}

export const DEFAULT_RETRY_DELAYS_MS = [3_000, 10_000];
/** Transcript lines a prompt column with another source still sees of that source. */
const PROMPT_SOURCE_LIMIT = 40;
/** Errors of a request the provider refused as such (too large, unreadable), not a failure to serve it. */
const REJECTED_REQUEST = /^(400|413|422)\b/;

function message(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

function matchesInput(entry: Entry, text: string): boolean {
	if (entry.type !== "message" || !isRecord(entry.message) || entry.message.role !== "user") return false;
	const content = entry.message.content;
	if (typeof content === "string") return content.trim() === text;
	return Array.isArray(content) && content.some(b => isRecord(b) && b.type === "text" && typeof b.text === "string" && b.text.trim() === text);
}

// An interrupted turn or failed analysis may have recorded inputs beyond the
// last successful cursor. Their entry ids must still occur in branch order.
function branchChanged(state: SessionState, branch: readonly Entry[]): boolean {
	const cursor = state.writer.lastDelta?.toEntry;
	if (cursor && !branch.some(entry => entry.id === cursor)) return true;
	let end = branch.length;
	const items = state.messages.items;
	for (let i = items.length - 1; i >= 0; i--) {
		const id = items[i]!.entryId;
		if (id === undefined) continue;
		while (end > 0 && branch[end - 1]!.id !== id) end--;
		if (!end) return true;
		end--;
	}
	return false;
}

export class Tracker {
	readonly #deps: TrackerDeps;
	readonly #meta: SessionMeta;
	#persisted: Persisted | null;
	#state: SessionState | null = null;
	#git: Done | null = null;
	#runner: ModelRunner | null = null;
	/** The spec the open runner was made for (JSON of RunnerSpec). */
	#runnerKey: string | null = null;
	#writes: Promise<void> = Promise.resolve();
	/** Watch notifications can overlap each other and the heartbeat. Consume a control only once. */
	#controls: Promise<boolean> = Promise.resolve(false);
	#draining = false;
	#dirty = false;
	#disposed = false;
	/** Messages (counting dropped ones) already sent to the writer; null until first derived. */
	#messagesSent: number | null = null;
	/** Input arrives before its transcript entry. Never bind it to an earlier occurrence of the same words. */
	readonly #inputOffsets = new WeakMap<MessageItem, number>();
	#commands = 0;
	#waits = new Map<string, string>();
	#underlying: Activity | null = null;
	/** Do not run the writer on partial transcripts or revive their retry timers. */
	#suspended = false;

	constructor(deps: TrackerDeps, meta: SessionMeta, persisted: Persisted | null) {
		this.#deps = deps;
		this.#meta = meta;
		this.#persisted = persisted;
	}

	get #current(): boolean {
		return !this.#disposed && (this.#deps.isCurrent?.() ?? true);
	}

	get enabled(): boolean {
		return this.#persisted?.enabled === true && this.#current;
	}

	get state(): SessionState | null {
		return this.#state;
	}

	/** The writer model this session uses now. */
	get model(): string {
		return this.#persisted?.modelOverride ?? this.#deps.config().writerModel;
	}

	get modelOverride(): string | null {
		return this.#persisted?.modelOverride ?? null;
	}

	/**
	 * Publishes the session (a resume, or omp starting). Tracking resumes when
	 * the session had it on, starts when the board tracks every session and
	 * this one never chose, and follows a request the board left meanwhile.
	 * Tracking every session leaves out in-memory ones (no session file: omp
	 * started with `--no-session`): nothing can resume them, and
	 * each run would cost a writer update. `/board on` still tracks one.
	 */
	async start(branched = false): Promise<void> {
		const state = await this.#load();
		if (!this.#current) return;
		this.#state = state;
		state.live = true;
		const interrupted = state.activity.state === "working" || state.activity.state === "waiting" || state.writer.invalidatedThrough === state.turn;
		if (state.tracking) {
			const branch = this.#deps.branch();
			// A submission can be saved before omp appends its transcript entry.
			// Never rebind an unfinished input to the same words before the cursor.
			const unfinished = interrupted || state.writer.state === "failed" || state.writer.state === "running";
			this.#linkInputs(state.messages.items, branch, unfinished && state.trackingMode === "full" ? state.writer.lastDelta?.toEntry : null);
			if (branched || branchChanged(state, branch)) {
				// A different branch was selected while the extension wasn't running.
				this.#forgetBranch(state, branch);
				this.#activity(state, "idle");
				await removeWriter(this.#deps.paths, this.#meta.sessionId);
				if (!this.#current) return;
			} else if (unfinished && state.messages.items.some(item => item.entryId === undefined)) {
				// An interruption before append is not a branch change. Drop just
				// the unlinked submissions, keeping the last successful analysis.
				state.messages.items = state.messages.items.filter(item => item.entryId !== undefined);
				this.#refreshMessageColumns(branch);
			}
		}
		// A later completed run can retry the writer, but not confirm a cancelled
		// decision. Pending columns alone do not imply that a run was interrupted.
		if (branched || interrupted) {
			this.#interrupt(state, state.activity.state === "failed");
		}
		if (state.writer.state === "running") state.writer.state = "idle";
		state.endedAt = null;
		this.#touch();
		const request = await takeControl(this.#deps.paths, this.#meta.sessionId);
		if (!this.#current) return;
		if (request?.action === "untrack") {
			await this.disable();
			return;
		}
		const config = this.#deps.config();
		const auto = config.autoTrack && config.trackingMode !== "basic" && this.#meta.sessionFile !== null;
		const want = request?.action === "track" || request?.action === "track-actions" || (this.#persisted === null ? auto : this.#persisted.enabled);
		if (want) {
			if (request?.action === "retry" && state.writer.state === "failed") state.writer.retryAt = this.#deps.now();
			await this.enable(this.#persisted?.modelOverride ?? null, request?.action === "track-actions" ? "actions" : request?.mode);
			return;
		}
		if (state.tracking) clearTracking(state);
		state.trackingMode = "basic";
		await this.#save();
	}

	/** Starts tracking. Resumed sessions keep their baseline; new tracking takes one now. */
	async enable(modelOverride: string | null, mode?: ContentMode): Promise<void> {
		if (!this.#state) this.#state = await this.#load();
		const state = this.#state;
		const resumed = this.#persisted?.enabled ? this.#persisted : null;
		const trackingMode = resumed ? resumed.trackingMode ?? "full" : mode ?? (this.#deps.config().trackingMode === "actions" ? "actions" : "full");
		// Never carry a full card, its history, or command output into an actions-only session.
		if (state.tracking && (!resumed || (state.trackingMode ?? "full") !== trackingMode)) clearTracking(state);
		const fresh = !state.tracking;
		if (fresh) {
			this.#git = null;
			await removeWriter(this.#deps.paths, this.#meta.sessionId);
		}
		const baseline = trackingMode === "actions"
			? { repo: null, head: null, snapshot: null, untracked: [] }
			: resumed?.baseline ?? await captureBaseline(this.#meta.cwd, this.#deps.git ?? runGit);
		if (!this.#current) return;
		this.#persisted = { enabled: true, trackingMode, modelOverride, baseline };
		this.#deps.persist(this.#persisted);
		state.tracking = true;
		state.trackingMode = trackingMode;
		await this.#syncModel();
		if (!this.#current) return;
		if (state.writer.state === "disabled" || state.writer.state === "running") state.writer.state = "idle";
		if (fresh) {
			this.#messagesSent = null;
			if (this.#suspended) state.writer.invalidatedThrough = state.turn;
		}
		if (trackingMode === "full") {
			applyPreset(state, this.#preset());
			await this.#refreshDeterministic();
		}
		this.#touch();
		await this.#save();
		// Respect exhausted retries on resume; a new turn or explicit retry can still run.
		if (state.writer.state !== "failed" || state.writer.retryAt !== null) this.trigger();
	}

	/** Stops tracking and forgets its data; the session stays listed by its presence. */
	async disable(): Promise<void> {
		if (this.#persisted) {
			this.#persisted = { ...this.#persisted, enabled: false };
			this.#deps.persist(this.#persisted);
		}
		this.#git = null;
		await this.#closeRunner();
		await this.#writes;
		await removeWriter(this.#deps.paths, this.#meta.sessionId);
		if (this.#state) {
			clearTracking(this.#state);
			this.#state.writer.model = this.model;
			this.#touch();
			await this.#save();
		}
	}

	/** Sets this session's own writer model; null follows the board config again. */
	async setModel(modelOverride: string | null): Promise<void> {
		if (!this.#persisted) return;
		this.#persisted = { ...this.#persisted, modelOverride };
		this.#deps.persist(this.#persisted);
		await this.#syncModel();
		await this.#save();
	}

	setTitle(title: string): void {
		this.#meta.title = title;
		if (this.#state) this.#state.title = title;
	}

	/**
	 * The human submitted `text`: recorded verbatim before the run starts. The
	 * activity changes on agent_start, so commands that start no run (`/board`)
	 * leave it alone.
	 */
	async onInput(text: string): Promise<void> {
		if (!this.#state) return;
		if (!recordMessage(this.#state, text, this.#deps.now())) return;
		const branch = this.#deps.branch();
		this.#inputOffsets.set(this.#state.messages.items.at(-1)!, branch.length);
		this.#refreshMessageColumns(branch);
		await this.#save();
	}

	/** Match new submissions newest first, once each. Older state files have no entry ids yet. */
	#linkInputs(items: MessageItem[], branch?: readonly Entry[], after?: string | null): void {
		if (!items.length || items.at(-1)?.entryId !== undefined) return;
		const entries = branch ?? this.#deps.branch();
		const cursor = after ? entries.findLastIndex(entry => entry.id === after) : -1;
		if (after && cursor < 0) return;
		let end = entries.length;
		for (let i = items.length - 1; i >= 0; i--) {
			const item = items[i]!;
			if (item.entryId !== undefined) break;
			const from = this.#inputOffsets.get(item) ?? cursor + 1;
			for (let j = end - 1; j >= from; j--) {
				const entry = entries[j]!;
				if (!matchesInput(entry, item.text)) continue;
				item.entryId = entry.id;
				end = j;
				break;
			}
		}
	}

	/** Waits overlay rather than replace activity. The oldest unanswered one is visible. */
	async onWait(key: string, question: string | null): Promise<void> {
		const state = this.#state;
		if (!state || !this.#current) return;
		if (question === null) {
			if (!this.#waits.delete(key)) return;
		} else {
			this.#underlying ??= state.activity;
			this.#waits.set(key, question);
		}
		const first = this.#waits.values().next().value;
		if (first !== undefined) {
			if (!setActivity(state, { state: "waiting", question: first }, this.#deps.now())) return;
		} else if (this.#underlying) {
			state.activity = this.#underlying;
			this.#underlying = null;
		}
		await this.#save();
	}

	#activity(state: SessionState, activity: "idle" | "working" | "done" | "failed", message: string | null = null): void {
		if (activity === "idle" || activity === "failed") {
			this.#waits.clear();
			this.#underlying = null;
		}
		if (this.#underlying) {
			this.#underlying = { state: activity, message, since: this.#deps.now(), question: null };
			state.activity.message = message;
		} else {
			setActivity(state, { state: activity, message }, this.#deps.now());
		}
	}

	async onRunStart(): Promise<void> {
		const state = this.#state;
		if (!state || !this.#current) return;
		this.#suspended = true;
		this.#activity(state, "working");
		if (state.writer.state === "running") state.writer.state = "idle";
		this.#touch();
		await this.#save();
	}

	#interrupt(state: SessionState, failed = false): void {
		this.#suspended = true;
		this.#activity(state, failed ? "failed" : "idle");
		if (state.tracking) {
			state.writer.invalidatedThrough = state.turn;
			state.writer.state = "idle";
			state.writer.retryAt = null;
			state.writer.retries = 0;
			state.writer.lastError = null;
		}
	}

	async onRunInterrupted(failed = false): Promise<void> {
		const state = this.#state;
		if (!state || !this.#current) return;
		this.#linkInputs(state.messages.items);
		this.#interrupt(state, failed);
		// No automatic updates while untracked. A later manual activation can read this tail.
		if (!state.tracking) this.#suspended = false;
		this.#touch();
		await this.#save();
	}

	/** Tree moves keep recorded inputs on the selected branch; /clear discards them all. */
	#forgetBranch(state: SessionState, branch?: readonly Entry[]): void {
		const { turn, messages, trackingMode } = state;
		clearTracking(state);
		state.turn = turn;
		state.tracking = true;
		state.trackingMode = trackingMode ?? "full";
		this.#messagesSent = null;
		this.#git = null;
		if (state.trackingMode === "actions") return;
		applyPreset(state, this.#preset());
		if (branch) {
			const recorded = new Map<string, MessageItem>();
			for (const item of messages.items) if (item.entryId !== undefined) recorded.set(item.entryId, item);
			for (const entry of branch) {
				const item = recorded.get(entry.id);
				if (item) state.messages.items.push(item);
			}
			// Any surviving recorded entry also retains its older ancestors.
			if (state.messages.items.length) state.messages.dropped = messages.dropped;
			this.#refreshMessageColumns(branch);
		}
	}

	async resetContext(retainBranch = false): Promise<void> {
		const state = this.#state;
		if (!state || !this.#current) return;
		if (state.tracking) {
			const branch = retainBranch ? this.#deps.branch() : undefined;
			if (branch) this.#linkInputs(state.messages.items, branch);
			this.#forgetBranch(state, branch);
		}
		// A rewind may have selected an older full-mode entry. The session's
		// current scope (including opt-out) also applies to the new branch.
		if (this.#persisted) this.#deps.persist(this.#persisted);
		await this.onRunInterrupted();
		await this.#closeRunner();
		await removeWriter(this.#deps.paths, this.#meta.sessionId);
	}

	/** A successful run finished: raw columns are read before the writer starts. */
	async onRunEnd(): Promise<void> {
		const state = this.#state;
		if (!state || !this.#current) return;
		this.#suspended = false;
		const branch = this.#deps.branch();
		this.#activity(state, "done", lastAssistantLine(branch));
		if (this.enabled && state.tracking) {
			this.#linkInputs(state.messages.items, branch);
			if (branchChanged(state, branch)) {
				this.#forgetBranch(state, branch);
				await this.#closeRunner();
				await removeWriter(this.#deps.paths, this.#meta.sessionId);
				if (!this.enabled || this.#suspended) return;
			}
			markTurn(state);
			const turn = state.turn;
			this.#syncPreset();
			await this.#refreshDeterministic();
			if (!this.enabled || this.#suspended || state.turn !== turn) return;
		}
		this.#touch();
		await this.#save();
		this.trigger();
	}

	/** Keeps `heartbeatAt` current, applies board requests and config changes. */
	async heartbeat(): Promise<void> {
		const state = this.#state;
		if (!state || !this.#current) return;
		if (await this.applyControl() || !this.#current) return;
		if (this.enabled && state.tracking && this.#syncPreset()) {
			await this.#refreshDeterministic();
			this.trigger();
		}
		// A failed update retries by itself once its wait is over (config `writerRetries`).
		const retryAt = state.writer.retryAt;
		if (this.enabled && state.tracking && state.writer.state === "failed" && retryAt !== null && retryAt <= this.#deps.now()) {
			this.trigger();
		}
		await this.#syncModel();
		this.#touch();
		await this.#save();
	}

	/** Applies a pending request from the board; true when one was applied. */
	applyControl(): Promise<boolean> {
		const consume = () => this.#consumeControl();
		this.#controls = this.#controls.then(consume, consume);
		return this.#controls;
	}

	async #consumeControl(): Promise<boolean> {
		if (!this.#state || !this.#current) return false;
		const request = await takeControl(this.#deps.paths, this.#meta.sessionId);
		if (!this.#current) return false;
		if (request?.action === "untrack") {
			if (this.enabled) await this.disable();
			this.#deps.log("tracking stopped from the board");
			return true;
		}
		if (request?.action === "track" || request?.action === "track-actions") {
			if (!this.enabled) await this.enable(this.#persisted?.modelOverride ?? null, request.action === "track-actions" ? "actions" : request.mode);
			return true;
		}
		if (request?.action === "retry") {
			const writer = this.#state.writer;
			if (this.enabled && writer.state === "failed") {
				writer.retryAt = this.#deps.now();
				if (this.#suspended) await this.#save();
				else this.trigger();
			}
			return true;
		}
		return false;
	}

	/**
	 * omp is exiting, or switching to another session: a tracked session stays
	 * on the board as exited when the board keeps those and `omp --resume` can
	 * reopen it. omp writes a session file only once it holds a reply,
	 * `/delete` removes it before the switch, and an in-memory session has
	 * none; such a session leaves nothing behind, its writer's conversation
	 * included.
	 */
	async shutdown(): Promise<void> {
		this.#disposed = true;
		await this.#closeRunner();
		const state = this.#state;
		if (!state) return;
		this.#syncSessionFile();
		const file = this.#meta.sessionFile;
		const resumable = file !== null && (this.#deps.exists ?? fs.existsSync)(file);
		if (state.tracking && resumable && this.#deps.config().keepExited) {
			state.live = false;
			state.tern.pane = null;
			state.endedAt = this.#deps.now();
			if (this.#underlying) state.activity = this.#underlying;
			if (state.activity.state === "working") this.#interrupt(state);
			if (state.writer.state === "running") state.writer.state = "idle";
			await this.#save(true);
		} else {
			await this.#writes;
			await removeState(this.#deps.paths, this.#meta.sessionId);
			if (!resumable) await removeWriter(this.#deps.paths, this.#meta.sessionId);
		}
		await this.#writes;
	}

	/** Starts a writer update, or marks one due when an update is already running. */
	trigger(): void {
		if (!this.enabled || this.#suspended) return;
		if (this.#draining) {
			this.#dirty = true;
			return;
		}
		this.#draining = true;
		void this.#drain();
	}

	/** Resolves once no writer update or command column is running (tests, shutdown). */
	async idle(): Promise<void> {
		while (this.#draining || this.#commands > 0) await Bun.sleep(5);
		await this.#writes;
	}

	// ---- columns ----

	/**
	 * The active preset as this session lays it out: outside a git repository
	 * the columns that read `git` have nothing to show and are left out.
	 */
	#preset(): Preset {
		const preset = activePreset(this.#deps.config());
		if (this.#persisted?.baseline.repo !== null) return preset;
		return { ...preset, columns: preset.columns.filter(c => c.source !== "git") };
	}

	/** Lays the columns out as the active preset says; true when they changed. */
	#syncPreset(): boolean {
		const state = this.#state;
		if (!state || state.trackingMode === "actions") return false;
		const preset = this.#preset();
		if (!presetChanged(state, preset)) return false;
		if (state.writer.state === "running") state.writer.state = "idle";
		applyPreset(state, preset);
		return true;
	}

	/** The runner this session needs now: its model and the board's writer settings. */
	#spec(): RunnerSpec {
		const config = this.#deps.config();
		return { model: this.model, fallback: config.writerFallbackModel || null, historyTokens: config.writerHistoryTokens };
	}

	async #syncModel(replaceRunner = !this.#draining): Promise<void> {
		const state = this.#state;
		if (!state) return;
		const model = this.model;
		if (state.writer.model !== model) {
			state.writer.model = model;
			state.writer.resolved = null;
			// Another model may well succeed: a failed update is due again now, with all its retries.
			if (state.writer.state === "failed") {
				state.writer.retries = 0;
				state.writer.retryAt = this.#deps.now();
			}
		}
		if (replaceRunner && this.#runnerKey !== null && this.#runnerKey !== JSON.stringify(this.#spec())) await this.#closeRunner();
	}

	async #ensureRunner(): Promise<ModelRunner> {
		await this.#syncModel(true);
		if (this.#runner) return this.#runner;
		const spec = this.#spec();
		this.#runner = await this.#deps.createRunner(spec, this.#meta.sessionId);
		this.#runnerKey = JSON.stringify(spec);
		return this.#runner;
	}

	/**
	 * Takes the turns a failed update left out of the writer's conversation, so
	 * a retry or the next update does not carry them (each would repeat the
	 * update's prompt), and closes the runner: its memory still holds them.
	 */
	async #undo(checkpoint: { at: string | null } | null): Promise<void> {
		const runner = this.#runner;
		if (checkpoint && runner) {
			try {
				await runner.rollback(checkpoint.at);
			} catch (error) {
				this.#deps.log(`dropping the failed writer turns failed: ${message(error)}`);
			}
		}
		await this.#closeRunner();
	}

	#sourceInput(branch = this.#deps.branch()): SourceInput {
		return { branch, messages: this.#state?.messages.items ?? [], git: this.#git };
	}

	#defs(config = this.#deps.config()): Map<string, ColumnDef> {
		return new Map(activePreset(config).columns.map(c => [c.id, c]));
	}

	#readRaw(col: ColumnState, def: ColumnDef, input: SourceInput, now: string, turn: number): void {
		const value = readSource(def.source, input, def.limit);
		const gitError = def.source === "git" ? (this.#git?.error ?? null) : null;
		col.items = value.items;
		col.text = value.items ? null : value.text;
		col.updatedAt = now;
		col.coversTurn = turn;
		col.status = gitError ? "failed" : "fresh";
		col.error = gitError;
	}

	/** Re-reads raw columns that show the user's messages: they change as the user types. */
	#refreshMessageColumns(branch: readonly Entry[]): void {
		const state = this.#state;
		if (!state) return;
		const defs = this.#defs();
		const input = this.#sourceInput(branch);
		const now = this.#deps.now();
		for (const col of state.columns) {
			const def = defs.get(col.id);
			if (def && col.method === "raw" && def.source === "user_messages") this.#readRaw(col, def, input, now, state.turn);
		}
	}

	/** Re-reads git and every raw column now; command columns run in the background. */
	async #refreshDeterministic(): Promise<void> {
		const state = this.#state;
		let persisted = this.#persisted;
		if (!state || !persisted || state.trackingMode === "actions" || this.#suspended || !this.enabled) return;
		const turn = state.turn;
		const current = () => this.enabled && !this.#suspended && state.turn === turn && this.#persisted === persisted;
		const now = this.#deps.now();
		const git = this.#deps.git ?? runGit;
		// A baseline naming no repository, or another one, predates the directory's
		// repository or came with history from the session this one was forked from:
		// git work counts from now. A directory that stops being a repository keeps it.
		const repo = await repoOf(git, this.#meta.cwd);
		if (!current()) return;
		if (repo !== null && repo !== persisted.baseline.repo) {
			const baseline = await captureBaseline(this.#meta.cwd, git);
			if (!current()) return;
			persisted = { ...persisted, baseline };
			this.#persisted = persisted;
			this.#deps.persist(persisted);
			this.#deps.log(`git baseline taken again in ${repo}`);
			// The columns that read git come back, pending until read below.
			this.#syncPreset();
		}
		const done = await collectDone(persisted.baseline, now, git);
		if (!current()) return;
		this.#git = done;
		const config = this.#deps.config();
		const defs = this.#defs(config);
		const input = this.#sourceInput();
		for (const col of state.columns) {
			const def = defs.get(col.id);
			if (!def) continue;
			if (col.method === "raw") {
				this.#readRaw(col, def, input, now, state.turn);
			} else if (col.method === "command") {
				this.#runCommandColumn(col, def, readSource(def.source, input, def.limit).text, state.turn, config);
			}
		}
	}

	#runCommandColumn(col: ColumnState, def: ColumnDef, stdin: string, turn: number, config: BoardConfig): void {
		const run = this.#deps.command ?? runCommand;
		const state = this.#state;
		if (!state) return;
		this.#commands += 1;
		void (async () => {
			try {
				let result: CommandResult;
				try {
					result = def.command.trim()
						? await run(def.command, this.#meta.cwd, stdin, COMMAND_TIMEOUT_MS, config)
						: { ok: false, text: "", error: "no command set" };
				} catch (error) {
					result = { ok: false, text: "", error: message(error) };
				}
				if (!this.enabled || this.#suspended || this.#state !== state || turn !== state.turn || !state.columns.includes(col)) return;
				col.text = result.text;
				col.items = null;
				col.updatedAt = this.#deps.now();
				col.coversTurn = turn;
				col.status = result.ok ? "fresh" : "failed";
				col.error = result.error;
				await this.#save();
			} catch (error) {
				this.#deps.log(`command column ${def.id} failed: ${message(error)}`);
			} finally {
				this.#commands -= 1;
			}
		})();
	}

	// ---- writer ----

	async #drain(): Promise<void> {
		do {
			this.#dirty = false;
			try {
				await this.#update();
			} catch (error) {
				this.#deps.log(`writer update crashed: ${message(error)}`);
			}
		} while (this.#dirty && this.enabled);
		this.#draining = false;
	}

	async #update(): Promise<void> {
		const state = this.#state;
		if (!state || !this.enabled || !state.tracking || this.#suspended) return;
		const layout = state.columns;
		const promptCols = layout.filter(c => c.method === "prompt");
		// A current card written before task support waits for its next normal update.
		// A new tracker (including actions-only or raw-only) needs its first analysis at turn zero.
		// A successful update can leave attention unconfirmed. Only new columns
		// need a second analysis of an otherwise unchanged turn.
		const pending = state.writer.lastDelta === null || state.writer.coveredTurn < state.turn ||
			state.writer.state === "failed" || promptCols.some(c => c.status === "pending");
		if (!pending) {
			state.writer.retryAt = null;
			return;
		}
		// A failed update waits for its retry: a turn ending before then would spend
		// one of the retries on a request the provider already said cannot succeed yet.
		const waitUntil = state.writer.retryAt;
		if (state.writer.state === "failed" && waitUntil !== null && waitUntil > this.#deps.now()) return;

		const cursor = state.writer.lastDelta?.toEntry ?? null;
		// Messages typed while an update runs belong to the next one: count them
		// at the start, not by the time the update finishes.
		const total = state.messages.dropped + state.messages.items.length;
		this.#messagesSent ??= state.messages.dropped + (cursor === null ? 0 : state.messages.items.length);
		const unsent = Math.min(state.messages.items.length, Math.max(0, total - this.#messagesSent));
		const newMessages = state.messages.items.slice(state.messages.items.length - unsent).map(m => m.text);
		const target = state.turn;
		const current = () => this.enabled && !this.#suspended && state.turn === target && state.columns === layout;
		const defs = promptCols.length ? this.#defs() : null;
		const input = this.#sourceInput();
		const columns: PromptColumn[] = promptCols.map(c => {
			const def = defs?.get(c.id);
			const source = def && def.source !== "transcript" && def.source !== "none" ? def.source : null;
			return {
				id: c.id,
				label: c.label,
				prompt: def?.prompt ?? "",
				current: c.attention && !matchesWriter(c, state.writer) ? null : c.text,
				attention: c.attention,
				source: source ? { name: source, text: readSource(source, input, def?.limit ?? PROMPT_SOURCE_LIMIT).text } : null,
			};
		});
		const git = promptCols.length ? this.#git : null;
		const gitText =
			git === null
				? ""
				: git.error ??
					[...git.commits.slice(0, 20).map(c => `${c.sha.slice(0, 10)} ${c.subject}`), ...git.files.slice(0, 40).map(f => `${f.status} ${f.path}`)].join(
						"\n",
					);

		const ids = columns.map(c => c.id);
		const delays = this.#deps.retryDelaysMs ?? DEFAULT_RETRY_DELAYS_MS;
		const sleep = this.#deps.sleep ?? Bun.sleep;
		const compose = (after: string | null) => {
			const delta = computeDelta(input.branch, after, this.#deps.delta ?? DEFAULT_DELTA_OPTIONS);
			if (!columns.length && !delta.text) return { delta, prompt: "" };
			const prompt = buildUpdatePrompt({
				title: state.title,
				cwd: state.cwd,
				turn: target,
				coveredTurn: state.writer.coveredTurn,
				columns,
				newMessages,
				git: gitText,
				delta,
				tasks: state.tasks,
			});
			return { delta, prompt };
		};
		const { delta, prompt: initialPrompt } = compose(state.tasks ? cursor : null);
		let prompt = initialPrompt;
		// Session metadata alone is not a task or useful input to a model.
		if (!prompt) return;
		state.writer.state = "running";
		refreshStatuses(state);
		await this.#save();
		if (!current()) return;
		let checkpoint: { at: string | null } | null = null;
		let restarted = false;
		let lastError = "no attempt";
		for (let attempt = 0; attempt <= delays.length; attempt++) {
			if (attempt > 0) await sleep(delays[attempt - 1] ?? 0);
			if (!current()) return this.#undo(checkpoint);
			try {
				const runner = await this.#ensureRunner();
				if (!current()) return this.#undo(checkpoint);
				checkpoint ??= { at: runner.checkpoint() };
				const reply = await runner.run(prompt);
				if (!current() || this.#runner !== runner) return this.#undo(checkpoint);
				state.writer.resolved = runner.resolved;
				const now = this.#deps.now();
				const parsed = parseWriterReply(reply, ids, state.tasks, delta.text, now);
				if (!parsed.ok) {
					lastError = parsed.error;
					prompt = `Your previous reply was rejected: ${parsed.error}. Reply with the JSON object only, keys: ${["$tasks", ...ids].join(", ")}.`;
					continue;
				}
				state.writer.lastDelta = {
					fromEntry: delta.fromEntry,
					toEntry: delta.toEntry,
					entries: delta.entries,
					bytes: delta.bytes,
					reset: delta.reset,
				};
				state.tasks = parsed.tasks;
				applyColumns(state, parsed.values, target, now);
				this.#messagesSent = total;
				await this.#save();
				return;
			} catch (error) {
				lastError = message(error);
				await this.#undo(checkpoint);
				if (!current()) return;
				checkpoint = null;
				// omp already retried the request and moved to the fallback model; trying
				// again within seconds would repeat all of that. The board's own retry
				// (config `writerRetries`) takes it from here.
				if (restarted || !REJECTED_REQUEST.test(lastError)) break;
				// The provider refused the request itself (too large, a history it cannot
				// read): the writer starts a new conversation. The columns keep their
				// values, which every update sends along.
				restarted = true;
				await removeWriter(this.#deps.paths, this.#meta.sessionId);
				if (!current()) return;
				// The replay restores context only. Task evidence and the successful
				// cursor range still belong to the original update.
				prompt = compose(null).prompt;
				this.#deps.log(`writer request refused; starting its conversation over: ${lastError}`);
			}
		}
		await this.#undo(checkpoint);
		if (!current()) return;
		const now = this.#deps.now();
		const config = this.#deps.config();
		const retry = state.writer.retries + 1;
		const retryAt =
			retry <= config.writerRetries ? new Date(Date.parse(now) + retryWaitMs(config, retry, lastError)).toISOString() : null;
		failWriter(state, lastError, now, retryAt);
		this.#deps.log(`writer failed: ${lastError}${retryAt ? `; retrying at ${retryAt}` : ""}`);
		await this.#save();
	}

	// ---- persistence ----

	#backend(): SessionState["backend"] {
		const { pid, version, commit } = this.#meta;
		return commit ? { kind: "omp", pid, version, commit } : { kind: "omp", pid, version };
	}

	async #load(): Promise<SessionState> {
		const existing = await readState(this.#deps.paths, this.#meta.sessionId);
		const state = existing?.sessionId === this.#meta.sessionId
			? existing
			: newState({
				sessionId: this.#meta.sessionId,
				title: this.#meta.title,
				cwd: this.#meta.cwd,
				sessionFile: this.#meta.sessionFile,
				backend: this.#backend(),
				pane: this.#meta.pane,
				model: this.model,
				now: this.#deps.now(),
			});
		state.title = this.#meta.title;
		state.cwd = this.#meta.cwd;
		state.sessionFile = this.#meta.sessionFile;
		state.backend = this.#backend();
		state.tern.pane = this.#meta.pane;
		state.resume = { argv: ["omp", "--resume", this.#meta.sessionId], cwd: this.#meta.cwd };
		// Files from a backend before automatic retries.
		state.writer.retries ??= 0;
		state.writer.retryAt ??= null;
		return state;
	}

	#touch(): void {
		this.#syncSessionFile();
		if (this.#state) this.#state.heartbeatAt = this.#deps.now();
	}

	#syncSessionFile(): void {
		const file = this.#deps.sessionFile?.();
		if (file === undefined) return;
		this.#meta.sessionFile = file;
		if (this.#state) this.#state.sessionFile = file;
	}

	#save(exiting = false): Promise<void> {
		const state = this.#state;
		if (!state || (!exiting && !this.#current)) return this.#writes;
		// A new or interrupted run does not advance `turn`. Do not let a
		// heartbeat, re-layout or restart turn the old decision fresh again.
		if (this.#suspended) {
			for (const col of state.columns) {
				if (col.method === "prompt" || col.attention) col.status = col.updatedAt === null && col.status !== "stale" ? "pending" : "stale";
			}
		}
		const snapshot = structuredClone(state);
		this.#writes = this.#writes
			.then(() => writeState(this.#deps.paths, snapshot))
			.catch(error => this.#deps.log(`writing state failed: ${message(error)}`));
		return this.#writes;
	}

	async #closeRunner(): Promise<void> {
		const runner = this.#runner;
		this.#runner = null;
		this.#runnerKey = null;
		if (runner) {
			try {
				await runner.dispose();
			} catch (error) {
				this.#deps.log(`closing the writer failed: ${message(error)}`);
			}
		}
	}
}
