// Prompt and reply format of the column writer model.

import { COLUMN_KEYS, type ColumnValues, type SessionState } from "./contract";
import type { Delta } from "./delta";

export const COLUMN_MAX_CHARS = 600;

export const WRITER_SYSTEM_PROMPT = `You maintain a status card for one coding-agent session so the human who runs many sessions in parallel can see at a glance where this one stands.

Each update gives you the card as it is, recent facts recorded without a model (the human's own messages, git commits and changed files), and the transcript lines added since your last update. Earlier updates are in your conversation history; rely on them for anything older.

Reply with exactly one JSON object and nothing else:
{"goal": string|null, "inProgress": string|null, "waitingOnMe": string|null, "next": string|null}

- goal: the session's objective in one sentence, plus its acceptance criteria when stated.
- inProgress: what the agent is doing right now, or "idle" when it has stopped.
- waitingOnMe: decisions or inputs the agent needs from the human, quoting its open question when it asked one; "none" when nothing is pending.
- next: what the agent intends to do next.

Rules:
- Use null for a field that is unchanged since your previous update.
- State only what the transcript or the recorded facts support; never invent progress.
- Write in the language the human writes in. Plain text, no Markdown headings. At most ${COLUMN_MAX_CHARS} characters per field.`;

function section(title: string, body: string): string {
	return `## ${title}\n${body.trim() === "" ? "(none)" : body}`;
}

/** The user-turn text for one writer update. */
export function buildUpdatePrompt(state: SessionState, delta: Delta, newDecided: readonly string[]): string {
	const card = COLUMN_KEYS.map(key => `${key}: ${state.columns[key].text ?? "(empty)"}`).join("\n");
	const commits = state.done.commits.slice(0, 20).map(c => `${c.sha.slice(0, 10)} ${c.subject}`);
	const files = state.done.files.slice(0, 40).map(f => `${f.status} ${f.path}`);
	const done = state.done.repo === null ? state.done.error ?? "not a git repository" : [...commits, ...files].join("\n");
	const header = delta.reset
		? "The transcript was rewritten (compaction, branch or clear); this is its current tail, not a continuation."
		: `Transcript lines since your previous update (turn ${state.writer.coveredTurn} → ${state.turn}).`;
	return [
		`Session: ${state.title} (${state.cwd})`,
		section("Card now", card),
		section("Human messages since last update (verbatim)", newDecided.map(t => `- ${t}`).join("\n")),
		section("Git work since tracking started", done),
		section("Transcript", `${header}\n${delta.text}`),
		"Reply with the JSON object only.",
	].join("\n\n");
}

export type ParseResult = { ok: true; values: ColumnValues } | { ok: false; error: string };

function clipColumn(text: string): string {
	const trimmed = text.trim();
	return trimmed.length <= COLUMN_MAX_CHARS ? trimmed : `${trimmed.slice(0, COLUMN_MAX_CHARS - 1)}…`;
}

/** Extracts and validates the JSON object from a writer reply (code fences and surrounding prose tolerated). */
export function parseWriterReply(reply: string): ParseResult {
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
	const values: ColumnValues = { goal: null, inProgress: null, waitingOnMe: null, next: null };
	for (const key of COLUMN_KEYS) {
		const value: unknown = key in parsed ? Reflect.get(parsed, key) : null;
		if (value === null || value === undefined) continue;
		if (typeof value !== "string") return { ok: false, error: `field ${key} is not a string or null` };
		if (value.trim() !== "") values[key] = clipColumn(value);
	}
	return { ok: true, values };
}
