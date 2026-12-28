import * as fs from "node:fs";
import { basename, isAbsolute, sep } from "node:path";
import { classify, type Hint, type Turn } from "./followup";
import { isRecord } from "./guards";

export interface NativeResult extends Hint {
	anchor: string;
	at: string;
	/** The latest stopped answer, even when the suggestion predates a relay. */
	observedAt: string;
	historical: boolean;
}

type Observed = (at: string, hasRecap: boolean) => void;
type OnTurn = (turn: Turn & { historical: boolean }) => void;
export const MAX_TURNS = 3;
type Row = Record<string, unknown>;
interface Entry {
	id: string;
	row: Row;
	parent?: Entry;
}

const TAIL_BYTES = 256 * 1024;
const HEADER_BYTES = 16 * 1024;
const utf8 = new TextDecoder("utf-8", { fatal: true });
const sessionName = /^\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z_(.+)\.jsonl$/;

// A padded title can precede the session header. A conventional filename can
// establish identity only when there is no header, never override a mismatch.
function headerEnd(bytes: Buffer, sessionId: string, named: boolean): number {
	let start = 0;
	while (start < bytes.length) {
		const end = bytes.indexOf(10, start);
		if (end < 0) return -1;
		const line = utf8.decode(bytes.subarray(start, end));
		if (line.trim()) {
			const row: unknown = JSON.parse(line);
			if (!isRecord(row)) return -1;
			if (row.type === "session") return row.id === sessionId ? end + 1 : -1;
			if (row.type !== "title") return named ? start : -1;
		}
		start = end + 1;
	}
	return -1;
}

function readLeaf(fd: number, size: number, sessionId: string, named: boolean): Entry | undefined {
	const clipped = size > TAIL_BYTES;
	const bytes = Buffer.allocUnsafe(clipped ? TAIL_BYTES + 1 : size);
	const head = clipped ? bytes.subarray(0, HEADER_BYTES) : bytes;
	if (fs.readSync(fd, head, 0, head.length, 0) !== head.length) return;
	let start = headerEnd(head, sessionId, named);
	if (start < 0) return;
	if (clipped) {
		// Include the preceding byte so a record starting exactly at the
		// boundary survives. Never decode a partial UTF-8 prefix.
		if (fs.readSync(fd, bytes, 0, bytes.length, size - bytes.length) !== bytes.length) return;
		start = bytes.indexOf(10) + 1;
		if (!start) return;
	}

	const entries = new Map<string, Entry>();
	let leaf: Entry | undefined;
	for (const line of utf8.decode(bytes.subarray(start)).split("\n")) {
		if (!line.trim()) continue;
		const row: unknown = JSON.parse(line);
		if (!isRecord(row) || typeof row.type !== "string" || !row.type) return;
		if (row.type === "title") continue;
		if ("activeLeafId" in row) {
			// Detached metadata does not switch branches. Never skip a malformed
			// new user turn and surface a question it might already answer.
			if (row.type === "message" || row.type === "session") return;
			continue;
		}
		if (row.type === "session") {
			// The tail can overlap the header in a just-over-budget file.
			if (!clipped || leaf || row.id !== sessionId) return;
			continue;
		}
		const { id, parentId } = row;
		if (typeof id !== "string" || !id || entries.has(id)) return;
		if (parentId !== null && (typeof parentId !== "string" || !parentId || parentId === id)) return;
		const parent = parentId === null ? undefined : entries.get(parentId);
		if (!clipped && parentId !== null && !parent) return;
		// A new context can still name the former branch as its parent.
		const reset = row.type === "compaction" || row.type === "branch_summary" || row.type === "reset" || row.type === "reset_boundary";
		leaf = { id, row, parent: reset ? undefined : parent };
		entries.set(id, leaf);
	}
	return leaf;
}

function snapshot(path: string, sessionId: string, root: string): Entry | undefined {
	if (!isAbsolute(path) || path.includes("\0") || !path.endsWith(".jsonl") || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(sessionId)) return;
	const file = fs.realpathSync.native(path);
	if (!file.startsWith(root.endsWith(sep) ? root : root + sep) || !file.endsWith(".jsonl")) return;
	const name = sessionName.exec(basename(file));
	if (name && name[1] !== sessionId) return;
	const before = fs.lstatSync(file);
	if (!before.isFile()) return;
	const { O_RDONLY, O_NONBLOCK, O_NOFOLLOW } = fs.constants;
	const fd = fs.openSync(file, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
	try {
		const stat = fs.fstatSync(fd);
		if (!stat.isFile() || stat.dev !== before.dev || stat.ino !== before.ino || !stat.size) return;
		// O_NOFOLLOW covers the last component, not a swapped parent directory.
		if (fs.realpathSync.native(file) !== file) return;
		const leaf = readLeaf(fd, stat.size, sessionId, !!name);
		const after = fs.fstatSync(fd);
		if (after.size === stat.size && after.mtimeMs === stat.mtimeMs) return leaf;
	} finally {
		fs.closeSync(fd);
	}
}

function notice(row: Row): Turn["source"] | undefined {
	if (row.type !== "custom_message") return;
	if (row.customType === "irc:incoming") return "relay";
	if (row.customType === "local.tern.release-log") return "automation";
}

function completion(row: Row): string | undefined {
	const value = row.completion;
	if (row.stopReason !== "stop" || !isRecord(value) || typeof value.reply !== "string") return;
	const text = value.reply.trim();
	if (row.purpose === "composer-prediction" && (value.offered !== true || text.includes("NO_PREDICTION"))) return;
	return text || undefined;
}

function visible(content: unknown): string {
	if (typeof content === "string") return content.trim();
	if (!Array.isArray(content)) return "";
	const parts: string[] = [];
	for (const block of content) {
		if (isRecord(block) && block.type === "text" && typeof block.text === "string" && block.hidden !== true) {
			parts.push(block.text);
		}
	}
	return parts.join("\n").trim();
}

// Search only this turn for the trigger. A relay arriving during a human's
// tool run does not answer (or replace) that request. Only a notice between
// two stops permits continuing the search behind the newer answer.
function trigger(entry: Entry | undefined): { source: Turn["source"]; carry?: Entry } {
	let source: Turn["source"] = "unknown";
	let carry: Entry | undefined;
	let midRun = false;
	for (; entry; entry = entry.parent) {
		const { row } = entry;
		const kind = notice(row);
		if (kind) {
			source = kind;
			carry = entry.parent;
			midRun = false;
		}
		if (row.type !== "message") continue;
		const msg = row.message;
		if (!isRecord(msg)) break;
		if (msg.role === "user") return { source: "human" };
		if (msg.role === "toolResult" || (msg.role === "assistant" && msg.stopReason === "toolUse")) {
			if (source === "relay") midRun = true;
			continue;
		}
		if (msg.role === "assistant" && msg.stopReason === "stop") return { source, carry };
		break;
	}
	// A clipped run may start before the oldest visible IRC. A tool result
	// preceding that notice rules it out as the trigger, not as evidence.
	return { source: midRun ? "unknown" : source };
}

function infer(leaf: Entry | undefined, onObserved?: Observed, onTurn?: OnTurn): NativeResult | null {
	let result: NativeResult | null = null;
	let collected = 0;
	let lastRelay: Parameters<OnTurn>[0] | undefined;
	let historical = false;
	let observedAt: string | undefined;
	while (leaf) {
		let recap: Row | undefined;
		let prediction: Row | undefined;
		while (leaf && leaf.row.type !== "message") {
			const { row } = leaf;
			if (row.customType === "session_activation" || row.customType === "session_exit") historical = true;
			if (notice(row)) {
				historical = true;
				recap = prediction = undefined;
			}
			if (row.type === "model_usage") {
				if (row.purpose === "recap") recap ??= row;
				if (row.purpose === "composer-prediction") prediction ??= row;
			}
			leaf = leaf.parent;
		}
		if (!leaf) break;
		const { message, timestamp: at } = leaf.row;
		if (!isRecord(message) || message.role !== "assistant" || message.stopReason !== "stop") break;
		if (typeof at !== "string" || !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,3})?Z$/.test(at) || !Number.isFinite(Date.parse(at))) break;
		if (!/^[\w-]{1,64}$/.test(leaf.id)) break;
		const answer = visible(message.content);
		if (!answer) break;
		const { source, carry } = trigger(leaf.parent);
		const turn = {
			id: leaf.id, at, answer, source, historical,
			recap: recap && completion(recap), prediction: prediction && completion(prediction),
		};
		if (!observedAt) {
			observedAt = at;
			onObserved?.(at, !!turn.recap);
		}
		// Keep the first rule match even when a relay also needs the older
		// answer for attribution. The rule search has its own carry policy.
		if (!result) {
			const hint = classify(turn);
			if (hint) result = { ...hint, anchor: turn.id, at, observedAt, historical };
		}
		if (onTurn) {
			// Reserve the last slot for the actual conversation behind a run of
			// agent notices. Never cross a new user turn to recover an old ask.
			if (source !== "relay") {
				onTurn(turn);
				onTurn = undefined;
			} else if (++collected < MAX_TURNS) {
				onTurn(turn);
			} else {
				lastRelay ??= turn;
			}
		}
		if (result && !onTurn) break;
		leaf = carry;
		historical = true;
	}
	if (lastRelay) onTurn?.(lastRelay);
	return result;
}

/** Read one local snapshot; never fall back to an older answer on a torn write. */
export function readNative(path: string, sessionId: string, root: string, onObserved?: Observed, onTurn?: OnTurn): NativeResult | null {
	let leaf: Entry | undefined;
	try {
		leaf = snapshot(path, sessionId, root);
	} catch (error) {
		if (error instanceof SyntaxError || error instanceof TypeError || (error instanceof Error && "code" in error)) return null;
		throw error;
	}
	return infer(leaf, onObserved, onTurn);
}
