import { afterEach, beforeEach, expect, test } from "bun:test";
import * as fs from "node:fs";
import { join } from "node:path";
import { readNative } from "../src/native-reader";
import { scan as scanBatch } from "../src/native-scan";
import { tempDir } from "./helpers";

const id = "019b421e-33ca-7123-80fd-9b02a327216d";
const at = "2026-12-21T05:35:11.776Z";
const later = "2026-12-21T05:36:21.445Z";
const name = `2026-12-21T05-35-11-776Z_${id}.jsonl`;
const title = JSON.stringify({ type: "title", title: "Deployment" }).padEnd(256) + "\n";
const header = title + JSON.stringify({ type: "session", version: 3, id, timestamp: at, cwd: "/project" }) + "\n";
const question = "请你确认是否授权部署？";
const user = { type: "message", message: { role: "user", content: [{ type: "text", text: "准备部署" }] } };
const relay = { type: "custom_message", customType: "irc:incoming", content: "notification" };
const automatic = { ...relay, customType: "local.tern.release-log" };
const recap = { type: "model_usage", purpose: "recap", stopReason: "stop", completion: { reply: "正在等待部署授权。" } };
const prediction = {
	type: "model_usage", purpose: "composer-prediction", stopReason: "stop", completion: { offered: true, reply: "同意部署。" },
};
function assistant(text: string, stopReason = "stop") {
	return { type: "message", message: { role: "assistant", stopReason, content: [{ type: "text", text }] } };
}
const ask = assistant(question);
const done = assistant("已完成。");

type Row = Record<string, unknown>;
function entries(...rows: Row[]): string {
	return rows.map((row, i) => JSON.stringify({
		id: `e${i}`, parentId: i === 0 ? null : `e${i - 1}`, timestamp: at, ...row,
	}) + "\n").join("");
}

let dir: string;
let root: string;
let path: string;
beforeEach(() => {
	dir = fs.realpathSync(tempDir("sb-native"));
	root = join(dir, "sessions");
	fs.mkdirSync(join(root, "--project--"), { recursive: true });
	path = join(root, "--project--", name);
});
afterEach(() => fs.rmSync(dir, { recursive: true, force: true }));

function scan(...rows: Row[]) {
	fs.writeFileSync(path, header + entries(...rows));
	return readNative(path, id, root);
}

test("native suggestions use the stopped answer and its own offered prediction and recap", () => {
	fs.writeFileSync(path, header + entries(user, ask, prediction, { type: "custom", customType: "todo_hud_state" }, recap));
	const observed: unknown[] = [];
	const result = readNative(path, id, root, (...args) => observed.push(args));
	expect(result).toMatchObject({ anchor: "e1", at, observedAt: at, historical: false,
		prediction: prediction.completion.reply, recap: recap.completion.reply });
	expect(observed).toEqual([[at, true]]);
});

test("batch results omit transcript text, echoed completions and file paths", () => {
	const answer = "Please confirm deployment of the confidential project.";
	fs.writeFileSync(path, header + entries(user, assistant(answer),
		{ ...prediction, completion: { offered: true, reply: answer } }, { ...recap, completion: { reply: answer } }));
	const requests = [{ id, path }, { id: "wrong", path }];
	const rows = scanBatch({ requests }, root);
	expect(JSON.parse(JSON.stringify(rows))).toEqual([
		{ id, observedAt: at, recap: true, hint: {
			anchor: "e1", at, observedAt: at, historical: false, kind: "reply", reason: "A reply may be needed",
		} },
		{ id: "wrong", recap: false },
	]);
	expect(() => scanBatch({ requests: Array(65).fill(requests[0]) }, root)).toThrow(RangeError);
});

test("a sentence copied into longer metadata never reaches expanded details", () => {
	const sentence = "The launch name is confidential.";
	const hint = scan(user, assistant(`${sentence} Please review the plan.`),
		{ ...recap, completion: { reply: `${sentence} Waiting for review.` } },
		{ ...prediction, completion: { offered: true, reply: `Summary: ${sentence} Waiting for review.` } });
	expect(hint?.kind).toBe("check");
	expect(hint?.recap).toBeUndefined();
	expect(hint?.prediction).toBeUndefined();
	expect(hint?.reason).not.toContain(sentence);
});

test("invalid, declined and wrong-purpose completions do not reuse stale text", () => {
	for (const invalid of [
		{ ...prediction, stopReason: "error" },
		{ ...prediction, completion: { reply: "NO_PREDICTION", offered: true } },
		{ ...prediction, completion: { reply: "同意", offered: false } },
		{ ...prediction, completion: { reply: "同意" } },
	]) {
		const hint = scan(user, ask, prediction, invalid, { ...recap, stopReason: "aborted" });
		expect(hint?.anchor).toBe("e1");
		expect(hint?.prediction).toBeUndefined();
		expect(hint?.recap).toBeUndefined();
	}
	const hint = scan(user, ask, recap, prediction, user, ask, { ...prediction, purpose: "title" });
	expect(hint?.anchor).toBe("e5");
	expect(hint?.recap).toBeUndefined();
	expect(hint?.prediction).toBeUndefined();
});

test("thinking, tool arguments, output and model notes are not visible answers", () => {
	const content = [
		{ type: "thinking", thinking: question }, { type: "toolCall", name: "bash", arguments: { i: question } },
		{ type: "text", text: question, hidden: true }, { type: "text", text: "已完成。" },
	];
	fs.writeFileSync(path, header + entries(user, assistant(question, "toolUse"),
		{ type: "message", message: { role: "toolResult", content: question } },
		{ ...done, message: { ...done.message, content } }, { ...recap, completion: { reply: question } }));
	const observed: unknown[] = [];
	expect(readNative(path, id, root, (...args) => observed.push(args))).toBeNull();
	expect(observed).toEqual([[at, true]]);
});

test("a pending reply, interrupted run, reset or torn tail invalidates the previous stop", () => {
	const observed: unknown[] = [];
	for (const row of [user, assistant(question, "aborted"), assistant(question, "error"), assistant(question, "toolUse"),
		{ ...user, activeLeafId: "e1" }, { ...ask, id: "invalid:anchor" }, { ...ask, timestamp: "2026-12-21T05:38:15+08:00" },
		{ type: "message", message: { role: "toolResult", content: question } }, { type: "message" },
		{ type: "compaction" }, { type: "reset" }, { type: "reset_boundary" }, { type: "branch_summary" }, { type: "custom", parentId: null }]) {
		fs.writeFileSync(path, header + entries(user, ask, row, { type: "custom", customType: "session_exit" }));
		expect(readNative(path, id, root, (...args) => observed.push(args))).toBeNull();
	}
	for (const torn of ['{"type":"mess', "not JSON\n", "{}\n", "null\n", '{"type":"message"}\n']) {
		fs.writeFileSync(path, header + entries(user, ask) + torn);
		expect(readNative(path, id, root, (...args) => observed.push(args))).toBeNull();
	}
	fs.writeFileSync(path, header + entries(user, ask));
	fs.appendFileSync(path, Buffer.from([0xf0, 0x9f]));
	expect(readNative(path, id, root, (...args) => observed.push(args))).toBeNull();
	expect(observed).toEqual([]);
});

test("only the active parent chain supplies answers and metadata, never a late side channel", () => {
	const hint = scan(user, ask, user, done, { type: "custom", customType: "todo_hud_state", parentId: "e1" },
		{ ...prediction, parentId: "e3", activeLeafId: "e4" }, { ...recap, parentId: "e3", activeLeafId: null });
	expect(hint?.anchor).toBe("e1");
	expect(hint?.prediction).toBeUndefined();
	expect(hint?.recap).toBeUndefined();
	expect(scan(user, ask, { ...user, parentId: "e0" }, { ...recap, parentId: "e1", activeLeafId: "e2" })).toBeNull();
});

test("reactivations mark prior answers historical, not new work in the reopened session", () => {
	for (const customType of ["session_activation", "session_exit"]) {
		const marker = { type: "custom", customType };
		const context = { type: "custom_message", customType: "eval-state-context" };
		expect(scan(user, ask, marker, context)?.historical).toBe(true);
		expect(scan(user, done, marker, context, user, ask)?.historical).toBe(false);
	}
});

test("relay and automation can carry an unanswered stop, with its original anchor and recap only", () => {
	fs.writeFileSync(path, header + entries(user, ask, recap, relay, done, automatic, { ...ask, timestamp: later }, prediction));
	const observed: unknown[] = [];
	const hint = readNative(path, id, root, (...args) => observed.push(args));
	expect(hint).toMatchObject({ anchor: "e1", at, observedAt: later, historical: true, recap: recap.completion.reply });
	expect(hint?.prediction).toBeUndefined();
	expect(observed).toEqual([[later, false]]);
	expect(scan(user, ask, relay)?.historical).toBe(true);
	expect(scan(user, ask, relay, assistant("不需要用户授权。"))?.anchor).toBe("e1");
	const questions = assistant("需要确认的内容：环境是否隔离？有没有制品仓库？");
	expect(scan(user, questions, relay, done, relay, done)?.kind).toBe("reply");
});

test("turn collection keeps the current rule hit and follows only bounded relay history", () => {
	const newest = { ...assistant("仍需用户授权部署。"), timestamp: later };
	fs.writeFileSync(path, header + entries(user, ask, recap, relay, done, relay, done, relay, newest, prediction));
	const turns: unknown[] = [];
	const hint = readNative(path, id, root, undefined, turn => turns.push(turn));
	expect(hint).toMatchObject({ anchor: "e8", kind: "choice", observedAt: later, historical: false });
	expect(turns).toMatchObject([
		{ id: "e8", source: "relay", historical: false, prediction: prediction.completion.reply },
		{ id: "e6", source: "relay", historical: true },
		{ id: "e1", source: "human", historical: true, recap: recap.completion.reply },
	]);
	// The bound on model evidence must not truncate the offline rule search.
	fs.writeFileSync(path, header + entries(user, ask, recap, relay, done, relay, done, relay, done));
	const anchors: string[] = [];
	expect(readNative(path, id, root, undefined, turn => anchors.push(turn.id))?.anchor).toBe("e1");
	expect(anchors).toEqual(["e8", "e6", "e1"]);
	// A later human response is a hard boundary, even after many notices.
	fs.writeFileSync(path, header + entries(user, ask, user, done, relay, done, relay, done, relay, done, relay, done));
	const newer: string[] = [];
	expect(readNative(path, id, root, undefined, turn => newer.push(turn.id))).toBeNull();
	expect(newer).toEqual(["e11", "e9", "e3"]);
});

test("turn collection stops at a human reply and preserves reactivation attribution", () => {
	const marker = { type: "custom", customType: "session_activation" };
	fs.writeFileSync(path, header + entries(user, ask, prediction, user, done, recap, relay, done, marker));
	const turns: unknown[] = [];
	expect(readNative(path, id, root, undefined, turn => turns.push(turn))).toBeNull();
	expect(turns).toEqual([
		{ id: "e7", at, source: "relay", answer: "已完成。", historical: true, recap: undefined, prediction: undefined },
		{ id: "e4", at, source: "human", answer: "已完成。", historical: true, recap: recap.completion.reply, prediction: undefined },
	]);
});

test("direct replies supersede old suggestions even when the human turn gets interrupted", () => {
	expect(scan(user, ask, user, relay, done)).toBeNull();
	expect(scan(user, ask, relay, user, done, automatic, done)).toBeNull();
	expect(scan(user, ask, user, assistant("处理中", "toolUse"), relay, ask)?.anchor).toBe("e5");
	expect(scan(user, ask, { type: "compaction" }, relay, done)).toBeNull();
});

test("a byte-clipped tool run still exposes the latest answer, not a guessed relay", () => {
	const huge = { type: "message", message: { role: "toolResult", content: "界".repeat(110_000) } };
	fs.writeFileSync(path, (header + entries(user, assistant("处理", "toolUse"), huge, ask)).trimEnd());
	expect(readNative(path, id, root)?.anchor).toBe("e3");
	const result = { type: "message", message: { role: "toolResult", content: "finished" } };
	expect(scan(user, huge, result, relay, ask, relay, done)?.anchor).toBe("e4");
	expect(scan(user, ask, huge)).toBeNull();
	fs.writeFileSync(path, header.replace(id, "wrong") + entries(user, huge, ask));
	expect(readNative(path, id, root)).toBeNull();
	const tail = entries({ ...ask, id: "e1", parentId: "e0" });
	const padding = 256 * 1024 - Buffer.byteLength(tail);
	fs.writeFileSync(path, header + entries(user) + tail + " ".repeat(padding));
	expect(readNative(path, id, root)?.anchor).toBe("e1");
});

test("a matching padded header or exact session filename is required; mismatches fail closed", () => {
	const rows = entries(user, ask);
	fs.writeFileSync(path, title + rows);
	expect(readNative(path, id, root)?.anchor).toBe("e1");
	fs.writeFileSync(path, header.replace(id, "wrong") + rows);
	expect(readNative(path, id, root)).toBeNull();
	const other = join(root, "different.jsonl");
	fs.writeFileSync(other, rows);
	expect(readNative(other, id, root)).toBeNull();
	fs.writeFileSync(other, header + rows);
	expect(readNative(other, id, root)?.anchor).toBe("e1");
	expect(readNative(other, "wrong", root)).toBeNull();
	const mismatch = join(root, name.replace(id, "wrong"));
	fs.writeFileSync(mismatch, header + rows);
	expect(readNative(mismatch, id, root)).toBeNull();
});

test("path confinement rejects sibling prefixes, symlink escapes, wrong extensions and non-files", () => {
	const sibling = `${root}-other`;
	fs.mkdirSync(sibling);
	const outside = join(sibling, name);
	fs.writeFileSync(outside, header + entries(user, ask));
	fs.symlinkSync(outside, path);
	fs.symlinkSync(sibling, join(root, "alias"));
	const directory = join(root, "folder.jsonl");
	fs.mkdirSync(directory);
	const other = join(root, "session.json");
	fs.writeFileSync(other, header + entries(user, ask));
	for (const bad of [path, outside, join(root, "alias", name), directory, other, join(root, "gone.jsonl")]) {
		expect(readNative(bad, id, root)).toBeNull();
	}
});
