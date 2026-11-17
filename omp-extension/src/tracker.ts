// One tracked omp session: owns its state file, the deterministic columns
// (Decided, Done) and the asynchronous column writer. omp events reach it
// through src/index.ts; everything it touches outside memory is injected so
// tests can drive it without omp or a model.

import {
	applyColumns,
	failWriter,
	markTurn,
	newState,
	recordDecided,
	refreshStatuses,
	type SessionState,
} from "./contract";
import { computeDelta, DEFAULT_DELTA_OPTIONS, type DeltaOptions, type Entry } from "./delta";
import { type Baseline, captureBaseline, collectDone, type GitRunner, runGit } from "./done";
import { type BoardPaths, readState, removeState, takeControl, writeState } from "./store";
import { buildUpdatePrompt, parseWriterReply } from "./summary";

/** A model conversation that persists across updates (see src/omp-runner.ts). */
export interface ModelRunner {
	/** `provider/id` actually used. */
	readonly resolved: string;
	/** Sends one user turn and returns the assistant's text. */
	run(prompt: string): Promise<string>;
	dispose(): Promise<void>;
}

/** Tracking settings stored in the omp session itself, so resuming it resumes tracking. */
export interface Persisted {
	enabled: boolean;
	model: string;
	baseline: Baseline;
}

export interface SessionMeta {
	sessionId: string;
	title: string;
	cwd: string;
	sessionFile: string | null;
	pid: number;
	pane: number | null;
}

export interface TrackerDeps {
	paths: BoardPaths;
	now: () => string;
	branch: () => readonly Entry[];
	createRunner: (model: string, sessionId: string) => Promise<ModelRunner>;
	persist: (p: Persisted) => void;
	log: (message: string) => void;
	git?: GitRunner;
	sleep?: (ms: number) => Promise<void>;
	/** Waits before the 2nd, 3rd, … attempt of one writer update. */
	retryDelaysMs?: readonly number[];
	delta?: DeltaOptions;
}

export const DEFAULT_RETRY_DELAYS_MS = [3_000, 10_000];

function message(error: unknown): string {
	return error instanceof Error ? error.message : String(error);
}

export class Tracker {
	readonly #deps: TrackerDeps;
	readonly #meta: SessionMeta;
	#persisted: Persisted | null;
	#state: SessionState | null = null;
	#runner: ModelRunner | null = null;
	#writes: Promise<void> = Promise.resolve();
	#draining = false;
	/** Decided items (counting dropped ones) already sent to the writer; null until first derived. */
	#decidedSent: number | null = null;
	#dirty = false;
	#disposed = false;

	constructor(deps: TrackerDeps, meta: SessionMeta, persisted: Persisted | null) {
		this.#deps = deps;
		this.#meta = meta;
		this.#persisted = persisted;
	}

	get enabled(): boolean {
		return this.#persisted?.enabled === true && !this.#disposed;
	}

	get model(): string | undefined {
		return this.#persisted?.model;
	}

	get state(): SessionState | null {
		return this.#state;
	}

	/** Restores tracking for a session that had it on (a resume, or omp restarting). */
	async resume(): Promise<void> {
		if (!this.enabled || this.#persisted === null) return;
		// The board removed this session while no backend ran for it: stay off.
		const request = await takeControl(this.#deps.paths, this.#meta.sessionId);
		if (request?.action === "untrack") {
			this.#persisted = { ...this.#persisted, enabled: false };
			this.#deps.persist(this.#persisted);
			await removeState(this.#deps.paths, this.#meta.sessionId);
			this.#deps.log("tracking was removed from the board while the session was closed");
			return;
		}
		this.#state = await this.#loadOrCreate(this.#persisted.model);
		this.#state.live = true;
		this.#state.endedAt = null;
		this.#state.writer.state = this.#state.writer.state === "disabled" ? "idle" : this.#state.writer.state;
		this.#touch();
		await this.#save();
	}

	async enable(model: string): Promise<void> {
		const baseline = await captureBaseline(this.#meta.cwd, this.#deps.git ?? runGit);
		this.#persisted = { enabled: true, model, baseline };
		this.#deps.persist(this.#persisted);
		this.#state = await this.#loadOrCreate(model);
		this.#state.tracking = true;
		this.#state.live = true;
		this.#state.endedAt = null;
		this.#state.writer.model = model;
		this.#state.writer.state = "idle";
		this.#state.done = await collectDone(baseline, this.#deps.now(), this.#deps.git ?? runGit);
		this.#touch();
		refreshStatuses(this.#state);
		await this.#save();
		this.trigger();
	}

	async disable(): Promise<void> {
		if (this.#persisted) {
			this.#persisted = { ...this.#persisted, enabled: false };
			this.#deps.persist(this.#persisted);
		}
		await this.#closeRunner();
		if (this.#state) {
			this.#state.tracking = false;
			this.#state.writer.state = "disabled";
			this.#touch();
			await this.#save();
		}
	}

	async setModel(model: string): Promise<void> {
		if (!this.#persisted) return;
		this.#persisted = { ...this.#persisted, model };
		this.#deps.persist(this.#persisted);
		await this.#closeRunner();
		if (this.#state) {
			this.#state.writer.model = model;
			this.#state.writer.resolved = null;
			await this.#save();
		}
	}

	/** The human submitted `text`: recorded verbatim before the run starts. */
	async onInput(text: string): Promise<void> {
		if (!this.enabled || !this.#state) return;
		if (!recordDecided(this.#state, text, this.#deps.now())) return;
		this.#touch();
		await this.#save();
	}

	/** An agent run finished: Done is read from git and written before the writer starts. */
	async onRunEnd(): Promise<void> {
		if (!this.enabled || !this.#state || !this.#persisted) return;
		markTurn(this.#state);
		this.#state.done = await collectDone(this.#persisted.baseline, this.#deps.now(), this.#deps.git ?? runGit);
		this.#touch();
		await this.#save();
		this.trigger();
	}

	/** Keeps `heartbeatAt` current and applies frontend requests. */
	async heartbeat(): Promise<void> {
		if (!this.enabled || !this.#state) return;
		const request = await takeControl(this.#deps.paths, this.#meta.sessionId);
		if (request?.action === "untrack") {
			await this.disable();
			await this.#writes;
			await removeState(this.#deps.paths, this.#meta.sessionId);
			this.#state = null;
			this.#deps.log("tracking removed from the board");
			return;
		}
		this.#touch();
		await this.#save();
	}

	async shutdown(): Promise<void> {
		this.#disposed = true;
		await this.#closeRunner();
		if (this.#state && this.#state.tracking) {
			this.#state.live = false;
			this.#state.endedAt = this.#deps.now();
			if (this.#state.writer.state === "running") this.#state.writer.state = "idle";
			refreshStatuses(this.#state);
			await this.#save();
		}
		await this.#writes;
	}

	/** Starts a writer update, or marks one due when an update is already running. */
	trigger(): void {
		if (!this.enabled) return;
		if (this.#draining) {
			this.#dirty = true;
			return;
		}
		this.#draining = true;
		void this.#drain().finally(() => {
			this.#draining = false;
		});
	}

	/** Resolves once no writer update is running or due (tests, shutdown). */
	async idle(): Promise<void> {
		while (this.#draining) await Bun.sleep(5);
		await this.#writes;
	}

	async #drain(): Promise<void> {
		do {
			this.#dirty = false;
			try {
				await this.#update();
			} catch (error) {
				this.#deps.log(`writer update crashed: ${message(error)}`);
			}
		} while (this.#dirty && this.enabled);
	}

	async #update(): Promise<void> {
		const state = this.#state;
		const persisted = this.#persisted;
		if (!state || !persisted || !this.enabled) return;
		const cursor = state.writer.lastDelta?.toEntry ?? null;
		const firstUpdate = state.writer.lastDelta === null;
		if (!firstUpdate && state.writer.coveredTurn >= state.turn) return;

		const delta = computeDelta(this.#deps.branch(), cursor, this.#deps.delta ?? DEFAULT_DELTA_OPTIONS);
		// Messages typed while an update runs belong to the next one: count them
		// at the start, not by the time the update finishes.
		const decidedTotal = state.decided.dropped + state.decided.items.length;
		if (this.#decidedSent === null) {
			const since = state.columns.goal.updatedAt;
			const sent = since === null ? 0 : state.decided.items.filter(item => item.at <= since).length;
			this.#decidedSent = state.decided.dropped + sent;
		}
		const unsent = Math.min(state.decided.items.length, Math.max(0, decidedTotal - this.#decidedSent));
		const newDecided = state.decided.items.slice(state.decided.items.length - unsent).map(item => item.text);
		const target = state.turn;

		state.writer.state = "running";
		await this.#save();

		const delays = this.#deps.retryDelaysMs ?? DEFAULT_RETRY_DELAYS_MS;
		const sleep = this.#deps.sleep ?? Bun.sleep;
		let prompt = buildUpdatePrompt(state, delta, newDecided);
		let lastError = "no attempt";
		for (let attempt = 0; attempt <= delays.length; attempt++) {
			if (attempt > 0) await sleep(delays[attempt - 1] ?? 0);
			if (!this.enabled || this.#state !== state) return;
			try {
				this.#runner ??= await this.#deps.createRunner(persisted.model, this.#meta.sessionId);
				state.writer.resolved = this.#runner.resolved;
				const reply = await this.#runner.run(prompt);
				const parsed = parseWriterReply(reply);
				if (!parsed.ok) {
					lastError = parsed.error;
					prompt = `Your previous reply was rejected: ${parsed.error}. Reply with the JSON object only.`;
					continue;
				}
				if (!this.enabled || this.#state !== state) return;
				state.writer.lastDelta = {
					fromEntry: delta.fromEntry,
					toEntry: delta.toEntry,
					entries: delta.entries,
					bytes: delta.bytes,
					reset: delta.reset,
				};
				applyColumns(state, parsed.values, target, this.#deps.now());
				this.#decidedSent = decidedTotal;
				await this.#save();
				return;
			} catch (error) {
				lastError = message(error);
				await this.#closeRunner();
			}
		}
		if (!this.enabled || this.#state !== state) return;
		failWriter(state, lastError, this.#deps.now());
		this.#deps.log(`writer failed: ${lastError}`);
		await this.#save();
	}

	async #loadOrCreate(model: string): Promise<SessionState> {
		const existing = await readState(this.#deps.paths, this.#meta.sessionId);
		const state =
			existing ??
			newState({
				sessionId: this.#meta.sessionId,
				title: this.#meta.title,
				cwd: this.#meta.cwd,
				sessionFile: this.#meta.sessionFile,
				pid: this.#meta.pid,
				pane: this.#meta.pane,
				model,
				now: this.#deps.now(),
			});
		state.title = this.#meta.title;
		state.sessionFile = this.#meta.sessionFile;
		state.backend.pid = this.#meta.pid;
		state.tern.pane = this.#meta.pane;
		return state;
	}

	setTitle(title: string): void {
		this.#meta.title = title;
		if (this.#state) this.#state.title = title;
	}

	#touch(): void {
		if (this.#state) this.#state.heartbeatAt = this.#deps.now();
	}

	#save(): Promise<void> {
		const state = this.#state;
		if (!state) return this.#writes;
		const snapshot = structuredClone(state);
		this.#writes = this.#writes
			.then(() => writeState(this.#deps.paths, snapshot))
			.catch(error => this.#deps.log(`writing state failed: ${message(error)}`));
		return this.#writes;
	}

	async #closeRunner(): Promise<void> {
		const runner = this.#runner;
		this.#runner = null;
		if (runner) {
			try {
				await runner.dispose();
			} catch (error) {
				this.#deps.log(`closing the writer failed: ${message(error)}`);
			}
		}
	}
}
