// What a column reads from the session: deterministic views of the
// transcript, the user's recorded messages and git. A `raw` column shows a
// source as is, a `command` column pipes its text into a command, and a
// `prompt` column hands it to the writer model.

import type { ColumnSource } from "./config";
import type { ColumnItem, MessageItem } from "./contract";
import { DEFAULT_DELTA_OPTIONS, type Entry, renderEntry } from "./delta";
import type { Done } from "./done";
import { isRecord } from "./guards";

export interface SourceInput {
	branch: readonly Entry[];
	messages: readonly MessageItem[];
	git: Done | null;
}

export interface SourceValue {
	text: string;
	/** Present for list sources, newest first. */
	items: ColumnItem[] | null;
}

function item(text: string, detail: string | null = null, icon: string | null = null, at: string | null = null): ColumnItem {
	return { text, detail, icon, at };
}

/** The agent's text replies, newest first; with `thisRun`, only those after the latest user message. */
function assistantTexts(branch: readonly Entry[], limit: number, thisRun = false): string[] {
	const out: string[] = [];
	for (let i = branch.length - 1; i >= 0 && out.length < limit; i--) {
		const entry = branch[i];
		if (entry?.type !== "message" || !isRecord(entry.message)) continue;
		if (thisRun && entry.message.role === "user") break;
		if (entry.message.role !== "assistant") continue;
		const content = entry.message.content;
		if (!Array.isArray(content)) continue;
		const text = content
			.filter(b => isRecord(b) && b.type === "text" && typeof b.text === "string")
			.map(b => (isRecord(b) && typeof b.text === "string" ? b.text : ""))
			.join("\n")
			.trim();
		if (text) out.push(text);
	}
	return out;
}

/** First line of the agent's latest reply in this run, for the board's card header. */
export function lastAssistantLine(branch: readonly Entry[]): string | null {
	const text = assistantTexts(branch, 1, true)[0];
	if (!text) return null;
	const line = text.split("\n").find(l => l.trim() !== "")?.trim() ?? "";
	return line.length > 200 ? `${line.slice(0, 199)}…` : line || null;
}

function toolCalls(branch: readonly Entry[], limit: number): ColumnItem[] {
	const out: ColumnItem[] = [];
	for (let i = branch.length - 1; i >= 0 && out.length < limit; i--) {
		const entry = branch[i];
		if (entry?.type !== "message" || !isRecord(entry.message) || entry.message.role !== "assistant") continue;
		const content = entry.message.content;
		if (!Array.isArray(content)) continue;
		for (let j = content.length - 1; j >= 0 && out.length < limit; j--) {
			const b = content[j];
			if (!isRecord(b) || b.type !== "toolCall") continue;
			const name = typeof b.name === "string" ? b.name : "tool";
			const args = isRecord(b.arguments) ? b.arguments : {};
			const intent = typeof args.intent === "string" ? args.intent : typeof args.i === "string" ? args.i : null;
			const summary = ["command", "path", "pattern", "query", "url"]
				.map(k => args[k])
				.find((v): v is string => typeof v === "string");
			out.push(item(intent ?? summary ?? name, name, name));
		}
	}
	return out;
}

/** The newest `limit` transcript lines, from the latest compaction on. */
function transcriptTail(branch: readonly Entry[], limit: number): string {
	const lines: string[] = [];
	for (let i = branch.length - 1; i >= 0 && lines.length < limit; i--) {
		const entry = branch[i];
		if (!entry) continue;
		const rendered = renderEntry(entry, DEFAULT_DELTA_OPTIONS);
		for (let j = rendered.length - 1; j >= 0 && lines.length < limit; j--) lines.push(rendered[j] ?? "");
		if (entry.type === "compaction") break;
	}
	return lines.reverse().join("\n");
}

export function gitItems(git: Done): ColumnItem[] {
	return [
		...git.commits.map(c => item(c.subject, c.sha.slice(0, 8), "commit")),
		...git.files.map(f => item(f.path, f.status, "file")),
	];
}

export function readSource(source: ColumnSource, input: SourceInput, limit: number): SourceValue {
	switch (source) {
		case "transcript":
			return { text: transcriptTail(input.branch, limit), items: null };
		case "user_messages": {
			const items = input.messages
				.slice(-limit)
				.reverse()
				.map(m => item(m.text, null, "user", m.at));
			return { text: items.map(i => i.text).join("\n\n"), items };
		}
		case "assistant_messages": {
			const items = assistantTexts(input.branch, limit).map(t => item(t, null, "sparkle"));
			return { text: items.map(i => i.text).join("\n\n"), items };
		}
		case "last_assistant":
			return { text: assistantTexts(input.branch, 1)[0] ?? "", items: null };
		case "tool_calls": {
			const items = toolCalls(input.branch, limit);
			return { text: items.map(i => `${i.detail}: ${i.text}`).join("\n"), items };
		}
		case "git": {
			const git = input.git;
			if (!git) return { text: "", items: [] };
			if (git.error) return { text: git.error, items: [] };
			const items = gitItems(git).slice(0, limit);
			return { text: items.map(i => `${i.detail} ${i.text}`).join("\n"), items };
		}
		case "none":
			return { text: "", items: null };
	}
}
