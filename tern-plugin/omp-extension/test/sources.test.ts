import { expect, test } from "bun:test";
import type { Entry } from "../src/delta";
import { lastAssistantLine, readSource } from "../src/sources";
import { assistant, user } from "./helpers";

function toolCall(name: string, args: Record<string, unknown>): Entry {
	return { type: "message", id: `t-${name}`, message: { role: "assistant", content: [{ type: "toolCall", name, arguments: args }] } };
}

test("the card message comes from this run only", () => {
	expect(lastAssistantLine([user("hi"), assistant("Hi!\nsecond line")])).toBe("Hi!");
	expect(lastAssistantLine([user("hi"), assistant("Hi!"), user("next"), toolCall("bash", { command: "ls" })])).toBeNull();
});

test("list sources are newest first and limited", () => {
	const input = {
		branch: [assistant("one"), assistant("two"), assistant("three")],
		messages: [
			{ at: "2026-11-17T00:00:01.000Z", text: "first" },
			{ at: "2026-11-17T00:00:02.000Z", text: "second" },
		],
		git: null,
	};
	expect(readSource("user_messages", input, 1).items).toEqual([{ text: "second", detail: null, icon: "user", at: "2026-11-17T00:00:02.000Z" }]);
	expect(readSource("assistant_messages", input, 2).items?.map(i => i.text)).toEqual(["three", "two"]);
	expect(readSource("last_assistant", input, 5)).toEqual({ text: "three", items: null });
});

test("tool calls read the intent, else the main argument", () => {
	const input = { branch: [toolCall("bash", { command: "ls -la" }), toolCall("read", { path: "a.ts", intent: "Reading a" })], messages: [], git: null };
	expect(readSource("tool_calls", input, 5).items?.map(i => [i.detail, i.text])).toEqual([
		["read", "Reading a"],
		["bash", "ls -la"],
	]);
});

test("the transcript source keeps the newest lines from the latest compaction", () => {
	const branch: Entry[] = [user("before"), { type: "compaction", id: "c", summary: "old stuff" }, user("after one"), assistant("after two")];
	const text = readSource("transcript", { branch, messages: [], git: null }, 10).text;
	expect(text).toContain("old stuff");
	expect(text).toContain("after two");
	expect(text).not.toContain("before");
	expect(readSource("transcript", { branch, messages: [], git: null }, 1).text).toBe("ASSISTANT: after two");
});
