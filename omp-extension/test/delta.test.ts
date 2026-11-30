import { expect, test } from "bun:test";
import { computeDelta, type Entry } from "../src/delta";
import { assistant, user } from "./helpers";

const opts = { maxBytes: 10_000, maxBlock: 100 };

test("a delta after a cursor contains only the entries added since", () => {
	const branch: Entry[] = [user("first request"), assistant("first answer")];
	const first = computeDelta(branch, null, opts);
	expect(first.text).toContain("first request");
	expect(first.entries).toBe(2);

	branch.push(user("second request"), assistant("second answer"));
	const second = computeDelta(branch, first.toEntry, opts);
	expect(second.fromEntry).toBe(first.toEntry);
	expect(second.entries).toBe(2);
	expect(second.text).toContain("second request");
	expect(second.text).not.toContain("first request");
	expect(second.text).not.toContain("first answer");
	expect(second.reset).toBe(false);
});

test("a cursor missing from the branch restarts from the latest compaction", () => {
	const compaction: Entry = { type: "compaction", id: "c1", summary: "earlier work summarised" };
	const branch: Entry[] = [user("old"), compaction, user("after compaction")];
	const delta = computeDelta(branch, "gone", opts);
	expect(delta.reset).toBe(true);
	expect(delta.fromEntry).toBeNull();
	expect(delta.text).toContain("earlier work summarised");
	expect(delta.text).toContain("after compaction");
	expect(delta.text).not.toContain("USER: old");
});

test("tool calls and results are rendered with clipped arguments", () => {
	const branch: Entry[] = [
		{
			type: "message",
			id: "t1",
			message: { role: "assistant", content: [{ type: "toolCall", name: "bash", arguments: { command: "x".repeat(500) } }] },
		},
		{ type: "message", id: "t2", message: { role: "toolResult", toolName: "bash", isError: true, content: "boom" } },
	];
	const delta = computeDelta(branch, null, opts);
	expect(delta.text).toContain("TOOL CALL bash");
	expect(delta.text).toContain("more chars]");
	expect(delta.text).toContain("TOOL RESULT bash (error): boom");
});

test("messages keep their line breaks so lists can be quoted as written", () => {
	const branch: Entry[] = [user("Pick one:\n\n- a.  keep it\n- b. drop it"), assistant("请选择：\n- **a. 推荐。**例如 `x`\n- **b. 不推荐。**")];
	const delta = computeDelta(branch, null, opts);
	expect(delta.text).toBe("USER: Pick one:\n  - a. keep it\n  - b. drop it\nASSISTANT: 请选择：\n  - **a. 推荐。**例如 `x`\n  - **b. 不推荐。**");
	expect(delta.entries).toBe(2);
});

test("the byte budget keeps the newest lines", () => {
	const branch: Entry[] = Array.from({ length: 50 }, (_, i) => user(`message number ${i}`));
	const delta = computeDelta(branch, null, { maxBytes: 200, maxBlock: 100 });
	expect(delta.bytes).toBeLessThanOrEqual(260);
	expect(delta.text).toContain("message number 49");
	expect(delta.text).not.toContain("message number 0\n");
	expect(delta.text).toMatch(/^\[… \d+ earlier lines omitted\]/);
});
