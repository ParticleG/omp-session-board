import { expect, test } from "bun:test";
import { CONFIG_SCHEMA, defaultConfig, parseConfig } from "../src/config";
import { askQuestion } from "../src/index";
import { selectorLevel, splitThinking } from "../src/omp-runner";
import { COLUMN_MAX_CHARS, parseWriterReply } from "../src/summary";

const IDS = ["goal", "inProgress", "waitingOnMe", "next"];

test("parses a fenced reply and keeps null for unchanged fields", () => {
	const r = parseWriterReply('```json\n{"goal":"Ship X","inProgress":null,"waitingOnMe":"none","next":"tests"}\n```', IDS);
	expect(r).toEqual({ ok: true, values: { goal: "Ship X", inProgress: null, waitingOnMe: "none", next: "tests" } });
});

test("only the update's column ids are read; missing ones are unchanged", () => {
	expect(parseWriterReply('{"risks":"a","other":"b"}', ["risks", "goal"])).toEqual({
		ok: true,
		values: { risks: "a", goal: null },
	});
});

test("rejects replies without a valid object or with non-string fields", () => {
	expect(parseWriterReply("no json here", IDS).ok).toBe(false);
	expect(parseWriterReply("{not json}", IDS).ok).toBe(false);
	expect(parseWriterReply('{"goal": 3}', IDS)).toEqual({ ok: false, error: "field goal is not a string or null" });
});

test("over-long fields are clipped to the column limit", () => {
	const r = parseWriterReply(JSON.stringify({ goal: "x".repeat(COLUMN_MAX_CHARS * 2) }), IDS);
	expect(r.ok && r.values.goal?.length).toBe(COLUMN_MAX_CHARS);
});

test("splitThinking separates a thinking suffix from a model or role selector", () => {
	expect(splitThinking("@smol:high")).toEqual({ spec: "@smol", level: "high" });
	expect(splitThinking("deepseek-flash:max")).toEqual({ spec: "deepseek-flash", level: "max" });
	expect(splitThinking("@smol")).toEqual({ spec: "@smol" });
	expect(splitThinking("ollama/qwen3:32b")).toEqual({ spec: "ollama/qwen3:32b" });
});

test("a role without its own level takes the level its configured selector names", () => {
	const roles: Record<string, string> = { smol: "deepseek-flash:max", tiny: "@smol", plain: "some/model" };
	const lookup = (role: string) => roles[role];
	expect(selectorLevel("@smol", lookup)).toBe("max");
	expect(selectorLevel("@tiny", lookup)).toBe("max");
	expect(selectorLevel("@smol:low", lookup)).toBe("low");
	expect(selectorLevel("@plain", lookup)).toBeUndefined();
	expect(selectorLevel("provider/model", lookup)).toBeUndefined();
});

test("config parsing keeps valid fields and replaces bad ones with defaults", () => {
	const d = defaultConfig();
	const c = parseConfig({
		schema: CONFIG_SCHEMA,
		autoTrack: true,
		idleAfterMinutes: "soon",
		writerModel: "   ",
		activePreset: "missing",
		presets: [
			{ id: "a", name: "A", columns: [{ id: "x", label: "X", method: "bogus", height: 99 }, { id: "x" }, { id: "1bad" }] },
		],
	});
	expect(c.autoTrack).toBe(true);
	expect(c.idleAfterMinutes).toBe(d.idleAfterMinutes);
	expect(c.writerModel).toBe(d.writerModel);
	expect(c.activePreset).toBe("a");
	expect(c.presets[0]!.columns).toEqual([
		{ id: "x", label: "X", icon: "note", method: "prompt", source: "transcript", command: "", prompt: "", height: 40, limit: 20, attention: false },
	]);
	expect(c.templates).toEqual(d.templates);
	expect(parseConfig({ schema: "other" })).toEqual(d);
});

test("askQuestion reads the form's legend", () => {
	expect(askQuestion({ html: "<form><fieldset><legend>Pick a <b>store</b></legend><input name=a></fieldset></form>" })).toBe(
		"Pick a store",
	);
	expect(askQuestion({ html: "<form><input name=a></form>" })).toBe("Question");
});

test("askQuestion prefers the legend over a context paragraph", () => {
	expect(askQuestion({ html: "<form><p>Done: committed.</p><fieldset><legend>Second file?</legend></fieldset></form>" })).toBe(
		"Second file?",
	);
});
