// Prompt and reply format of the column writer model. The columns it writes
// come from the active preset, so every update lists them with their
// instructions; the system prompt only fixes the reply format.

import type { ColumnValues } from "./contract";
import type { Delta } from "./delta";

export const COLUMN_MAX_CHARS = 1200;

export const WRITER_SYSTEM_PROMPT = `You maintain a status card for one coding-agent session so the human who runs many sessions in parallel can see at a glance where this one stands.

Each update lists the card's columns with what each must contain and its current value, facts recorded without a model (the human's own messages, git work, and other sources a column names), and the transcript lines added since your last update. Earlier updates are in your conversation history; rely on them for anything older.

Reply with exactly one JSON object and nothing else. Its keys are the column ids of the update; each value is a string, or null when that column is unchanged since your previous update.

Rules:
- State only what the transcript or the recorded facts support; never invent progress.
- Write in the language the human writes in. At most ${COLUMN_MAX_CHARS} characters per column.
- Values are shown as Markdown: short paragraphs, \`-\` lists with one item per line, **bold** and \`code\`; no headings or tables. When you quote the agent, keep its line breaks and list items.`;

export interface PromptColumn {
	id: string;
	label: string;
	prompt: string;
	current: string | null;
	/** The column's own source when it is not the transcript: its name and text. */
	source: { name: string; text: string } | null;
}

export interface UpdateInput {
	title: string;
	cwd: string;
	turn: number;
	coveredTurn: number;
	columns: readonly PromptColumn[];
	newMessages: readonly string[];
	git: string;
	delta: Delta;
}

function section(title: string, body: string): string {
	return `## ${title}\n${body.trim() === "" ? "(none)" : body}`;
}

/** The user-turn text for one writer update. */
export function buildUpdatePrompt(input: UpdateInput): string {
	const columns = input.columns
		.map(c => {
			const lines = [`### ${c.id} (${c.label})`, `Contains: ${c.prompt || c.label}`, `Now: ${c.current ?? "(empty)"}`];
			if (c.source) lines.push(`Source "${c.source.name}":\n${c.source.text.trim() || "(empty)"}`);
			return lines.join("\n");
		})
		.join("\n\n");
	const header = input.delta.reset
		? "The transcript was rewritten (compaction, branch or clear); this is its current tail, not a continuation."
		: `Transcript lines since your previous update (turn ${input.coveredTurn} → ${input.turn}).`;
	return [
		`Session: ${input.title} (${input.cwd})`,
		section("Columns", columns),
		section("Human messages since last update (verbatim)", input.newMessages.map(t => `- ${t}`).join("\n")),
		section("Git work since tracking started", input.git),
		section("Transcript", `${header}\n${input.delta.text}`),
		`Reply with the JSON object only, keys: ${input.columns.map(c => c.id).join(", ")}.`,
	].join("\n\n");
}

export type ParseResult = { ok: true; values: ColumnValues } | { ok: false; error: string };

function clipColumn(text: string): string {
	const trimmed = text.trim();
	return trimmed.length <= COLUMN_MAX_CHARS ? trimmed : `${trimmed.slice(0, COLUMN_MAX_CHARS - 1)}…`;
}

/** Extracts and validates the JSON object from a writer reply (code fences and surrounding prose tolerated). */
export function parseWriterReply(reply: string, ids: readonly string[]): ParseResult {
	const start = reply.indexOf("{");
	const end = reply.lastIndexOf("}");
	if (start < 0 || end <= start) return { ok: false, error: "reply has no JSON object" };
	let parsed: unknown;
	try {
		parsed = JSON.parse(reply.slice(start, end + 1));
	} catch (error) {
		return { ok: false, error: `reply is not valid JSON: ${error instanceof Error ? error.message : String(error)}` };
	}
	if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
		return { ok: false, error: "reply JSON is not an object" };
	}
	const values: ColumnValues = {};
	for (const id of ids) {
		const value: unknown = id in parsed ? Reflect.get(parsed, id) : null;
		values[id] = null;
		if (value === null || value === undefined) continue;
		if (typeof value !== "string") return { ok: false, error: `field ${id} is not a string or null` };
		if (value.trim() !== "") values[id] = clipColumn(value);
	}
	return { ok: true, values };
}
