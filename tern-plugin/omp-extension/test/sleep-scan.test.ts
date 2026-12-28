import { afterEach, beforeEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { SESSION_SCHEMA } from "../src/contract";
import { dispatch, scan } from "../src/native-scan";
import { tempDir } from "./helpers";

const id = "019b421e-33ca-7123-80fd-9b02a327216d";
const at = "2024-02-01T12:00:00.000Z";
const answer = "请你确认是否授权部署？";
const permit = "enabled";
const resolve = () => "provider/small";
let dir: string;

function stopped(session: string, content: string) {
	const path = join(dir, `2024-02-01T12-00-00-000Z_${session}.jsonl`);
	const rows = [
		{ type: "session", id: session },
		{ type: "message", id: "q", parentId: null, timestamp: at, message: { role: "user", content: "private user request" } },
		{ type: "message", id: "a", parentId: "q", timestamp: at, message: { role: "assistant", stopReason: "stop", content } },
	];
	writeFileSync(path, rows.map(row => JSON.stringify(row) + "\n").join(""));
	return { id: session, path };
}

function key(row: object | undefined) {
	if (!row || !("key" in row) || typeof row.key !== "string") throw new Error("Expected queued decision");
	return row.key;
}

function fixture() {
	const request = { ...stopped(id, answer), sleepingPane: 7 };
	const pane = { pane: 7, omp_session_file: request.path, hibernated: true, exited: null };
	const inspect = () => ({ panes: [pane] });
	const semantic = { dir, state: dir };
	const scanOne = (reader: () => unknown = inspect) => scan({ requests: [request], semantic }, dir, resolve, reader)[0];
	const job = () => ({ ...request, key: key(scanOne()) });
	const lease = join(dir, "semantic.lease");
	const state = join(dir, "sessions", `${id}.json`);
	const control = join(dir, "control", `${id}.json`);
	const offline = { schema: SESSION_SCHEMA, sessionId: id, sessionFile: request.path, backend: { kind: "omp" },
		tracking: false, trackingMode: "basic", live: false, activity: { state: "done" } };
	writeFileSync(lease, JSON.stringify(permit));
	return { request, pane, inspect, semantic, scanOne, job, lease, state, control, offline };
}

beforeEach(() => {
	dir = realpathSync(tempDir("sb-sleep-scan"));
	mkdirSync(join(dir, "sessions"));
	mkdirSync(join(dir, "control"));
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));

test("without a board file, cold scans recompute rules and recover only authorized opaque decisions", async () => {
	const { request, inspect, semantic, scanOne, job, state } = fixture();
	const original = readFileSync(request.path, "utf8");
	let roles = 0;
	const local = () => scan({ requests: [request], state: dir }, dir, () => { roles++; return resolve(); }, inspect)[0];
	const rule = local();
	expect(rule?.hint).toMatchObject({ anchor: "a", at });
	expect(roles).toBe(0);
	expect(existsSync(join(dir, "semantic.sqlite"))).toBe(false);
	const batch = { requests: [job()], semantic, permit };
	let calls = 0;
	const run = () => dispatch(batch, dir, async () => {
		calls++;
		return [{ turn: 0, code: "choice" }];
	}, resolve, inspect);
	await run();
	const recovered = scanOne();
	expect(recovered?.hint).toMatchObject({ anchor: "a", code: "choice", semantic: true });
	expect(recovered).not.toHaveProperty("key");
	await run();
	expect(calls).toBe(1);
	expect(local()).toEqual(rule);
	expect(readFileSync(request.path, "utf8")).toBe(original);
	expect(existsSync(state)).toBe(false);
	const db = readFileSync(join(dir, "semantic.sqlite"));
	for (const text of [answer, "private user request", request.path]) {
		expect(db.includes(text)).toBe(false);
		expect(JSON.stringify(recovered)).not.toContain(text);
	}
});

test("a sleeping pane must still own the exact file and be unique across paths and live panes", async () => {
	const { pane, semantic, scanOne, job } = fixture();
	const batch = { requests: [job()], semantic, permit };
	let calls = 0;
	const other = { ...pane, pane: 8, omp_session_file: join(dir, `other_${id}.jsonl`) };
	for (const panes of [[], [other], [{ ...other, pane: 7 }], [{ ...pane, pane: 8 }], [{ ...pane, pane: "7" }],
		[{ ...pane, hibernated: false }], [{ ...pane, exited: 0 }], [pane, pane], [pane, { ...pane, pane: 8 }],
		[pane, other], [pane, { ...other, hibernated: false }]]) {
		const read = () => ({ panes });
		expect(scanOne(read)?.observedAt).toBeUndefined();
		await dispatch(batch, dir, async () => { calls++; return []; }, resolve, read);
	}
	expect(calls).toBe(0);
	expect(scanOne(() => { throw new Error("unavailable"); })?.hint).toBeUndefined();
	expect(scanOne(() => ({ panes: [pane, { ...other, exited: 0 }] }))?.hint).toMatchObject({ anchor: "a" });
});

test("unreadable, linked, tracked, live and controlled snapshots never count as missing", async () => {
	const { semantic, scanOne, inspect, job, offline, state, control } = fixture();
	const batch = { requests: [job()], semantic, permit };
	let calls = 0;
	async function rejected() {
		expect(scanOne()?.hint).toBeUndefined();
		await dispatch(batch, dir, async () => { calls++; return []; }, resolve, inspect);
	}
	for (const patch of [{}, { trackingMode: undefined }, { live: true, heartbeatAt: at }]) {
		writeFileSync(state, JSON.stringify({ ...offline, ...patch }));
		expect(scanOne()?.hint).toMatchObject({ anchor: "a" });
	}
	for (const patch of [{ schema: "invalid" }, { sessionFile: "other" }, { sessionId: "other" }, { tracking: true },
		{ trackingMode: "actions" }, { trackingMode: null }, { live: undefined }, { live: true, heartbeatAt: new Date().toISOString() },
		{ live: true, heartbeatAt: "invalid" }, { activity: { state: "working" } }, { backend: { kind: "other" } }]) {
		writeFileSync(state, JSON.stringify({ ...offline, ...patch }));
		await rejected();
	}
	for (const malformed of ["", "null", "{"]) {
		writeFileSync(state, malformed);
		await rejected();
	}
	rmSync(state);
	symlinkSync(join(dir, "missing"), state);
	await rejected();
	rmSync(state);
	writeFileSync(control, JSON.stringify({ action: "track" }));
	await rejected();
	expect(calls).toBe(0);
});

test("local-only, disabled and archived jobs cannot use a pending authorization", async () => {
	const { request, job, lease, semantic, inspect } = fixture();
	const queued = job();
	let calls = 0;
	const run = (localOnly = false) => dispatch({ requests: [{ ...queued, localOnly }], semantic, permit }, dir,
		async () => { calls++; return [{ turn: 0, code: "choice" }]; }, resolve, inspect);
	await run(true);
	writeFileSync(lease, "null");
	await run();
	writeFileSync(lease, JSON.stringify("replacement"));
	await run();
	expect(calls).toBe(0);
	const row = scan({ requests: [request], semantic }, dir, () => { throw new Error(request.path); }, inspect)[0];
	expect(row).toMatchObject({ semanticFailed: true, semanticFailure: "role", hint: { anchor: "a" } });
	expect(JSON.stringify(row)).not.toContain(request.path);
	const unavailable = scan({ requests: [request], semantic: { ...semantic, dir: request.path } }, dir, resolve, inspect)[0];
	expect(unavailable).toMatchObject({ semanticFailed: true, semanticFailure: "cache", hint: { anchor: "a" } });
});

test.each(["control", "live", "answer", "permit"])("a post-claim change to %s prevents dispatch", async race => {
	const { job, semantic, inspect, control, state, offline, lease } = fixture();
	let roles = 0, calls = 0;
	await dispatch({ requests: [job()], semantic, permit }, dir, async () => { calls++; return []; }, () => {
		if (++roles === 2) {
			if (race === "control") writeFileSync(control, "{}");
			if (race === "live") writeFileSync(state, JSON.stringify({ ...offline, live: true, heartbeatAt: new Date().toISOString() }));
			if (race === "answer") stopped(id, "New answer");
			if (race === "permit") writeFileSync(lease, "null");
		}
		return resolve();
	}, inspect);
	expect(roles).toBe(2);
	expect(calls).toBe(0);
});

test("one inventory per phase; a waking pane cannot consume or poison an unrelated live decision", async () => {
	const { request, pane, semantic, scanOne } = fixture();
	const live = stopped("abcd", "Should I publish the report?");
	const other = { ...stopped("beef", "Please review the plan."), sleepingPane: 8 };
	const otherPane = { ...pane, pane: 8, omp_session_file: other.path };
	const status = { schema: SESSION_SCHEMA, sessionId: live.id, sessionFile: live.path, backend: { kind: "omp", pid: 42 },
		live: true, tracking: false, turn: 1, heartbeatAt: new Date().toISOString(), startedAt: at, activity: { state: "done", since: at } };
	writeFileSync(join(dir, "sessions", `${live.id}.json`), JSON.stringify(status));
	let inspections = 0;
	const inspect = () => ({ panes: [{ ...pane, hibernated: ++inspections < 3 }, otherPane] });
	const read = () => scan({ requests: [request, live, other], semantic }, dir, resolve, inspect);
	const rows = read();
	expect(inspections).toBe(1);
	const jobs = [{ ...request, key: key(rows[0]) },
		{ ...live, key: key(rows[1]), startedAt: at, since: at, pid: 42, turn: 1, activity: "done" },
		{ ...other, key: key(rows[2]) }];
	const sent: (string | undefined)[] = [];
	await dispatch({ requests: jobs, semantic, permit }, dir, async (_, items) => {
		for (const item of items) sent.push(item.input[0]?.answer);
		return [{ turn: 0, code: "choice" }, { turn: 0, code: "review" }];
	}, resolve, inspect);
	expect(inspections).toBe(3);
	expect(sent).toEqual(["Should I publish the report?", "Please review the plan."]);
	const [, liveRow, sleepingRow] = read();
	expect(liveRow?.hint).toMatchObject({ semantic: true, code: "choice" });
	expect(sleepingRow?.hint).toMatchObject({ semantic: true, code: "review" });
	expect(scanOne()).toMatchObject({ semanticPending: true, key: key(rows[0]) });
});
