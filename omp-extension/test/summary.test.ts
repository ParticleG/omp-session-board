import { expect, test } from "bun:test";
import { splitThinking } from "../src/omp-runner";
import { COLUMN_MAX_CHARS, parseWriterReply } from "../src/summary";

test("parses a fenced reply and keeps null for unchanged fields", () => {
	const r = parseWriterReply('```json\n{"goal":"Ship X","inProgress":null,"waitingOnMe":"none","next":"tests"}\n```');
	expect(r).toEqual({ ok: true, values: { goal: "Ship X", inProgress: null, waitingOnMe: "none", next: "tests" } });
});

test("rejects replies without a valid object or with non-string fields", () => {
	expect(parseWriterReply("no json here").ok).toBe(false);
	expect(parseWriterReply("{not json}").ok).toBe(false);
	expect(parseWriterReply('{"goal": 3}')).toEqual({ ok: false, error: "field goal is not a string or null" });
});

test("over-long fields are clipped to the column limit", () => {
	const r = parseWriterReply(JSON.stringify({ goal: "x".repeat(COLUMN_MAX_CHARS * 2) }));
	expect(r.ok && r.values.goal?.length).toBe(COLUMN_MAX_CHARS);
});

test("splitThinking separates a thinking suffix from a model or role selector", () => {
	expect(splitThinking("@smol:high")).toEqual({ spec: "@smol", level: "high" });
	expect(splitThinking("deepseek-flash:max")).toEqual({ spec: "deepseek-flash", level: "max" });
	expect(splitThinking("@smol")).toEqual({ spec: "@smol" });
	expect(splitThinking("ollama/qwen3:32b")).toEqual({ spec: "ollama/qwen3:32b" });
});
