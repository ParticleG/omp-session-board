// What the column writer reads each update: the primary transcript entries
// added since its last successful update, rendered as compact text. When the
// cursor is no longer on the branch (compaction, /branch, /tree, /clear), the
// delta restarts from the latest compaction summary and the recent tail.

import { isRecord } from "./guards";

/** The subset of omp session entries the delta reads; other fields are ignored. */
export interface Entry {
	type: string;
	id: string;
	[key: string]: unknown;
}

export interface DeltaOptions {
	/** Byte budget of the rendered delta; the oldest lines are dropped first. */
	maxBytes: number;
	/** Per-block cap for tool arguments and results. */
	maxBlock: number;
}

export const DEFAULT_DELTA_OPTIONS: DeltaOptions = { maxBytes: 48_000, maxBlock: 600 };

export interface Delta {
	text: string;
	/** Entry id the delta starts after (null: from the start, or a reset). */
	fromEntry: string | null;
	/** Last entry included; the next cursor. */
	toEntry: string | null;
	/** Number of entries rendered. */
	entries: number;
	bytes: number;
	/** The cursor was not on the branch: this delta replays a bounded tail. */
	reset: boolean;
}

function record(value: unknown): Record<string, unknown> | undefined {
	return isRecord(value) ? value : undefined;
}

function str(value: unknown): string | undefined {
	return typeof value === "string" ? value : undefined;
}

function clip(text: string, max: number): string {
	const flat = text.replace(/\s+/g, " ").trim();
	return flat.length <= max ? flat : `${flat.slice(0, max)}… [${flat.length - max} more chars]`;
}

/**
 * Like `clip`, keeping the line breaks of prose (lists, quoted options) so the
 * writer can quote them as written; blank lines and runs of spaces are
 * squeezed, and lines after the first are indented under their entry.
 */
function clipLines(text: string, max: number): string {
	const joined = text
		.split("\n")
		.map(line => line.replace(/\s+/g, " ").trim())
		.filter(line => line !== "")
		.join("\n  ");
	return joined.length <= max ? joined : `${joined.slice(0, max)}… [${joined.length - max} more chars]`;
}

function contentText(content: unknown, max: number, cut: (text: string, max: number) => string = clip): string {
	if (typeof content === "string") return cut(content, max);
	if (!Array.isArray(content)) return "";
	const parts: string[] = [];
	for (const block of content) {
		const b = record(block);
		if (!b) continue;
		if (b.type === "text" && typeof b.text === "string") parts.push(b.text);
		else if (b.type === "image") parts.push("[image]");
	}
	return cut(parts.join("\n"), max);
}

function argsText(args: unknown, max: number): string {
	if (args === undefined) return "";
	try {
		return clip(JSON.stringify(args), max);
	} catch {
		return "[unserializable arguments]";
	}
}

/** One entry as transcript lines; empty when the entry carries no conversation. */
export function renderEntry(entry: Entry, opts: DeltaOptions): string[] {
	switch (entry.type) {
		case "message": {
			const message = record(entry.message);
			if (!message) return [];
			const role = str(message.role);
			if (role === "user") {
				const text = contentText(message.content, opts.maxBytes, clipLines);
				return text ? [`USER: ${text}`] : [];
			}
			if (role === "assistant") {
				const lines: string[] = [];
				if (Array.isArray(message.content)) {
					for (const block of message.content) {
						const b = record(block);
						if (!b) continue;
						if (b.type === "text" && typeof b.text === "string" && b.text.trim()) {
							lines.push(`ASSISTANT: ${clipLines(b.text, opts.maxBytes)}`);
						} else if (b.type === "toolCall") {
							lines.push(`TOOL CALL ${str(b.name) ?? "?"} ${argsText(b.arguments, opts.maxBlock)}`.trimEnd());
						}
					}
				}
				const error = str(message.errorMessage);
				if (message.stopReason === "error" && error) lines.push(`ASSISTANT ERROR: ${clip(error, opts.maxBlock)}`);
				return lines;
			}
			if (role === "toolResult") {
				const name = str(message.toolName) ?? "?";
				const failed = message.isError === true ? " (error)" : "";
				return [`TOOL RESULT ${name}${failed}: ${contentText(message.content, opts.maxBlock)}`];
			}
			if (role === "bashExecution") {
				const code = typeof message.exitCode === "number" ? ` → exit ${message.exitCode}` : "";
				return [`USER SHELL: ${clip(str(message.command) ?? "", opts.maxBlock)}${code}`];
			}
			return [];
		}
		case "custom_message": {
			const text = contentText(entry.content, opts.maxBlock);
			return text ? [`NOTE (${str(entry.customType) ?? "custom"}): ${text}`] : [];
		}
		case "compaction":
			return [`EARLIER CONVERSATION (compacted): ${clipLines(str(entry.summary) ?? "", opts.maxBytes)}`];
		case "branch_summary":
			return [`ABANDONED BRANCH SUMMARY: ${clip(str(entry.summary) ?? "", opts.maxBlock * 4)}`];
		default:
			return [];
	}
}

/** Keeps the newest lines within `maxBytes`, marking what was dropped. */
function fit(lines: string[], maxBytes: number): string {
	const encoder = new TextEncoder();
	const kept: string[] = [];
	let bytes = 0;
	let i = lines.length - 1;
	for (; i >= 0; i--) {
		const line = lines[i] ?? "";
		const size = encoder.encode(line).length + 1;
		if (bytes + size > maxBytes && kept.length > 0) break;
		kept.push(line);
		bytes += size;
	}
	kept.reverse();
	if (i >= 0) kept.unshift(`[… ${i + 1} earlier lines omitted]`);
	return kept.join("\n");
}

/**
 * The delta of `branch` after `cursor`. A null cursor (first update) or a
 * cursor missing from the branch replays from the latest compaction entry,
 * bounded by `maxBytes`.
 */
export function computeDelta(branch: readonly Entry[], cursor: string | null, opts: DeltaOptions = DEFAULT_DELTA_OPTIONS): Delta {
	let start = 0;
	let reset = false;
	if (cursor !== null) {
		const at = branch.findIndex(e => e.id === cursor);
		if (at >= 0) start = at + 1;
		else reset = true;
	}
	if (cursor === null || reset) {
		for (let i = branch.length - 1; i >= 0; i--) {
			if (branch[i]?.type === "compaction") {
				start = i;
				break;
			}
		}
	}
	const slice = branch.slice(start);
	const lines: string[] = [];
	for (const entry of slice) {
		// Keep abandoned branch notes available to raw columns, never as task evidence.
		if (entry.type !== "branch_summary") lines.push(...renderEntry(entry, opts));
	}
	const text = fit(lines, opts.maxBytes);
	return {
		text,
		fromEntry: reset ? null : cursor,
		toEntry: slice.at(-1)?.id ?? (reset ? null : cursor),
		entries: slice.length,
		bytes: new TextEncoder().encode(text).length,
		reset,
	};
}
