import { expect, test } from "bun:test";
import { CONFIG_SCHEMA, defaultConfig, parseConfig, retryWaitMs } from "../src/config";
import { askQuestion } from "../src/index";
import { selectorLevel, splitThinking } from "../src/omp-runner";
import { buildUpdatePrompt, COLUMN_MAX_CHARS, parseWriterReply } from "../src/summary";

const IDS = ["goal", "inProgress", "waitingOnMe", "next"];
const text = (t: string) => ({ text: t, kind: null });

test("parses a fenced reply and keeps null for unchanged fields", () => {
	const r = parseWriterReply('```json\n{"goal":"Ship X","inProgress":null,"waitingOnMe":"none","next":"tests"}\n```', IDS);
	expect(r).toEqual({ ok: true, values: { goal: text("Ship X"), inProgress: null, waitingOnMe: text("none"), next: text("tests") } });
});

test("an attention column's object carries what it asks", () => {
	const r = parseWriterReply(
		JSON.stringify({
			goal: "g",
			inProgress: { kind: "act", text: "  run the migration  " },
			waitingOnMe: { kind: "decide", text: "A or B?" },
			next: { kind: "none" },
		}),
		IDS,
	);
	expect(r).toEqual({
		ok: true,
		values: { goal: text("g"), inProgress: { text: "run the migration", kind: "act" }, waitingOnMe: { text: "A or B?", kind: "decide" }, next: { text: "none", kind: "none" } },
	});
	expect(parseWriterReply('{"waitingOnMe":{"kind":"maybe","text":"x"}}', IDS)).toEqual({
		ok: true,
		values: { goal: null, inProgress: null, waitingOnMe: text("x"), next: null },
	});
});

test("only the update's column ids are read; missing ones are unchanged", () => {
	expect(parseWriterReply('{"risks":"a","other":"b"}', ["risks", "goal"])).toEqual({
		ok: true,
		values: { risks: text("a"), goal: null },
	});
});

test("rejects replies without a valid object or with malformed fields", () => {
	expect(parseWriterReply("no json here", IDS).ok).toBe(false);
	expect(parseWriterReply("{not json}", IDS).ok).toBe(false);
	expect(parseWriterReply('{"goal": 3}', IDS)).toEqual({ ok: false, error: "field goal is not a string, a {kind, text} object or null" });
	expect(parseWriterReply('{"goal": {"kind": "act", "text": 3}}', IDS).ok).toBe(false);
});

test("over-long fields are clipped to the column limit", () => {
	const r = parseWriterReply(JSON.stringify({ goal: "x".repeat(COLUMN_MAX_CHARS * 2) }), IDS);
	expect(r.ok && r.values.goal?.text.length).toBe(COLUMN_MAX_CHARS);
});

test("only attention columns are asked for an object", () => {
	const prompt = buildUpdatePrompt({
		title: "t",
		cwd: "/w",
		turn: 1,
		coveredTurn: 0,
		columns: [
			{ id: "goal", label: "Goal", prompt: "g", current: null, attention: false, source: null },
			{ id: "waitingOnMe", label: "Waiting on me", prompt: "w", current: null, attention: true, source: null },
		],
		newMessages: [],
		git: "",
		delta: { text: "", fromEntry: null, toEntry: null, entries: 0, bytes: 0, reset: false },
	});
	const [goal, waiting] = prompt.split("### waitingOnMe");
	expect(goal).not.toContain('"kind"');
	expect(waiting).toContain('{"kind": "decide" | "act" | "none", "text": "..."}');
});

test("retry waits: the configured minutes, doubled up to an hour, or the time the provider names", () => {
	const c = defaultConfig();
	expect([1, 2, 3, 4, 5, 6].map(n => retryWaitMs(c, n, "503 busy") / 60_000)).toEqual([5, 10, 20, 40, 60, 60]);
	expect(retryWaitMs({ ...c, writerRetryExponential: false }, 4, null)).toBe(5 * 60_000);
	expect(retryWaitMs({ ...c, writerRetryMinutes: 90 }, 3, null)).toBe(90 * 60_000);
	expect(retryWaitMs(c, 1, "503 quota exceeded retry-after-ms=1390000")).toBe(1_390_000);
	expect(retryWaitMs(c, 1, "429 retry-after-ms=200")).toBe(60_000);
});

test("writer settings are kept within their ranges", () => {
	const c = parseConfig({ schema: CONFIG_SCHEMA, writerHistoryTokens: 100, writerRetries: 99, writerRetryMinutes: 0, writerFallbackModel: " @tiny " });
	expect(c).toMatchObject({ writerHistoryTokens: 8_000, writerRetries: 20, writerRetryMinutes: 1, writerFallbackModel: "@tiny" });
	expect(parseConfig({ schema: CONFIG_SCHEMA, writerHistoryTokens: 0 }).writerHistoryTokens).toBe(0);
	expect(defaultConfig()).toMatchObject({ writerFallbackModel: "", writerHistoryTokens: 64_000, writerRetries: 4, writerRetryMinutes: 5, writerRetryExponential: true });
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
		commandShell: d.commandShell,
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
