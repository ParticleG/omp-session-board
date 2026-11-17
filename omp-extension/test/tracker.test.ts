import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import type { SessionState } from "../src/contract";
import type { Entry } from "../src/delta";
import { type BoardPaths, boardPaths, controlFile, readState, sessionFile, writeJsonAtomic } from "../src/store";
import { type ModelRunner, type Persisted, Tracker } from "../src/tracker";
import { assistant, git, schemaErrors, tempDir, user } from "./helpers";

interface Harness {
	tracker: Tracker;
	branch: Entry[];
	prompts: string[];
	replies: Reply[];
	persisted: Persisted[];
	paths: BoardPaths;
	read(): Promise<SessionState>;
}

/** A writer reply: text, a failure, or a promise of text (to hold an update open). */
type Reply = string | Error | Promise<string>;
let clock = Date.parse("2026-11-17T00:00:00.000Z");

function harness(cwd: string, restored: Persisted | null = null): Harness {
	const paths = boardPaths(tempDir("sb-board"));
	const branch: Entry[] = [];
	const prompts: string[] = [];
	const replies: Reply[] = [];
	const persisted: Persisted[] = [];
	const runner: ModelRunner = {
		resolved: "fake/writer",
		async run(prompt) {
			prompts.push(prompt);
			const reply = (await replies.shift()) ?? '{"goal":null,"inProgress":null,"waitingOnMe":null,"next":null}';
			if (reply instanceof Error) throw reply;
			return reply;
		},
		async dispose() {},
	};
	const tracker = new Tracker(
		{
			paths,
			now: () => new Date((clock += 1000)).toISOString(),
			branch: () => branch,
			createRunner: async () => runner,
			persist: p => persisted.push(p),
			log: () => {},
			sleep: async () => {},
			retryDelaysMs: [0, 0],
		},
		{ sessionId: "019a-test-session", title: "demo", cwd, sessionFile: null, pid: 1, pane: 7 },
		restored,
	);
	return {
		tracker,
		branch,
		prompts,
		replies,
		persisted,
		paths,
		async read() {
			await tracker.idle();
			const state = await readState(paths, "019a-test-session");
			if (!state) throw new Error("no state file");
			return state;
		},
	};
}

function repo(): string {
	const dir = tempDir("sb-repo");
	git(dir, "init", "-q", "-b", "main");
	git(dir, "commit", "-q", "--allow-empty", "-m", "start");
	return dir;
}

describe("Tracker", () => {
	test("a session that never turned tracking on writes nothing", async () => {
		const h = harness(repo());
		await h.tracker.onInput("please do X");
		await h.tracker.onRunEnd();
		await h.tracker.heartbeat();
		await h.tracker.idle();
		expect(fs.existsSync(sessionFile(h.paths, "019a-test-session"))).toBe(false);
		expect(h.prompts).toEqual([]);
	});

	test("Decided keeps the user's words; Done and the columns follow each run", async () => {
		const dir = repo();
		const h = harness(dir);
		h.replies.push('{"goal":"Build the board","inProgress":"idle","waitingOnMe":"none","next":"wait for request"}');
		await h.tracker.enable("@smol");
		let state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state.columns.goal).toMatchObject({ text: "Build the board", status: "fresh", coversTurn: 0 });
		expect(h.persisted.at(-1)).toMatchObject({ enabled: true, model: "@smol" });

		const words = "  选 A 不选 B，因为 B 要改协议。\n第二行  ";
		await h.tracker.onInput(words);
		await h.tracker.onInput("/board status");
		state = (await readState(h.paths, "019a-test-session")) as SessionState;
		expect(state.decided.items.map(i => i.text)).toEqual([words.trim()]);

		h.branch.push(user(words), assistant("Done: wrote b.txt and committed."));
		fs.writeFileSync(`${dir}/b.txt`, "b\n");
		git(dir, "add", "b.txt");
		git(dir, "commit", "-q", "-m", "add b");
		h.replies.push('{"goal":null,"inProgress":"committing b.txt","waitingOnMe":"none","next":"open PR"}');
		await h.tracker.onRunEnd();
		state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state.turn).toBe(1);
		expect(state.done.commits.map(c => c.subject)).toEqual(["add b"]);
		expect(state.done.files).toEqual([{ path: "b.txt", status: "A" }]);
		expect(state.columns.goal).toMatchObject({ text: "Build the board", status: "fresh", coversTurn: 1 });
		expect(state.columns.next).toMatchObject({ text: "open PR", status: "fresh" });
		expect(state.writer).toMatchObject({ state: "idle", coveredTurn: 1, resolved: "fake/writer" });
		expect(h.prompts[1]).toContain(words.trim().split("\n")[0]);
	});

	test("each writer update only carries the transcript added since the previous one", async () => {
		const h = harness(repo());
		h.branch.push(user("old request alpha"), assistant("old answer alpha"));
		await h.tracker.enable("@smol");
		await h.read();
		h.branch.push(user("new request beta"), assistant("new answer beta"));
		await h.tracker.onRunEnd();
		const state = await h.read();
		expect(h.prompts).toHaveLength(2);
		expect(h.prompts[0]).toContain("old request alpha");
		expect(h.prompts[1]).toContain("new request beta");
		expect(h.prompts[1]).not.toContain("old request alpha");
		expect(state.writer.lastDelta).toMatchObject({ entries: 2, reset: false, toEntry: h.branch.at(-1)?.id });
	});

	test("a message typed while the writer runs reaches the next update", async () => {
		const h = harness(repo());
		await h.tracker.enable("@smol");
		await h.read();
		const hold = Promise.withResolvers<string>();
		h.replies.push(hold.promise);
		await h.tracker.onInput("first message");
		await h.tracker.onRunEnd(); // update 2 starts and waits on `hold`
		await h.tracker.onInput("typed during the update");
		hold.resolve('{"goal":null,"inProgress":null,"waitingOnMe":null,"next":null}');
		await h.read();
		await h.tracker.onRunEnd();
		await h.read();
		expect(h.prompts[1]).toContain("- first message");
		expect(h.prompts[1]).not.toContain("typed during the update");
		expect(h.prompts[2]).toContain("- typed during the update");
		expect(h.prompts[2]).not.toContain("- first message");
	});

	test("a failing writer marks the behind columns failed, then recovers", async () => {
		const h = harness(repo());
		h.replies.push('{"goal":"G","inProgress":"I","waitingOnMe":"none","next":"N"}');
		await h.tracker.enable("@smol");
		await h.read();
		h.replies.push(new Error("rate limited"), "not json", new Error("rate limited again"));
		h.branch.push(user("next step"));
		await h.tracker.onRunEnd();
		let state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state.writer).toMatchObject({ state: "failed", lastError: "rate limited again", coveredTurn: 0 });
		for (const col of Object.values(state.columns)) expect(col).toMatchObject({ status: "failed", coversTurn: 0 });
		expect(state.columns.goal.text).toBe("G");

		h.replies.push('{"goal":null,"inProgress":"back","waitingOnMe":null,"next":null}');
		await h.tracker.onRunEnd();
		state = await h.read();
		expect(state.writer.state).toBe("idle");
		expect(state.columns.inProgress).toMatchObject({ text: "back", status: "fresh", coversTurn: 2 });
	});

	test("turning tracking off stops updates; an untrack request removes the state file", async () => {
		const h = harness(repo());
		await h.tracker.enable("@smol");
		await h.read();
		await h.tracker.disable();
		await h.tracker.onInput("ignored");
		await h.tracker.onRunEnd();
		const state = await h.read();
		expect(state.tracking).toBe(false);
		expect(state.decided.items).toEqual([]);
		expect(h.prompts).toHaveLength(1);

		await h.tracker.enable("@smol");
		await h.read();
		await writeJsonAtomic(controlFile(h.paths, "019a-test-session"), {
			schema: "omp-session-board/control@1",
			action: "untrack",
			at: "2026-11-17T00:00:00.000Z",
		});
		await h.tracker.heartbeat();
		expect(fs.existsSync(sessionFile(h.paths, "019a-test-session"))).toBe(false);
		expect(fs.existsSync(controlFile(h.paths, "019a-test-session"))).toBe(false);
		expect(h.tracker.enabled).toBe(false);
	});

	test("shutdown keeps the session on the board as exited", async () => {
		const h = harness(repo());
		await h.tracker.enable("@smol");
		await h.read();
		await h.tracker.shutdown();
		const state = (await readState(h.paths, "019a-test-session")) as SessionState;
		expect(state).toMatchObject({ live: false, tracking: true, resume: { argv: ["omp", "--resume", "019a-test-session"] } });
		expect(state.endedAt).not.toBeNull();
		expect(schemaErrors(state)).toEqual([]);
	});

	test("resuming a tracked session continues it, unless the board removed it meanwhile", async () => {
		const dir = repo();
		const restored: Persisted = {
			enabled: true,
			model: "@smol",
			baseline: { repo: dir, head: null, snapshot: null, untracked: [] },
		};
		const resumed = harness(dir, restored);
		await resumed.tracker.resume();
		expect(await resumed.read()).toMatchObject({ tracking: true, live: true, endedAt: null });

		const removed = harness(dir, restored);
		await writeJsonAtomic(controlFile(removed.paths, "019a-test-session"), {
			schema: "omp-session-board/control@1",
			action: "untrack",
			at: "2026-11-17T00:00:00.000Z",
		});
		await removed.tracker.resume();
		expect(removed.tracker.enabled).toBe(false);
		expect(removed.persisted.at(-1)?.enabled).toBe(false);
		expect(fs.existsSync(sessionFile(removed.paths, "019a-test-session"))).toBe(false);
	});
});

test("readers never observe a partially written state file", async () => {
	const file = sessionFile(boardPaths(tempDir("sb-atomic")), "atomic");
	const big = { schema: "x", payload: "y".repeat(2_000_000) };
	await writeJsonAtomic(file, big);
	let reads = 0;
	let writing = true;
	const writer = (async () => {
		for (let i = 0; i < 20; i++) await writeJsonAtomic(file, { ...big, i });
		writing = false;
	})();
	while (writing) {
		JSON.parse(fs.readFileSync(file, "utf8")); // throws on a torn file
		reads++;
		await Bun.sleep(0); // yield to the I/O loop so the concurrent writer advances; no real delay
	}
	await writer;
	expect(reads).toBeGreaterThan(0);
});
