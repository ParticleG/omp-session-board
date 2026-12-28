import { expect, test } from "bun:test";
import { CONFIG_SCHEMA, defaultConfig, parseConfig, retryWaitMs } from "../src/config";
import { askQuestion } from "../src/index";
import { selectorLevel, splitThinking } from "../src/omp-runner";
import { buildUpdatePrompt, COLUMN_MAX_CHARS, parseWriterReply } from "../src/summary";

const IDS = ["goal", "inProgress", "waitingOnMe", "next"];
const now = "2026-10-10T10:00:00Z";
const tasks = { version: 1 as const, updatedAt: now, items: [] };
const context = [undefined, "", now] as const;
const text = (t: string) => ({ text: t, kind: null });

test("parses a fenced reply and keeps null for unchanged fields", () => {
	const r = parseWriterReply('```json\n{"$tasks":[],"goal":"Ship X","inProgress":null,"waitingOnMe":"none","next":"tests"}\n```', IDS, ...context);
	expect(r).toEqual({ ok: true, tasks, values: { goal: text("Ship X"), inProgress: null, waitingOnMe: text("none"), next: text("tests") } });
});

test("an attention column's object carries what it asks", () => {
	const r = parseWriterReply(
		JSON.stringify({
			$tasks: [],
			goal: "g",
			inProgress: { kind: "act", text: "  run the migration  " },
			waitingOnMe: { kind: "decide", text: "A or B?" },
			next: { kind: "none" },
		}),
		IDS, ...context,
	);
	expect(r).toEqual({
		ok: true, tasks,
		values: { goal: text("g"), inProgress: { text: "run the migration", kind: "act" }, waitingOnMe: { text: "A or B?", kind: "decide" }, next: { text: "none", kind: "none" } },
	});
	expect(parseWriterReply('{"$tasks":[],"waitingOnMe":{"kind":"maybe","text":"x"}}', IDS, ...context)).toEqual({
		ok: true, tasks,
		values: { waitingOnMe: text("x") },
	});
});

test("only requested keys are read; an omitted key does not confirm an old value", () => {
	expect(parseWriterReply('{"$tasks":[],"risks":"a","other":"b","progress":null}', ["risks", "goal", "progress"], ...context)).toEqual({
		ok: true, tasks,
		values: { risks: text("a"), progress: null },
	});
});

test("rejects replies without a valid object or with malformed fields", () => {
	expect(parseWriterReply("no json here", IDS, ...context).ok).toBe(false);
	expect(parseWriterReply("{not json}", IDS, ...context).ok).toBe(false);
	expect(parseWriterReply('{"$tasks":[],"goal": 3}', IDS, ...context)).toEqual({ ok: false, error: "field goal is not a string, a {kind, text} object or null" });
	expect(parseWriterReply('{"$tasks":[],"goal": {"kind": "act", "text": 3}}', IDS, ...context).ok).toBe(false);
	expect(parseWriterReply('{"goal":"missing task analysis"}', IDS, ...context).ok).toBe(false);
});

test("over-long fields are clipped to the column limit", () => {
	const r = parseWriterReply(JSON.stringify({ $tasks: [], goal: "x".repeat(COLUMN_MAX_CHARS * 2) }), IDS, ...context);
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

test("only an explicit content default or a legacy config enables auto tracking", () => {
	expect(defaultConfig()).toMatchObject({ autoTrack: false, trackingMode: "full", notifyForeground: false, notifyBackground: false });
	const config = { schema: CONFIG_SCHEMA, autoTrack: true };
	expect(parseConfig(config)).toMatchObject({ trackingMode: "full", autoTrack: true });
	expect(parseConfig({ ...config, trackingMode: "actions" }).autoTrack).toBe(false);
	expect(parseConfig({ ...config, autoTrack: false, autoTrackActions: true, trackingMode: "actions", notifyForeground: true, notifyBackground: "yes" }))
		.toMatchObject({ trackingMode: "actions", autoTrack: true, notifyForeground: true, notifyBackground: false });
	for (const trackingMode of ["basic", "unrecognized", 1, null]) {
		expect(parseConfig({ ...config, trackingMode })).toMatchObject({ trackingMode: "basic", autoTrack: false });
	}
});

test("tasks require grounded changes, unique bounded IDs, consistent ownership and a non-overflowing merge", () => {
	const transcript = "USER: Test this\nASSISTANT: Ready for testing\nTOOL CALL bash run";
	const change = {
		id: "test", title: "Tests", goal: "Test this", status: "continue", owner: "agent", next: "Run tests",
		delivered: [], remaining: ["Run tests"], evidence: "Ready for testing",
	};
	for (const bad of [
		{ id: "../file" }, { id: "a".repeat(49) }, { owner: "me" }, { status: "done" }, { remaining: [] },
		{ status: "completed", owner: "none" }, { status: "abandoned", owner: "none", remaining: [], next: "" },
		{ evidence: "Invented result" }, { evidence: "bash run" }, { evidence: "Test this ASSISTANT: Ready" },
	]) {
		const result = parseWriterReply(JSON.stringify({ $tasks: [{ ...change, ...bad }] }), [], undefined, transcript, now);
		expect(result.ok).toBe(false);
	}
	expect(parseWriterReply(JSON.stringify({ $tasks: [change, change] }), [], undefined, transcript, now).ok).toBe(false);
	const full = Array.from({ length: 24 }, (_, i) => ({ ...change, id: `work_${i}` }));
	const r = parseWriterReply(JSON.stringify({ $tasks: full }), [], undefined, transcript, now);
	if (!r.ok) throw new Error(r.error);
	expect(parseWriterReply(JSON.stringify({ $tasks: [change] }), [], r.tasks, transcript, now).ok).toBe(false);
	expect(r.tasks.items.map(t => t.id)).toEqual(full.map(t => t.id));
	const resolved = { ...change, id: "work_3", status: "completed", owner: "none", next: "", remaining: [], delivered: ["Tests"] };
	const next = parseWriterReply(JSON.stringify({ $tasks: [change, resolved] }), [], r.tasks, transcript, now);
	if (!next.ok) throw new Error(next.error);
	expect(next.tasks.items.map(t => t.id)).toEqual([...full.filter(t => t.id !== "work_3").map(t => t.id), "test"]);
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
