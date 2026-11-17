// Data contract v1 shared with frontends (see docs/contract.md and
// schema/session.v1.schema.json). Everything here is pure: no I/O.

export const SESSION_SCHEMA = "omp-session-board/session@1";
export const CONTROL_SCHEMA = "omp-session-board/control@1";

/** Most recent user messages kept in `decided.items`; older ones are counted in `dropped`. */
export const DECIDED_LIMIT = 200;

export type ColumnKey = "goal" | "inProgress" | "waitingOnMe" | "next";
export const COLUMN_KEYS: readonly ColumnKey[] = ["goal", "inProgress", "waitingOnMe", "next"];

export type ColumnStatus = "pending" | "fresh" | "stale" | "failed";

export interface Column {
	text: string | null;
	updatedAt: string | null;
	/** Last `turn` this column was written or confirmed for. */
	coversTurn: number;
	status: ColumnStatus;
}

export interface DecidedItem {
	at: string;
	text: string;
}

export interface DoneCommit {
	sha: string;
	subject: string;
}

export interface DoneFile {
	path: string;
	status: string;
}

export interface Done {
	updatedAt: string | null;
	repo: string | null;
	baseline: string | null;
	head: string | null;
	commits: DoneCommit[];
	files: DoneFile[];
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
	lastRunAt: string | null;
	lastError: string | null;
	lastDelta: DeltaInfo | null;
}

export interface SessionState {
	schema: typeof SESSION_SCHEMA;
	sessionId: string;
	title: string;
	cwd: string;
	sessionFile: string | null;
	backend: { kind: string; pid: number };
	tern: { pane: number | null };
	tracking: boolean;
	live: boolean;
	startedAt: string;
	heartbeatAt: string;
	endedAt: string | null;
	/** Completed agent runs since tracking started. */
	turn: number;
	resume: { argv: string[]; cwd: string };
	decided: { updatedAt: string | null; items: DecidedItem[]; dropped: number };
	done: Done;
	columns: Record<ColumnKey, Column>;
	writer: WriterInfo;
}

export interface ControlRequest {
	schema: typeof CONTROL_SCHEMA;
	action: "untrack";
	at: string;
}

export interface NewStateInput {
	sessionId: string;
	title: string;
	cwd: string;
	sessionFile: string | null;
	pid: number;
	pane: number | null;
	model: string;
	now: string;
}

function emptyColumn(): Column {
	return { text: null, updatedAt: null, coversTurn: 0, status: "pending" };
}

export function newState(input: NewStateInput): SessionState {
	return {
		schema: SESSION_SCHEMA,
		sessionId: input.sessionId,
		title: input.title,
		cwd: input.cwd,
		sessionFile: input.sessionFile,
		backend: { kind: "omp", pid: input.pid },
		tern: { pane: input.pane },
		tracking: true,
		live: true,
		startedAt: input.now,
		heartbeatAt: input.now,
		endedAt: null,
		turn: 0,
		resume: { argv: ["omp", "--resume", input.sessionId], cwd: input.cwd },
		decided: { updatedAt: null, items: [], dropped: 0 },
		done: { updatedAt: null, repo: null, baseline: null, head: null, commits: [], files: [], error: null },
		columns: { goal: emptyColumn(), inProgress: emptyColumn(), waitingOnMe: emptyColumn(), next: emptyColumn() },
		writer: {
			model: input.model,
			resolved: null,
			state: "idle",
			coveredTurn: 0,
			lastRunAt: null,
			lastError: null,
			lastDelta: null,
		},
	};
}

/**
 * Whether a submitted line is a user decision to record. Slash commands,
 * `!`/`$` shell and python lines, and blank input are operator commands, not
 * conversation, and are left out.
 */
export function isDecisionText(text: string): boolean {
	const trimmed = text.trim();
	if (trimmed === "") return false;
	return !/^[/!$]/.test(trimmed);
}

/** Appends the user's message verbatim (untrimmed text is stored trimmed of outer whitespace only). */
export function recordDecided(state: SessionState, text: string, now: string): boolean {
	if (!isDecisionText(text)) return false;
	state.decided.items.push({ at: now, text: text.trim() });
	const over = state.decided.items.length - DECIDED_LIMIT;
	if (over > 0) {
		state.decided.items.splice(0, over);
		state.decided.dropped += over;
	}
	state.decided.updatedAt = now;
	return true;
}

/**
 * Recomputes every column's status from `turn` and the writer state:
 * a column covering the latest turn is fresh; a behind column is failed when
 * the writer's last attempt failed, stale otherwise; a column never written
 * and not failed is pending.
 */
export function refreshStatuses(state: SessionState): void {
	for (const key of COLUMN_KEYS) {
		const col = state.columns[key];
		if (col.updatedAt !== null && col.coversTurn >= state.turn) col.status = "fresh";
		else if (state.writer.state === "failed") col.status = "failed";
		else if (col.updatedAt === null) col.status = "pending";
		else col.status = "stale";
	}
}

/** One finished agent run: the LLM columns fall behind until the writer catches up. */
export function markTurn(state: SessionState): void {
	state.turn += 1;
	refreshStatuses(state);
}

export type ColumnValues = Record<ColumnKey, string | null>;

/**
 * Applies a successful writer reply covering `coveredTurn`. A `null` value
 * means "unchanged": the column keeps its text and is confirmed for the turn.
 */
export function applyColumns(state: SessionState, values: ColumnValues, coveredTurn: number, now: string): void {
	for (const key of COLUMN_KEYS) {
		const col = state.columns[key];
		const value = values[key];
		if (value !== null) col.text = value;
		col.updatedAt = now;
		col.coversTurn = Math.max(col.coversTurn, coveredTurn);
	}
	state.writer.coveredTurn = Math.max(state.writer.coveredTurn, coveredTurn);
	state.writer.state = "idle";
	state.writer.lastError = null;
	state.writer.lastRunAt = now;
	refreshStatuses(state);
}

export function failWriter(state: SessionState, error: string, now: string): void {
	state.writer.state = "failed";
	state.writer.lastError = error;
	state.writer.lastRunAt = now;
	refreshStatuses(state);
}

export function isControlRequest(value: unknown): value is ControlRequest {
	if (typeof value !== "object" || value === null) return false;
	const v = value as Record<string, unknown>;
	return v.schema === CONTROL_SCHEMA && v.action === "untrack" && typeof v.at === "string";
}
