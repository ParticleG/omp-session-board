import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { dispatch, scan } from "../src/native-scan";
import { candidate, Decisions, readDecisions, roleModel } from "../src/semantic-runner";
import { prepare, type Decision } from "../src/semantic";
import { MODELS_SCHEMA, SESSION_SCHEMA } from "../src/contract";
import { tempDir } from "./helpers";

const at = new Date(Date.now() - 600000).toISOString();
const answer = "Which location would you prefer for the new archive?";
const item = (id: string) => prepare([{ id, at, source: "human", answer }])!;
const job = (id: string) => candidate("provider/small", "session", item(id));
const decide = (): Decision => ({ turn: 0, code: "choice" });
let dir: string;
let file: string;
beforeEach(() => {
	dir = realpathSync(tempDir("sb-decisions"));
	file = join(dir, "semantic.sqlite");
});
afterEach(() => rmSync(dir, { force: true, recursive: true }));

test("reloading during a batch cannot bill twice, and only a new answer or model misses the cache", async () => {
	const a = new Decisions(file);
	const b = new Decisions(file);
	const work = job("first");
	let calls = 0;
	await a.run([work, work], async rows => {
		calls++;
		expect(rows).toHaveLength(1);
		expect(b.lookup(work, Date.now())).toBe("pending");
		await b.run([work], async () => { calls++; return [decide()]; });
		return [decide()];
	});
	a.close();
	b.close();
	const reopened = new Decisions(file);
	const same = job("first");
	same.item.input[0]!.prediction = "Late draft";
	await reopened.run([same], async () => { calls++; return [decide()]; });
	expect(calls).toBe(1);
	expect(reopened.lookup(same, Date.now())).toMatchObject({ kind: "act", semantic: true, anchor: "first" });
	expect(reopened.lookup(job("second"), Date.now())).toBeUndefined();
	expect(reopened.lookup(candidate("other/small", "session", same.item), Date.now())).toBeUndefined();
	reopened.close();
	expect(readFileSync(file).includes(answer)).toBe(false);
});

test("quota survives reloads, respects retry-after-ms across sessions and never hides cached hits", async () => {
	const model = "provider/small";
	const a = new Decisions(file);
	const before = Date.now();
	await a.run([job("known")], async () => [decide()]);
	const error = JSON.stringify({ type: "message_end", message: {
		role: "assistant", provider: "provider", model: "small", stopReason: "error",
		errorMessage: "private-diagnostic usage_limit_reached retry-after-ms=11508000",
	} });
	await a.run([job("limited")], async () => readDecisions(error, model, 1));
	a.close();
	const b = new Decisions(file);
	expect(b.failure(job("limited"))).toBe("quota");
	expect(b.limited(model, before + 11507000)).toBe(true);
	expect(b.limited(model, Date.now() + 11508000)).toBe(false);
	expect(b.lookup(job("known"), Date.now())).toMatchObject({ code: "choice" });
	let calls = 0;
	const other = candidate(model, "other-session", item("next"));
	await b.run([other], async () => { calls++; return [decide()]; });
	expect(calls).toBe(0);
	expect(b.lookup(other, Date.now())).toBeUndefined();
	await b.run([candidate("other/small", "other-session", item("next"))], async () => { calls++; return [decide()]; });
	expect(calls).toBe(1);
	b.close();
	for (const value of ["private-diagnostic", model, answer]) expect(readFileSync(file).includes(value)).toBe(false);
});

test("wrong model and malformed replies cannot impose a provider cooldown", async () => {
	const cache = new Decisions(file);
	for (const reason of ["identity", "response"] as const) {
		const message = { role: "assistant", provider: "provider", model: reason === "identity" ? "foreign" : "small",
			stopReason: reason === "identity" ? "error" : "stop", errorMessage: "usage_limit_reached", content: [] };
		await cache.run([job(reason)], async () => readDecisions(JSON.stringify({ type: "message_end", message }), "provider/small", 1));
		expect(cache.failure(job(reason))).toBe(reason);
		expect(cache.limited("provider/small", Date.now())).toBe(false);
	}
	cache.close();
});

test("a bad attribution fails the batch without partial results or an immediate retry", async () => {
	const cache = new Decisions(file);
	const batch = Array.from({ length: 10 }, (_, i) => job(`turn${i}`));
	let size = 0;
	await cache.run(batch, async items => {
		size = items.length;
		return items.map((_, i) => ({ ...decide(), turn: i === 8 ? 2 : 0 }));
	});
	expect(size).toBe(9);
	expect(cache.lookup(batch[0]!, Date.now())).toBe("failed");
	expect(cache.lookup(batch[8]!, Date.now() + 310000)).toBeUndefined();
	await cache.run(batch, async rows => { size = rows.length; return rows.map(decide); });
	expect(size).toBe(1);
	expect(cache.lookup(batch[9]!, Date.now())).toMatchObject({ kind: "act" });
	cache.close();
});

test("an expired claim can be reclaimed, but its late response cannot overwrite the new decision", async () => {
	const a = new Decisions(file), b = new Decisions(file);
	const work = job("expired");
	const { Database } = await import("bun:sqlite");
	const sqlite = new Database(file);
	await a.run([work], async () => {
		sqlite.query("UPDATE decisions SET until_ms=0 WHERE key=?").run(work.key);
		await b.run([work], async () => [decide()]);
		return [{ code: "done", turn: 0 }];
	});
	expect(a.lookup(work, Date.now())).toMatchObject({ code: "choice" });
	sqlite.close();
	a.close();
	b.close();
});

test("live @smol selectors resolve aliases and provider tags, never a fuzzy or cyclic model", () => {
	const resolve = (smol: unknown) => roleModel({key: "modelRoles", value: {smol, tiny: "ollama/qwen3:32b:high", loop: "@smol"}});
	expect(resolve("@tiny")).toBe("ollama/qwen3:32b");
	expect(resolve("ollama/qwen3:32b")).toBe("ollama/qwen3:32b");
	expect(resolve("router/vendor/name:free")).toBe("router/vendor/name:free");
	for (const invalid of ["qwen3", "ollama/", "test/x --flag", "test/x;echo", "test/x\n", "@missing", "@loop", null]) {
		expect(resolve(invalid)).toBeUndefined();
	}
	const result = JSON.stringify({ type: "message_end", message: {
		role: "assistant", stopReason: "stop", provider: "ollama", model: "qwen3:32b",
		content: [{type: "text", text: JSON.stringify([{i: 0, turn: 0, code: "choice"}])}],
	} });
	expect(readDecisions(result, "ollama/qwen3:32b", 1)).toEqual([decide()]);
	expect(() => readDecisions(result, "other/qwen3:32b", 1)).toThrow();
});

test("rules survive a missing model; a queued classification skips resumed, tracked and replaced turns", async () => {
	const id = "019b421e-33ca-7123-80fd-9b02a327216d";
	const path = join(dir, "--demo--", `2026-12-20T12-00-00-000Z_${id}.jsonl`);
	mkdirSync(join(dir, "--demo--"));
	mkdirSync(join(dir, "sessions"));
	const rows = [
		{ type: "session", version: 3, id, timestamp: at, cwd: "/demo" },
		{ type: "message", id: "q", parentId: null, timestamp: at, message: { role: "user", content: "部署" } },
		{ type: "message", id: "a", parentId: "q", timestamp: at, message: { role: "assistant", stopReason: "stop", content: "请你确认是否授权部署？" } },
	];
	writeFileSync(path, rows.map(r => JSON.stringify(r) + "\n").join(""));
	const requests = [{id, path}];
	const semantic = {dir, state: dir, interactiveZsh: true};
	const [rule] = scan({requests}, dir);
	expect(rule?.hint).toMatchObject({anchor: "a"});
	writeFileSync(join(dir, "models.json"), JSON.stringify({schema: MODELS_SCHEMA, roles: [{id: "@smol", model: "old/remote"}]}));
	let live: string | undefined;
	const resolve = () => live;
	const read = () => scan({requests, semantic}, dir, resolve)[0];
	expect(read()).toMatchObject({ ...rule, semanticFailed: true });
	let lookups = 0;
	const local = scan({requests: [{id, path, localOnly: true}], semantic}, dir, () => { lookups++; return live; });
	expect(local[0]).toEqual(rule);
	expect(lookups).toBe(0);
	live = "ollama/qwen3:32b";
	const probe = scan({requests: [{id, path, localOnly: true, probeRole: true}], semantic}, dir, resolve);
	expect(probe[0]).toEqual({...rule!, resolvedModel: live});
	const pending = read();
	if (!pending || !("key" in pending) || !pending.key) throw new Error("expected a queued decision");
	const job = { id, path, key: pending.key, activity: "idle", since: at, startedAt: at, pid: 42, turn: 0 };
	const status = { schema: SESSION_SCHEMA, backend: { kind: "omp", pid: job.pid }, sessionId: id, sessionFile: path,
		turn: 0, live: true, tracking: false, trackingMode: "basic", heartbeatAt: new Date().toISOString(), startedAt: at, activity: {state: "idle", since: at} };
	const state = (patch: object) => writeFileSync(join(dir, "sessions", id + ".json"), JSON.stringify({...status, ...patch}));
	const permit = "approved";
	const lease = join(dir, "semantic.lease");
	let calls = 0;
	const models: string[] = [];
	const run = (request = job, lookup = resolve) => dispatch({requests: [request], semantic, permit}, dir, async (model, items, permitted, options) => {
		expect(options.interactiveZsh).toBe(true);
		expect(permitted()).toBe(true);
		calls++;
		models.push(model);
		return items.map(() => ({ turn: 0, code: "next" }));
	}, lookup);
	state({});
	await run();
	writeFileSync(lease, JSON.stringify("revoked"));
	await run();
	writeFileSync(lease, JSON.stringify(permit));
	live = "other/model";
	await run();
	live = "ollama/qwen3:32b";
	for (const patch of [{tracking: true}, {trackingMode: "full"}, {trackingMode: "actions"}, {live: false}, {activity: {state: "working", since: at}}, {heartbeatAt: at},
		{activity: {state: "idle", since: new Date().toISOString()}}, {backend: {kind: "omp", pid: 51}}, {turn: 1},
		{schema: "invalid"}, {sessionFile: "other.jsonl"}, {sessionId: "other"}, {backend: {kind: "other", pid: 42}}]) {
		state(patch);
		await run();
	}
	state({});
	await run({...job, key: "superseded"});
	const control = join(dir, "control", id + ".json");
	mkdirSync(join(dir, "control"));
	writeFileSync(control, JSON.stringify({action: "track"}));
	await run();
	rmSync(control);
	const original = readFileSync(path, "utf8");
	writeFileSync(path, original.replace("授权部署", "提交更改"));
	await run();
	writeFileSync(path, original);
	expect(calls).toBe(0);
	expect(read()).toMatchObject({semanticPending: true, key: pending.key});
	await run();
	await run();
	expect(calls).toBe(1);
	// Keep the direct rule-based request, without mislabeling it as model output.
	expect(read()?.hint).toEqual(rule?.hint);
	const other = original.replace("请你确认是否授权部署？", "结果已整理。请按计划推进。");
	writeFileSync(path, other);
	const changed = read();
	if (!changed || !("key" in changed) || !changed.key) throw new Error("expected fresh work");
	await run({...job, key: changed.key});
	expect(calls).toBe(2);
	expect(read()?.hint).toMatchObject({semantic: true, code: "next", anchor: "a"});
	expect(scan({requests}, dir)[0]?.hint).toBeUndefined();
	expect(models).toEqual(["ollama/qwen3:32b", "ollama/qwen3:32b"]);

	// An unchanged attachment snapshot must not authorize reuse or dispatch
	// after a live role change. Race the final lookup inside the claimed lease.
	for (const race of ["track", "replace", "role"]) {
		live = "local/" + race;
		writeFileSync(path, other);
		state({});
		const fresh = read();
		if (!fresh || !("key" in fresh) || !fresh.key) throw new Error("expected a different cache identity");
		let resolutions = 0;
		await run({...job, key: fresh.key}, () => {
			if (++resolutions === 2) {
				if (race === "track") state({tracking: true});
				else if (race === "replace") writeFileSync(path, original);
				else live = "another/model";
			}
			return live;
		});
		expect(resolutions).toBe(2);
		expect(calls).toBe(2);
	}
});
