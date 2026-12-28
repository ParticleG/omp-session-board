// The board configuration shared by every backend and frontend
// (<root>/v1/config.json, docs/contract.md). The backend owns the defaults
// and writes them when no file exists; frontends edit the file. Pure except
// for ConfigFile, which reads the file with an mtime cache.

import * as fs from "node:fs";
import { isRecord } from "./guards";

export const CONFIG_SCHEMA = "omp-session-board/config@1";

export const COLUMN_METHODS = ["raw", "command", "prompt"] as const;
export type ColumnMethod = (typeof COLUMN_METHODS)[number];

export const COLUMN_SOURCES = [
	"transcript",
	"user_messages",
	"assistant_messages",
	"last_assistant",
	"tool_calls",
	"git",
	"none",
] as const;
export type ColumnSource = (typeof COLUMN_SOURCES)[number];

export interface ColumnDef {
	/** Stable key: the column's identity in state files and the writer's reply. */
	id: string;
	/** The column's own name; "" for a built-in one, which frontends name by `id` in the reader's language. */
	label: string;
	icon: string;
	method: ColumnMethod;
	source: ColumnSource;
	/** `command` method: run in the session's folder with the source text on stdin. */
	command: string;
	/** `prompt` method: what the writer model should put in this column. */
	prompt: string;
	/** Lines the column shows before it scrolls. */
	height: number;
	/** Most recent items (or transcript lines) the source keeps. */
	limit: number;
	/** What this column leaves for the human once a turn ends puts the session in Decide or To do. */
	attention: boolean;
}

export interface Preset {
	id: string;
	/** The preset's own name; "" for a built-in one, named by `id`. */
	name: string;
	columns: ColumnDef[];
}

/** Built-in templates have no label: frontends name them by `id`. */
export interface PromptTemplate {
	id: string;
	label: string;
	prompt: string;
}

export interface CommandTemplate {
	id: string;
	label: string;
	command: string;
}

export const DEFAULT_COMMAND_SHELL = process.platform === "win32" ? "pwsh" : "sh";

export type TrackingMode = "basic" | "actions" | "full";
export type ContentMode = Exclude<TrackingMode, "basic">;

export interface BoardConfig {
	schema: typeof CONFIG_SCHEMA;
	/** Missing in old files (sh); null means an unrecognized interpreter, never a platform default. */
	commandShell?: "sh" | "pwsh" | null;
	/** Track every new main session without `/board on`; `/board off` still opts one out. */
	autoTrack: boolean;
	trackingMode: TrackingMode;
	notifyForeground: boolean;
	notifyBackground: boolean;
	/** Keep tracked sessions on the board after their omp process exits. */
	keepExited: boolean;
	/** Days an exited tracked session stays before a frontend deletes its files; 0 keeps it. */
	exitedRetentionDays: number;
	/** A finished session the user has not looked at counts as "done" this long, then "idle". */
	idleAfterMinutes: number;
	/** Writer model or role selector for sessions without their own (`/board model`). */
	writerModel: string;
	/** Model omp switches the writer to when the writer model fails a request; "" for none. */
	writerFallbackModel: string;
	/** Tokens of writer history omp keeps before it compacts it; 0 leaves omp's default. */
	writerHistoryTokens: number;
	/** Automatic retries of a failed writer update; 0 waits for the session's next run. */
	writerRetries: number;
	/** Minutes before the first automatic retry, when the provider names no time. */
	writerRetryMinutes: number;
	/** Doubles the wait for each further retry, up to an hour. */
	writerRetryExponential: boolean;
	activePreset: string;
	presets: Preset[];
	templates: { prompts: PromptTemplate[]; commands: CommandTemplate[] };
}

export const PROMPT_TEMPLATES: PromptTemplate[] = [
	{
		id: "goal",
		label: "",
		prompt: "The session's objective in one sentence, plus its acceptance criteria when the human stated them.",
	},
	{
		id: "in_progress",
		label: "",
		prompt: 'What the agent is doing right now, or "idle" when it has stopped.',
	},
	{
		id: "waiting_on_me",
		label: "",
		prompt:
			'Decisions, answers or steps the agent left to the human, quoting its open question when it asked one; "none" when nothing is pending.',
	},
	{ id: "next", label: "", prompt: "What the agent intends to do next." },
	{
		id: "decisions",
		label: "",
		prompt:
			"Every decision the human made in this session, one per line, newest first, each with the reason when one was given.",
	},
	{
		id: "risks",
		label: "",
		prompt: 'Risks, open problems or unverified claims in the work so far; "none" when there are none.',
	},
	{ id: "summary", label: "", prompt: "Two or three sentences on what this session has done so far." },
	{
		id: "questions",
		label: "",
		prompt: 'Questions still open between the human and the agent; "none" when there are none.',
	},
];

// $input may already have been decoded with the system code page before
// PowerShell switches to UTF-8. Read through the configured console instead.
const sourceLines = "& { while ($null -ne ($line = [Console]::ReadLine())) { $line } }";
const builtins = [
	{ id: "git_diff_stat", sh: "git diff --stat" },
	{ id: "git_status", sh: "git status --short" },
	{ id: "git_log", sh: "git log --oneline -n 10" },
	{ id: "tail", sh: "tail -n 20", pwsh: `${sourceLines} | Select-Object -Last 20` },
	{ id: "grep_todo", sh: "grep -i 'todo' || true", pwsh: `${sourceLines} | Where-Object { $_ -match 'todo' }` },
];

function commandTemplates(shell: "sh" | "pwsh"): CommandTemplate[] {
	return builtins.map(t => ({ id: t.id, label: "", command: t[shell] ?? t.sh }));
}

export const COMMAND_TEMPLATES = commandTemplates(DEFAULT_COMMAND_SHELL);

/** Only an exact built-in is portable. A template id or similar text is not enough. */
export function windowsBuiltin(command: string): string | undefined {
	const match = builtins.find(t => command === t.sh || command === t.pwsh);
	return match?.pwsh ?? match?.sh;
}

function column(partial: Partial<ColumnDef> & Pick<ColumnDef, "id" | "method" | "source">): ColumnDef {
	return { label: "", icon: "note", command: "", prompt: "", height: 3, limit: 20, attention: false, ...partial };
}

function templatePrompt(id: string): string {
	return PROMPT_TEMPLATES.find(t => t.id === id)?.prompt ?? "";
}

export const DEFAULT_PRESETS: Preset[] = [
	{
		id: "status",
		name: "",
		columns: [
			column({ id: "goal", icon: "pin", method: "prompt", source: "transcript", prompt: templatePrompt("goal") }),
			column({ id: "decided", icon: "message", method: "raw", source: "user_messages", height: 4, limit: 50 }),
			column({ id: "done", icon: "commit", method: "raw", source: "git", height: 5, limit: 40 }),
			column({ id: "inProgress", icon: "activity", method: "prompt", source: "transcript", prompt: templatePrompt("in_progress") }),
			column({
				id: "waitingOnMe",
				icon: "bell",
				method: "prompt",
				source: "transcript",
				prompt: templatePrompt("waiting_on_me"),
				attention: true,
			}),
			column({ id: "next", icon: "forward", method: "prompt", source: "transcript", prompt: templatePrompt("next") }),
		],
	},
	{
		id: "compact",
		name: "",
		columns: [
			column({ id: "goal", icon: "pin", method: "prompt", source: "transcript", prompt: templatePrompt("goal") }),
			column({
				id: "waitingOnMe",
				icon: "bell",
				method: "prompt",
				source: "transcript",
				prompt: templatePrompt("waiting_on_me"),
				attention: true,
			}),
			column({ id: "next", icon: "forward", method: "prompt", source: "transcript", prompt: templatePrompt("next") }),
		],
	},
	{
		id: "review",
		name: "",
		columns: [
			column({ id: "goal", icon: "pin", method: "prompt", source: "transcript", prompt: templatePrompt("goal") }),
			column({ id: "diffstat", icon: "diff", method: "command", source: "none", command: "git diff --stat", height: 6 }),
			column({ id: "risks", icon: "warn", method: "prompt", source: "transcript", prompt: templatePrompt("risks") }),
			column({ id: "decided", icon: "message", method: "raw", source: "user_messages", height: 4, limit: 50 }),
		],
	},
];

export function defaultConfig(): BoardConfig {
	return {
		schema: CONFIG_SCHEMA,
		commandShell: DEFAULT_COMMAND_SHELL,
		autoTrack: false,
		trackingMode: "full",
		notifyForeground: false,
		notifyBackground: false,
		keepExited: true,
		exitedRetentionDays: 7,
		idleAfterMinutes: 30,
		writerModel: "@smol",
		writerFallbackModel: "",
		writerHistoryTokens: 64_000,
		writerRetries: 4,
		writerRetryMinutes: 5,
		writerRetryExponential: true,
		activePreset: "status",
		presets: structuredClone(DEFAULT_PRESETS),
		templates: { prompts: structuredClone(PROMPT_TEMPLATES), commands: structuredClone(COMMAND_TEMPLATES) },
	};
}

// ---- parsing: tolerant, field by field; a bad field takes its default ----

function str(value: unknown, fallback: string): string {
	return typeof value === "string" ? value : fallback;
}

function int(value: unknown, fallback: number, min: number, max: number): number {
	return typeof value === "number" && Number.isFinite(value) ? Math.min(max, Math.max(min, Math.round(value))) : fallback;
}

function oneOf<T extends string>(value: unknown, values: readonly T[], fallback: T): T {
	return values.find(v => v === value) ?? fallback;
}

const ID_RE = /^[A-Za-z][A-Za-z0-9_-]{0,39}$/;

export function parseColumn(value: unknown): ColumnDef | null {
	if (!isRecord(value) || typeof value.id !== "string" || !ID_RE.test(value.id)) return null;
	return {
		id: value.id,
		label: str(value.label, ""),
		icon: str(value.icon, "note"),
		method: oneOf(value.method, COLUMN_METHODS, "prompt"),
		source: oneOf(value.source, COLUMN_SOURCES, "transcript"),
		command: str(value.command, ""),
		prompt: str(value.prompt, ""),
		height: int(value.height, 3, 1, 40),
		limit: int(value.limit, 20, 1, 500),
		attention: value.attention === true,
	};
}

function parsePreset(value: unknown): Preset | null {
	if (!isRecord(value) || typeof value.id !== "string" || !ID_RE.test(value.id) || !Array.isArray(value.columns)) return null;
	const seen = new Set<string>();
	const columns: ColumnDef[] = [];
	for (const raw of value.columns) {
		const col = parseColumn(raw);
		if (col && !seen.has(col.id)) {
			seen.add(col.id);
			columns.push(col);
		}
	}
	return { id: value.id, name: str(value.name, ""), columns };
}

function parseList<T>(value: unknown, parse: (v: unknown) => T | null): T[] {
	return Array.isArray(value) ? value.map(parse).filter((v): v is T => v !== null) : [];
}

export function parseConfig(value: unknown): BoardConfig {
	const d = defaultConfig();
	if (!isRecord(value) || value.schema !== CONFIG_SCHEMA) return d;
	const presets = parseList(value.presets, parsePreset);
	const templates = isRecord(value.templates) ? value.templates : {};
	const prompts = parseList(templates.prompts, v =>
		isRecord(v) && typeof v.id === "string" && typeof v.prompt === "string"
			? { id: v.id, label: str(v.label, ""), prompt: v.prompt }
			: null,
	);
	const commands = parseList(templates.commands, v =>
		isRecord(v) && typeof v.id === "string" && typeof v.command === "string"
			? { id: v.id, label: str(v.label, ""), command: v.command }
			: null,
	);
	const commandShell = value.commandShell === undefined || value.commandShell === "sh" || value.commandShell === "pwsh"
		? value.commandShell : null;
	const templateShell = commandShell ?? "sh";
	if (commands.length === 0 && templateShell !== DEFAULT_COMMAND_SHELL) d.templates.commands = commandTemplates(templateShell);
	// A pre-mode config keeps its behavior. Unknown modes never opt into content capture.
	const trackingMode = Object.hasOwn(value, "trackingMode") ? oneOf(value.trackingMode, ["actions", "full"], "basic") : d.trackingMode;
	const config: BoardConfig = {
		schema: CONFIG_SCHEMA,
		commandShell,
		autoTrack: trackingMode === "actions" ? value.autoTrackActions === true : trackingMode === "full" && value.autoTrack === true,
		trackingMode,
		notifyForeground: value.notifyForeground === true,
		notifyBackground: value.notifyBackground === true,
		keepExited: typeof value.keepExited === "boolean" ? value.keepExited : d.keepExited,
		exitedRetentionDays: int(value.exitedRetentionDays, d.exitedRetentionDays, 0, 365),
		idleAfterMinutes: int(value.idleAfterMinutes, d.idleAfterMinutes, 1, 1440),
		writerModel: str(value.writerModel, d.writerModel).trim() || d.writerModel,
		writerFallbackModel: str(value.writerFallbackModel, d.writerFallbackModel).trim(),
		writerHistoryTokens: historyTokens(value.writerHistoryTokens, d.writerHistoryTokens),
		writerRetries: int(value.writerRetries, d.writerRetries, 0, 20),
		writerRetryMinutes: int(value.writerRetryMinutes, d.writerRetryMinutes, 1, 240),
		writerRetryExponential:
			typeof value.writerRetryExponential === "boolean" ? value.writerRetryExponential : d.writerRetryExponential,
		activePreset: str(value.activePreset, d.activePreset),
		presets: presets.length > 0 ? presets : d.presets,
		templates: { prompts: prompts.length > 0 ? prompts : d.templates.prompts, commands: commands.length > 0 ? commands : d.templates.commands },
	};
	if (!config.presets.some(p => p.id === config.activePreset)) config.activePreset = config.presets[0]?.id ?? "status";
	return config;
}

/** At least MIN_HISTORY_TOKENS: below that every update would compact; 0 keeps omp's default. */
export const MIN_HISTORY_TOKENS = 8_000;

function historyTokens(value: unknown, fallback: number): number {
	const n = int(value, fallback, 0, 2_000_000);
	return n === 0 ? 0 : Math.max(MIN_HISTORY_TOKENS, n);
}

/** The longest automatic retry wait without a provider-named time. */
export const MAX_RETRY_WAIT_MS = 60 * 60_000;

/**
 * How long to wait before automatic retry `n` (1-based) of a failed writer
 * update. A provider that names a time (`retry-after-ms=`, as omp reports a
 * usage limit) is waited out, at least a minute; otherwise the configured
 * minutes, doubled per retry up to an hour when exponential.
 */
export function retryWaitMs(config: BoardConfig, n: number, error: string | null): number {
	const named = error ? /retry-after-ms=(\d+)/.exec(error) : null;
	if (named) return Math.max(60_000, Number(named[1]));
	const base = config.writerRetryMinutes * 60_000;
	if (!config.writerRetryExponential) return base;
	return Math.min(base * 2 ** Math.max(0, n - 1), Math.max(base, MAX_RETRY_WAIT_MS));
}

export function activePreset(config: BoardConfig): Preset {
	return config.presets.find(p => p.id === config.activePreset) ?? config.presets[0] ?? structuredClone(DEFAULT_PRESETS[0]!);
}

/** Reads the config file, re-parsing only when it changed; defaults when it is missing or unreadable. */
export class ConfigFile {
	readonly #file: string;
	#stamp = "";
	#config: BoardConfig = defaultConfig();

	constructor(file: string) {
		this.#file = file;
	}

	get file(): string {
		return this.#file;
	}

	exists(): boolean {
		return fs.existsSync(this.#file);
	}

	load(): BoardConfig {
		try {
			const st = fs.statSync(this.#file);
			const stamp = `${st.mtimeMs}:${st.size}`;
			if (stamp !== this.#stamp) {
				this.#config = parseConfig(JSON.parse(fs.readFileSync(this.#file, "utf8")));
				this.#stamp = stamp;
			}
		} catch {
			// Missing or half-written by a non-atomic editor: keep the last good config.
		}
		return this.#config;
	}
}
