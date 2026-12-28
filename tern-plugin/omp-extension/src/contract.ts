// Data contract v2 shared with frontends (docs/contract.md,
// schema/session.v2.schema.json). Everything here is pure: no I/O.

import type { ColumnDef, ColumnMethod, ColumnSource, Preset, TrackingMode } from "./config";
import type { Tasks } from "./tasks";

export const SESSION_SCHEMA = "omp-session-board/session@2";
export const CONTROL_SCHEMA = "omp-session-board/control@1";
export const MODELS_SCHEMA = "omp-session-board/models@1";

/** Most recent user messages kept in `messages.items`; older ones are counted in `dropped`. */
export const MESSAGES_LIMIT = 200;

export type ColumnStatus = "pending" | "fresh" | "stale" | "failed";

/** What the agent is doing, from omp's own events (no model involved). */
export type ActivityState = "idle" | "working" | "waiting" | "done" | "failed";

/**
 * What an attention column says waits on the human, as the writer reads it:
 * something to choose, answer or approve (`decide`), only a step the human
 * takes themselves (`act`), or nothing (`none`).
 */
export const ATTENTION_KINDS = ["decide", "act", "none"] as const;
export type AttentionKind = (typeof ATTENTION_KINDS)[number];

export interface Activity {
	state: ActivityState;
	since: string;
	/** First line of the agent's last reply. */
	message: string | null;
	/** What the agent is waiting on (`waiting` only). */
	question: string | null;
}

export interface ColumnItem {
	text: string;
	detail: string | null;
	icon: string | null;
	at: string | null;
}

export interface ColumnState {
	id: string;
	label: string;
	icon: string;
	method: ColumnMethod;
	source: ColumnSource;
	height: number;
	attention: boolean;
	/** `items` for list sources shown raw; `text` otherwise. */
	text: string | null;
	/** The writer's reading of an attention prompt column; null when unclassified. */
	attentionKind: AttentionKind | null;
	items: ColumnItem[] | null;
	updatedAt: string | null;
	/** Last `turn` this column was written or confirmed for. */
	coversTurn: number;
	/** Reanalysis omitted this attention column, even if the turn did not change. */
	unconfirmed?: true;
	status: ColumnStatus;
	error: string | null;
}

export interface DeltaInfo {
	fromEntry: string | null;
	toEntry: string | null;
	entries: number;
	bytes: number;
	reset: boolean;
}

export type WriterState = "idle" | "running" | "failed" | "disabled";

export interface WriterInfo {
	model: string;
	resolved: string | null;
	state: WriterState;
	coveredTurn: number;
	/** Last completed turn invalidated by an interruption, including turn zero. */
	invalidatedThrough?: number;
	lastRunAt: string | null;
	lastError: string | null;
	lastDelta: DeltaInfo | null;
	/** Automatic retries scheduled since the last successful update. */
	retries: number;
	/** When the next automatic retry runs; null when none is scheduled. */
	retryAt: string | null;
}

export interface MessageItem {
	at: string;
	text: string;
	/** The matching user entry, once omp has appended it to the branch. */
	entryId?: string;
}

export interface SessionState {
	schema: typeof SESSION_SCHEMA;
	sessionId: string;
	title: string;
	cwd: string;
	sessionFile: string | null;
	/**
	 * `version`: the extension's, absent from files of backends before 0.4.0; `commit`: the commit its
	 * plugin was installed from, when the board's updater installed it.
	 */
	backend: { kind: string; pid: number; version?: string; commit?: string };
	tern: { pane: number | null };
	/** False: presence only (no columns, no writer); the session is listed but not summarised. */
	tracking: boolean;
	/** Absent on older backends. Presence alone never implies a content mode. */
	trackingMode?: TrackingMode;
	tasks?: Tasks;
	live: boolean;
	startedAt: string;
	heartbeatAt: string;
	endedAt: string | null;
	activity: Activity;
	/** Completed agent runs since tracking started. */
	turn: number;
	resume: { argv: string[]; cwd: string };
	preset: { id: string; name: string } | null;
	/** The user's own messages, verbatim, while tracking. */
	messages: { items: MessageItem[]; dropped: number };
	columns: ColumnState[];
	writer: WriterInfo;
}

export type ControlAction = "track" | "track-actions" | "untrack" | "retry";

export interface ControlRequest {
	schema: typeof CONTROL_SCHEMA;
	action: ControlAction;
	mode?: "full";
	at: string;
}

export interface NewStateInput {
	sessionId: string;
	title: string;
	cwd: string;
	sessionFile: string | null;
	backend: SessionState["backend"];
	pane: number | null;
	model: string;
	now: string;
}

export function newState(input: NewStateInput): SessionState {
	return {
		schema: SESSION_SCHEMA,
		sessionId: input.sessionId,
		title: input.title,
		cwd: input.cwd,
		sessionFile: input.sessionFile,
		backend: input.backend,
		tern: { pane: input.pane },
		tracking: false,
		trackingMode: "basic",
		live: true,
		startedAt: input.now,
		heartbeatAt: input.now,
		endedAt: null,
		activity: { state: "idle", since: input.now, message: null, question: null },
		turn: 0,
		resume: { argv: ["omp", "--resume", input.sessionId], cwd: input.cwd },
		preset: null,
		messages: { items: [], dropped: 0 },
		columns: [],
		writer: {
			model: input.model,
			resolved: null,
			state: "disabled",
			coveredTurn: 0,
			lastRunAt: null,
			lastError: null,
			lastDelta: null,
			retries: 0,
			retryAt: null,
		},
	};
}

/** Drops every tracking field, keeping the presence part (identity, liveness, activity). */
export function clearTracking(state: SessionState): void {
	state.tracking = false;
	state.trackingMode = "basic";
	delete state.tasks;
	state.turn = 0;
	state.preset = null;
	state.messages = { items: [], dropped: 0 };
	state.columns = [];
	state.writer = {
		model: state.writer.model,
		resolved: null,
		state: "disabled",
		coveredTurn: 0,
		lastRunAt: null,
		lastError: null,
		lastDelta: null,
		retries: 0,
		retryAt: null,
	};
}

/**
 * Lays the columns out as `preset` defines them. A column that keeps its id,
 * method and source keeps its value; any other is new and pending.
 */
export function applyPreset(state: SessionState, preset: Preset): void {
	const old = new Map(state.columns.map(c => [c.id, c]));
	state.preset = { id: preset.id, name: preset.name };
	state.columns = preset.columns.map(def => {
		const prev = old.get(def.id);
		const same = prev && prev.method === def.method && prev.source === def.source;
		return {
			id: def.id,
			label: def.label,
			icon: def.icon,
			method: def.method,
			source: def.source,
			height: def.height,
			attention: def.attention,
			text: same ? prev.text : null,
			attentionKind: same ? (prev.attentionKind ?? null) : null,
			items: same ? prev.items : null,
			updatedAt: same ? prev.updatedAt : null,
			coversTurn: same ? prev.coversTurn : 0,
			unconfirmed: same ? prev.unconfirmed : undefined,
			status: same ? prev.status : "pending",
			error: same ? prev.error : null,
		};
	});
	refreshStatuses(state);
}

/** Whether `preset` would lay the columns out differently from now. */
export function presetChanged(state: SessionState, preset: Preset): boolean {
	if (state.preset?.id !== preset.id || state.preset.name !== preset.name) return true;
	if (state.columns.length !== preset.columns.length) return true;
	return preset.columns.some((def: ColumnDef, i) => {
		const c = state.columns[i];
		return (
			!c ||
			c.id !== def.id ||
			c.label !== def.label ||
			c.icon !== def.icon ||
			c.method !== def.method ||
			c.source !== def.source ||
			c.height !== def.height ||
			c.attention !== def.attention
		);
	});
}

/**
 * Whether a submitted line is a user message to record. Slash commands,
 * `!`/`$` shell and python lines, and blank input are operator commands, not
 * conversation, and are left out.
 */
export function isMessageText(text: string): boolean {
	const trimmed = text.trim();
	return trimmed !== "" && !/^[/!$]/.test(trimmed);
}

/** Appends the user's message verbatim (outer whitespace trimmed). */
export function recordMessage(state: SessionState, text: string, now: string): boolean {
	if (!state.tracking || state.trackingMode === "actions" || !isMessageText(text)) return false;
	state.messages.items.push({ at: now, text: text.trim() });
	const over = state.messages.items.length - MESSAGES_LIMIT;
	if (over > 0) {
		state.messages.items.splice(0, over);
		state.messages.dropped += over;
	}
	return true;
}

/** The column still belongs to the writer's last valid update. */
export function matchesWriter(col: ColumnState, writer: WriterInfo): boolean {
	return !col.unconfirmed && col.coversTurn === writer.coveredTurn && col.coversTurn > (writer.invalidatedThrough ?? -1);
}

/**
 * Recomputes the writer columns' status from `turn` and the writer state: a
 * column covering the latest turn is fresh; a behind column is failed when
 * its own update or the writer failed, stale otherwise; one never written is
 * pending until analyzed, then stale if left unconfirmed. Deterministic
 * columns (raw, command) set their status directly.
 */
export function refreshStatuses(state: SessionState): void {
	for (const col of state.columns) {
		if (col.method !== "prompt") continue;
		if (state.writer.state === "failed") col.status = "failed";
		else if (state.writer.state === "idle" && col.updatedAt !== null && col.coversTurn === state.turn && matchesWriter(col, state.writer)) col.status = "fresh";
		else if (col.updatedAt === null && col.status !== "stale") col.status = "pending";
		else col.status = "stale";
	}
}

/** One finished agent run: the writer columns fall behind until the writer catches up. */
export function markTurn(state: SessionState): void {
	state.turn += 1;
	refreshStatuses(state);
}

/** One writer reply value: the column's text, and for an attention column what it asks. */
export interface ColumnValue {
	text: string;
	kind: AttentionKind | null;
}

/** Writer reply values by column id; `null` means "unchanged". */
export type ColumnValues = Record<string, ColumnValue | null>;

/** Applies a successful writer reply covering `coveredTurn` to the prompt columns. */
export function applyColumns(state: SessionState, values: ColumnValues, coveredTurn: number, now: string): void {
	for (const col of state.columns) {
		if (col.method !== "prompt") continue;
		const value = values[col.id];
		// Only an explicit null confirms the previous value. After an
		// interruption no old request for attention can be confirmed this way.
		if (col.attention && (value === undefined || (value === null && !matchesWriter(col, state.writer)))) {
			// Even the first omission has been analyzed. Keep its timestamp and
			// coverage untouched without billing for it again on every resume.
			col.unconfirmed = true;
			col.status = "stale";
			continue;
		}
		if (value) {
			delete col.unconfirmed;
			col.text = value.text;
			col.attentionKind = col.attention ? value.kind : null;
		}
		col.updatedAt = now;
		col.error = null;
		col.coversTurn = Math.max(col.coversTurn, coveredTurn);
	}
	state.writer.coveredTurn = Math.max(state.writer.coveredTurn, coveredTurn);
	state.writer.state = "idle";
	state.writer.lastError = null;
	state.writer.lastRunAt = now;
	state.writer.retries = 0;
	state.writer.retryAt = null;
	refreshStatuses(state);
}

/**
 * The update failed; `retryAt` is when the writer tries again by itself, null
 * when it waits for the next run (no retries left, or none configured).
 */
export function failWriter(state: SessionState, error: string, now: string, retryAt: string | null): void {
	state.writer.state = "failed";
	state.writer.lastError = error;
	state.writer.lastRunAt = now;
	if (retryAt !== null) state.writer.retries += 1;
	state.writer.retryAt = retryAt;
	refreshStatuses(state);
}

export function setActivity(state: SessionState, next: Partial<Activity> & { state: ActivityState }, now: string): boolean {
	const a = state.activity;
	const message = next.message === undefined ? a.message : next.message;
	const question = next.state === "waiting" ? (next.question ?? a.question) : null;
	if (a.state === next.state && a.message === message && a.question === question) return false;
	state.activity = { state: next.state, since: a.state === next.state ? a.since : now, message, question };
	return true;
}

export function isControlRequest(value: unknown): value is ControlRequest {
	if (typeof value !== "object" || value === null) return false;
	if (!("schema" in value) || !("action" in value) || !("at" in value)) return false;
	return (
		value.schema === CONTROL_SCHEMA &&
		(value.action === "track" || value.action === "track-actions" || value.action === "untrack" || value.action === "retry") &&
		(!("mode" in value) || (value.action === "track" && value.mode === "full")) &&
		typeof value.at === "string"
	);
}
