import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import type { CommandRunner } from "../src/command";
import { type BoardConfig, defaultConfig } from "../src/config";
import type { ColumnState, SessionState } from "../src/contract";
import type { Entry } from "../src/delta";
import {
	type BoardPaths,
	boardPaths,
	controlFile,
	readState,
	sessionFile,
	writeJsonAtomic,
	writeState,
	writerFile,
} from "../src/store";
import { type ModelRunner, type Persisted, type RunnerSpec, Tracker, type TrackerDeps } from "../src/tracker";
import { assistant, git, schemaErrors, tempDir, user } from "./helpers";

/** A writer reply: text, a failure, or a promise of text (to hold an update open). */
type Reply = string | Error | Promise<string>;

interface Harness {
	tracker: Tracker;
	branch: Entry[];
	prompts: string[];
	models: string[];
	specs: RunnerSpec[];
	/** The writer's conversation as omp keeps it: each prompt, then its reply when there is one. */
	history: string[];
	replies: Reply[];
	persisted: Persisted[];
	commands: { command: string; stdin: string }[];
	config: BoardConfig;
	paths: BoardPaths;
	/** What omp reports as the session file now; undefined keeps the one at start. */
	ompFile: string | null | undefined;
	read(): Promise<SessionState>;
}

const ID = "019a-test-session";
let clock = Date.parse("2026-11-17T00:00:00.000Z");
const EMPTY = '{"goal":null,"inProgress":null,"waitingOnMe":null,"next":null}';

/** An omp session file on disk, as omp leaves one for a session with a reply. */
function ompSessionFile(): string {
	const file = `${tempDir("sb-omp")}/session.jsonl`;
	fs.writeFileSync(file, "{}\n");
	return file;
}

function harness(
	cwd: string,
	restored: Persisted | null = null,
	ompFile: string | null = ompSessionFile(),
	options: Partial<Pick<TrackerDeps, "command" | "log">> = {},
): Harness {
	const paths = boardPaths(tempDir("sb-board"));
	const config = defaultConfig();
	const h: Omit<Harness, "tracker" | "read"> = {
		branch: [],
		prompts: [],
		models: [],
		specs: [],
		history: [],
		replies: [],
		persisted: [],
		commands: [],
		config,
		paths,
		ompFile: undefined,
	};
	const command: CommandRunner = async (cmd, _cwd, stdin) => {
		h.commands.push({ command: cmd, stdin });
		return { ok: true, text: `ran ${cmd}`, error: null };
	};
	const tracker = new Tracker(
		{
			paths,
			now: () => new Date((clock += 1000)).toISOString(),
			branch: () => h.branch,
			config: () => h.config,
			createRunner: async spec => {
				h.models.push(spec.model);
				h.specs.push(spec);
				// omp starts a new conversation when the writer file is gone.
				const file = writerFile(paths, ID);
				if (!fs.existsSync(file)) {
					h.history.length = 0;
					fs.mkdirSync(paths.writers, { recursive: true });
					fs.writeFileSync(file, "");
				}
				const runner: ModelRunner = {
					resolved: `fake/${spec.model}`,
					async run(prompt) {
						h.prompts.push(prompt);
						h.history.push(`user: ${prompt}`);
						const reply = (await h.replies.shift()) ?? EMPTY;
						if (reply instanceof Error) throw reply;
						h.history.push(`assistant: ${reply}`);
						return reply;
					},
					checkpoint: () => String(h.history.length),
					async rollback(checkpoint) {
						h.history.length = checkpoint === null ? 0 : Number(checkpoint);
					},
					async dispose() {},
				};
				return runner;
			},
			persist: p => h.persisted.push(p),
			log: options.log ?? (() => {}),
			command: options.command ?? command,
			sleep: async () => {},
			retryDelaysMs: [0, 0],
			sessionFile: () => self.ompFile,
		},
		{ sessionId: ID, title: "demo", cwd, sessionFile: ompFile, pid: 1, pane: 7, version: "1.2.3", commit: "0a1b2c" },
		restored,
	);
	const self: Harness = {
		...h,
		tracker,
		async read() {
			await tracker.idle();
			const state = await readState(paths, ID);
			if (!state) throw new Error("no state file");
			return state;
		},
	};
	return self;
}

function repo(): string {
	const dir = tempDir("sb-repo");
	git(dir, "init", "-q", "-b", "main");
	git(dir, "commit", "-q", "--allow-empty", "-m", "start");
	return dir;
}

function col(state: SessionState, id: string): ColumnState {
	const c = state.columns.find(x => x.id === id);
	if (!c) throw new Error(`no column ${id}`);
	return c;
}

async function request(paths: BoardPaths, action: "track" | "untrack"): Promise<void> {
	await writeJsonAtomic(controlFile(paths, ID), { schema: "omp-session-board/control@1", action, at: "2026-11-17T00:00:00.000Z" });
}

describe("presence", () => {
	test("an untracked session is listed with its activity but records nothing", async () => {
		const h = harness(repo());
		await h.tracker.start();
		let state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state).toMatchObject({
			tracking: false,
			live: true,
			columns: [],
			activity: { state: "idle" },
			tern: { pane: 7 },
			backend: { kind: "omp", pid: 1, version: "1.2.3", commit: "0a1b2c" },
		});

		await h.tracker.onInput("please do X");
		await h.tracker.onActivity("waiting", "Pick A or B?");
		state = await h.read();
		expect(state.activity).toMatchObject({ state: "waiting", question: "Pick A or B?" });
		h.branch.push(user("please do X"), assistant("Did X.\nMore detail."));
		await h.tracker.onRunEnd();
		state = await h.read();
		expect(state.activity).toMatchObject({ state: "done", message: "Did X.", question: null });
		expect(state.messages.items).toEqual([]);
		expect(state.turn).toBe(0);
		expect(h.prompts).toEqual([]);

		await h.tracker.shutdown();
		expect(fs.existsSync(sessionFile(h.paths, ID))).toBe(false);
	});

	test("autoTrack tracks a session that never chose; an explicit off wins over it", async () => {
		const auto = harness(repo());
		auto.config.autoTrack = true;
		await auto.tracker.start();
		expect((await auto.read()).tracking).toBe(true);

		const optedOut = harness(repo(), { enabled: false, modelOverride: null, baseline: { repo: null, head: null, snapshot: null, untracked: [] } });
		optedOut.config.autoTrack = true;
		await optedOut.tracker.start();
		expect((await optedOut.read()).tracking).toBe(false);
	});

	test("autoTrack leaves out an in-memory session; /board on still tracks it", async () => {
		const memory = harness(repo(), null, null);
		memory.config.autoTrack = true;
		await memory.tracker.start();
		expect((await memory.read()).tracking).toBe(false);
		expect(memory.persisted).toEqual([]);
		await memory.tracker.enable(null);
		expect((await memory.read()).tracking).toBe(true);
	});

	test("a restarted process does not inherit the last one's working or waiting state", async () => {
		const dir = repo();
		const first = harness(dir);
		await first.tracker.start();
		await first.tracker.onActivity("waiting", "A or B?");
		await first.read();
		const again = new Tracker(
			{
				paths: first.paths,
				now: () => new Date((clock += 1000)).toISOString(),
				branch: () => [],
				config: () => first.config,
				createRunner: async () => {
					throw new Error("unused");
				},
				persist: () => {},
				log: () => {},
			},
			{ sessionId: ID, title: "demo", cwd: dir, sessionFile: null, pid: 2, pane: 7, version: "0.0.0-test" },
			null,
		);
		await again.start();
		await again.idle();
		expect((await readState(first.paths, ID))?.activity).toMatchObject({ state: "idle", question: null });
	});
});

describe("tracking", () => {
	test("the writer's kind for the attention column is kept until it writes the column again", async () => {
		const h = harness(repo());
		await h.tracker.start();
		h.replies.push(
			JSON.stringify({ goal: { kind: "decide", text: "g" }, inProgress: "idle", waitingOnMe: { kind: "act", text: "Run `make deploy`." }, next: "n" }),
		);
		await h.tracker.enable(null);
		let state = await h.read();
		expect(col(state, "waitingOnMe")).toMatchObject({ text: "Run `make deploy`.", attentionKind: "act", status: "fresh" });
		expect(col(state, "goal").attentionKind).toBeNull();
		expect(schemaErrors(state)).toEqual([]);

		h.replies.push(EMPTY);
		await h.tracker.onRunEnd();
		state = await h.read();
		expect(col(state, "waitingOnMe")).toMatchObject({ attentionKind: "act", status: "fresh" });

		h.replies.push(JSON.stringify({ waitingOnMe: { kind: "none", text: "none" } }));
		await h.tracker.onRunEnd();
		expect(col(await h.read(), "waitingOnMe")).toMatchObject({ text: "none", attentionKind: "none" });
	});

	test("raw columns hold the user's words and git work; prompt columns follow each run", async () => {
		const dir = repo();
		const h = harness(dir);
		await h.tracker.start();
		h.replies.push('{"goal":"Build the board","inProgress":"idle","waitingOnMe":"none","next":"wait"}');
		await h.tracker.enable(null);
		let state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		// A built-in preset has no name of its own: frontends name it by id.
		expect(state.preset).toEqual({ id: "status", name: "" });
		expect(col(state, "goal").label).toBe("");
		expect(state.columns.map(c => c.id)).toEqual(["goal", "decided", "done", "inProgress", "waitingOnMe", "next"]);
		expect(col(state, "goal")).toMatchObject({ text: "Build the board", status: "fresh", coversTurn: 0 });
		expect(h.persisted.at(-1)).toMatchObject({ enabled: true, modelOverride: null });

		const words = "  选 A 不选 B，因为 B 要改协议。\n第二行  ";
		await h.tracker.onInput(words);
		await h.tracker.onInput("/board status");
		state = await h.read();
		expect(col(state, "decided").items?.map(i => i.text)).toEqual([words.trim()]);
		expect(state.activity.state).toBe("idle");
		h.branch.push(user(words), assistant("Done: wrote b.txt and committed."));
		fs.writeFileSync(`${dir}/b.txt`, "b\n");
		git(dir, "add", "b.txt");
		git(dir, "commit", "-q", "-m", "add b");
		h.replies.push('{"goal":null,"inProgress":"committing","waitingOnMe":"none","next":"open PR"}');
		await h.tracker.onRunEnd();
		state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state.turn).toBe(1);
		expect(col(state, "decided").items?.map(i => i.text)).toEqual([words.trim()]);
		const sha = git(dir, "rev-parse", "HEAD").trim();
		expect(col(state, "done").items).toEqual([
			{ text: "add b", detail: sha.slice(0, 8), icon: "commit", at: null },
			{ text: "b.txt", detail: "A", icon: "file", at: null },
		]);
		expect(col(state, "goal")).toMatchObject({ text: "Build the board", status: "fresh", coversTurn: 1 });
		expect(col(state, "next")).toMatchObject({ text: "open PR", status: "fresh" });
		expect(state.writer).toMatchObject({ state: "idle", coveredTurn: 1, resolved: "fake/@smol" });
		expect(h.prompts[1]).toContain(`- ${words.trim().split("\n")[0]}`);
	});

	test("each writer update only carries the transcript added since the previous one", async () => {
		const h = harness(repo());
		h.branch.push(user("old request alpha"), assistant("old answer alpha"));
		await h.tracker.start();
		await h.tracker.enable(null);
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
		await h.tracker.start();
		await h.tracker.enable(null);
		await h.read();
		const hold = Promise.withResolvers<string>();
		h.replies.push(hold.promise);
		await h.tracker.onInput("first message");
		await h.tracker.onRunEnd();
		await h.tracker.onInput("typed during the update");
		hold.resolve(EMPTY);
		await h.read();
		await h.tracker.onRunEnd();
		await h.read();
		expect(h.prompts[1]).toContain("- first message");
		expect(h.prompts[1]).not.toContain("typed during the update");
		expect(h.prompts[2]).toContain("- typed during the update");
		expect(h.prompts[2]).not.toContain("- first message");
	});

	test("a failing writer marks the behind prompt columns failed, then recovers", async () => {
		const h = harness(repo());
		await h.tracker.start();
		h.replies.push('{"goal":"G","inProgress":"I","waitingOnMe":"none","next":"N"}');
		await h.tracker.enable(null);
		await h.read();
		h.replies.push("not json", new Error("rate limited"));
		h.branch.push(user("next step"));
		await h.tracker.onRunEnd();
		let state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state.writer).toMatchObject({ state: "failed", lastError: "rate limited", coveredTurn: 0 });
		for (const c of state.columns.filter(c => c.method === "prompt")) expect(c).toMatchObject({ status: "failed", coversTurn: 0 });
		expect(col(state, "decided").status).toBe("fresh");
		expect(col(state, "goal").text).toBe("G");

		// The turn ending within the retry wait waits with it; the retry covers that turn too.
		h.replies.push('{"goal":null,"inProgress":"back","waitingOnMe":null,"next":null}');
		await h.tracker.onRunEnd();
		clock = Date.parse(state.writer.retryAt ?? "");
		await h.tracker.heartbeat();
		state = await h.read();
		expect(state.writer.state).toBe("idle");
		expect(col(state, "inProgress")).toMatchObject({ text: "back", status: "fresh", coversTurn: 2 });
	});

	test("a missing interpreter fails only the command column and can recover on the next turn", async () => {
		let missing = true;
		const h = harness(tempDir("sb-plain"), null, ompSessionFile(), {
			command: async (_cmd, _cwd, _stdin, _timeout, config) => {
				if (missing) throw new Error("no shell installed");
				return { ok: true, text: `ready: ${config?.commandShell}`, error: null };
			},
		});
		h.config.commandShell = process.platform === "win32" ? "sh" : "pwsh";
		const preset = h.config.presets[0]!;
		preset.columns = [{ ...preset.columns[0]!, method: "command", command: "read-status" }];
		await h.tracker.start();
		await h.tracker.enable(null);
		const failed = await h.read();
		expect(failed.columns[0]).toMatchObject({ status: "failed", error: "no shell installed", text: "" });
		expect(failed.writer.state).toBe("idle");
		missing = false;
		await h.tracker.onRunEnd();
		expect((await h.read()).columns[0]).toMatchObject({
			status: "fresh", error: null, text: `ready: ${h.config.commandShell}`, coversTurn: 1,
		});
	});

	test("switching the active preset relays the columns and runs command columns on the source", async () => {
		const h = harness(repo());
		await h.tracker.start();
		await h.tracker.enable(null);
		await h.read();
		await h.tracker.onInput("ship the review");
		h.config.presets.push({
			id: "mine",
			name: "Mine",
			columns: [
				{ ...h.config.presets[0]!.columns[0]! },
				{
					id: "echo",
					label: "Echo",
					icon: "terminal",
					method: "command",
					source: "user_messages",
					command: "cat",
					prompt: "",
					height: 4,
					limit: 10,
					attention: false,
				},
				{
					id: "risks",
					label: "Risks",
					icon: "warn",
					method: "prompt",
					source: "transcript",
					command: "",
					prompt: "Risks so far.",
					height: 3,
					limit: 20,
					attention: false,
				},
			],
		});
		h.config.activePreset = "mine";
		h.replies.push('{"goal":null,"risks":"none yet"}');
		await h.tracker.heartbeat();
		const state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state.preset).toEqual({ id: "mine", name: "Mine" });
		expect(state.columns.map(c => c.id)).toEqual(["goal", "echo", "risks"]);
		expect(h.commands).toEqual([{ command: "cat", stdin: "ship the review" }]);
		expect(col(state, "echo")).toMatchObject({ text: "ran cat", status: "fresh" });
		expect(col(state, "risks")).toMatchObject({ text: "none yet", status: "fresh" });
		expect(h.prompts.at(-1)).toContain("### risks (Risks)\nContains: Risks so far.");
	});

	test("a writer model change in the config takes effect at the next update", async () => {
		const h = harness(repo());
		await h.tracker.start();
		await h.tracker.enable(null);
		await h.read();
		h.config.writerModel = "@slow";
		await h.tracker.onRunEnd();
		const state = await h.read();
		expect(h.models).toEqual(["@smol", "@slow"]);
		expect(state.writer).toMatchObject({ model: "@slow", resolved: "fake/@slow" });
	});

	test("the writer's fallback and history limit reach the runner; a change starts a new one", async () => {
		const h = harness(repo());
		await h.tracker.start();
		await h.tracker.enable(null);
		await h.read();
		expect(h.specs).toEqual([{ model: "@smol", fallback: null, historyTokens: 64_000 }]);
		h.config.writerFallbackModel = "@tiny";
		await h.tracker.onRunEnd();
		await h.read();
		expect(h.specs.at(-1)).toEqual({ model: "@smol", fallback: "@tiny", historyTokens: 64_000 });
	});
});

describe("writer failures", () => {
	const OK = '{"goal":"G","inProgress":"I","waitingOnMe":"none","next":"N"}';

	async function started(): Promise<Harness> {
		const h = harness(repo());
		await h.tracker.start();
		h.replies.push(OK);
		await h.tracker.enable(null);
		await h.read();
		return h;
	}

	test("a failed update leaves nothing in the writer's conversation", async () => {
		const h = await started();
		const before = [...h.history];
		h.replies.push("not json", new Error("503 busy"));
		await h.tracker.onRunEnd();
		await h.read();
		expect(h.history).toEqual(before);
		h.replies.push(OK);
		clock = Date.parse((await h.read()).writer.retryAt ?? "");
		await h.tracker.heartbeat();
		await h.read();
		// One prompt and its reply, not the failed attempts' prompts as well.
		expect(h.history.length).toBe(before.length + 2);
	});

	test("a refused request starts the writer's conversation over; the columns keep their values", async () => {
		const h = await started();
		h.branch.push(user("a"), assistant("b"));
		h.replies.push(new Error("400 Invalid request (type=bad_response_status_code)"), '{"inProgress":"after"}');
		await h.tracker.onRunEnd();
		const state = await h.read();
		expect(h.history.length).toBe(2);
		expect(h.history[0]).toContain("Now: G");
		expect(state.writer).toMatchObject({ state: "idle", lastError: null });
		expect(col(state, "goal")).toMatchObject({ text: "G", status: "fresh" });
		expect(col(state, "inProgress").text).toBe("after");
	});

	test("a failed update retries by itself, waiting longer each time, until the retries run out", async () => {
		const h = await started();
		h.config.writerRetries = 2;
		const fail = () => h.replies.push(new Error("503 busy"));
		fail();
		const before = h.prompts.length;
		await h.tracker.onRunEnd();
		let state = await h.read();
		// omp already retried within the request: the update does not try again within seconds.
		expect(h.prompts.length).toBe(before + 1);
		const first = Date.parse(state.writer.retryAt ?? "");
		expect(state.writer).toMatchObject({ state: "failed", retries: 1 });
		expect(first - Date.parse(state.writer.lastRunAt ?? "")).toBe(5 * 60_000);

		const sent = h.prompts.length;
		await h.tracker.heartbeat();
		await h.read();
		expect(h.prompts.length).toBe(sent);

		fail();
		clock = first;
		await h.tracker.heartbeat();
		state = await h.read();
		expect(state.writer.retries).toBe(2);
		expect(Date.parse(state.writer.retryAt ?? "") - Date.parse(state.writer.lastRunAt ?? "")).toBe(10 * 60_000);

		fail();
		clock = Date.parse(state.writer.retryAt ?? "");
		await h.tracker.heartbeat();
		state = await h.read();
		expect(state.writer).toMatchObject({ state: "failed", retries: 2, retryAt: null });
		expect(schemaErrors(state)).toEqual([]);

		h.replies.push(OK);
		await h.tracker.onRunEnd();
		state = await h.read();
		expect(state.writer).toMatchObject({ state: "idle", retries: 0, retryAt: null });
	});

	test("a provider-named wait is kept, without retrying within seconds", async () => {
		const h = await started();
		const sent = h.prompts.length;
		h.replies.push(new Error("503 auth_unavailable: quota exceeded retry-after-ms=1500000"));
		await h.tracker.onRunEnd();
		let state = await h.read();
		expect(h.prompts.length).toBe(sent + 1);
		const retryAt = state.writer.retryAt ?? "";
		expect(Date.parse(retryAt) - Date.parse(state.writer.lastRunAt ?? "")).toBe(1_500_000);

		// A turn ending within the wait sends nothing and spends no retry; the retry covers it.
		h.branch.push(user("a"), assistant("b"));
		await h.tracker.onRunEnd();
		state = await h.read();
		expect(h.prompts.length).toBe(sent + 1);
		expect(state.writer).toMatchObject({ state: "failed", retries: 1, retryAt });
		h.replies.push(OK);
		clock = Date.parse(retryAt);
		await h.tracker.heartbeat();
		state = await h.read();
		expect(h.prompts.length).toBe(sent + 2);
		expect(state.writer).toMatchObject({ state: "idle", retries: 0, retryAt: null, coveredTurn: state.turn });
	});

	test("another writer model ends a wait", async () => {
		const h = await started();
		h.replies.push(new Error("503 auth_unavailable: quota exceeded retry-after-ms=1500000"));
		await h.tracker.onRunEnd();
		await h.read();
		const sent = h.prompts.length;
		await h.tracker.setModel("@other");
		h.replies.push(OK);
		await h.tracker.heartbeat();
		const state = await h.read();
		expect(h.prompts.length).toBe(sent + 1);
		expect(state.writer).toMatchObject({ state: "idle", model: "@other", retries: 0 });
	});
});

describe("board requests and exit", () => {
	test("untrack from the board clears tracking data but keeps the session listed; track turns it back on", async () => {
		const h = harness(repo());
		await h.tracker.start();
		await h.tracker.enable(null);
		await h.tracker.onInput("remember this");
		await h.read();
		fs.mkdirSync(h.paths.writers, { recursive: true });
		fs.writeFileSync(writerFile(h.paths, ID), "{}\n");
		await request(h.paths, "untrack");
		expect(await h.tracker.applyControl()).toBe(true);
		let state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state).toMatchObject({ tracking: false, columns: [], messages: { items: [] }, preset: null });
		expect(fs.existsSync(writerFile(h.paths, ID))).toBe(false);
		expect(h.persisted.at(-1)?.enabled).toBe(false);

		await request(h.paths, "track");
		await h.tracker.heartbeat();
		state = await h.read();
		expect(state.tracking).toBe(true);
		expect(state.columns.length).toBeGreaterThan(0);
	});

	test("a request left while the session was closed applies when it starts", async () => {
		const dir = repo();
		const restored: Persisted = { enabled: true, modelOverride: null, baseline: { repo: dir, head: null, snapshot: null, untracked: [] } };
		const h = harness(dir, restored);
		await request(h.paths, "untrack");
		await h.tracker.start();
		expect((await h.read()).tracking).toBe(false);
		expect(h.persisted.at(-1)?.enabled).toBe(false);
	});

	test("a baseline naming no repository, or another one, is taken again in the session's repository", async () => {
		const dir = repo();
		const top = git(dir, "rev-parse", "--show-toplevel").trim();
		for (const stale of [null, repo()]) {
			const restored: Persisted = { enabled: true, modelOverride: null, baseline: { repo: stale, head: null, snapshot: null, untracked: [] } };
			const h = harness(dir, restored);
			await h.tracker.start();
			await h.read();
			expect(h.persisted.at(-1)?.baseline.repo).toBe(top);
			git(dir, "commit", "-q", "--allow-empty", "-m", `after ${stale ?? "none"}`);
			await h.tracker.onRunEnd();
			const done = col(await h.read(), "done");
			// Work since the baseline was taken again: not the commit that was there before.
			expect(done).toMatchObject({ status: "fresh", error: null });
			expect(done.items?.map(i => i.text)).toEqual([`after ${stale ?? "none"}`]);
		}
	});

	test("outside a git repository the columns that read git are left out, until the folder becomes one", async () => {
		const dir = tempDir("sb-plain");
		const h = harness(dir);
		await h.tracker.start();
		await h.tracker.enable(null);
		let state = await h.read();
		expect(state.columns.map(c => c.id)).toEqual(["goal", "decided", "inProgress", "waitingOnMe", "next"]);
		expect(schemaErrors(state)).toEqual([]);
		// A heartbeat does not lay the columns out again (that would re-read them, a later `updatedAt`).
		await h.tracker.heartbeat();
		expect((await h.read()).columns).toEqual(state.columns);

		git(dir, "init", "-q", "-b", "main");
		await h.tracker.onRunEnd();
		state = await h.read();
		expect(col(state, "done")).toMatchObject({ status: "fresh", error: null });
		git(dir, "commit", "-q", "--allow-empty", "-m", "later");
		await h.tracker.onRunEnd();
		expect(col(await h.read(), "done").items?.map(i => i.text)).toEqual(["later"]);
	});

	test("on exit a tracked session stays as exited only when the board keeps exited sessions", async () => {
		const kept = harness(repo());
		await kept.tracker.start();
		await kept.tracker.enable(null);
		await kept.read();
		await kept.tracker.shutdown();
		const state = (await readState(kept.paths, ID)) as SessionState;
		expect(state).toMatchObject({ live: false, tracking: true, resume: { argv: ["omp", "--resume", ID] } });
		expect(state.endedAt).not.toBeNull();
		expect(schemaErrors(state)).toEqual([]);

		const dropped = harness(repo());
		dropped.config.keepExited = false;
		await dropped.tracker.start();
		await dropped.tracker.enable(null);
		await dropped.read();
		await dropped.tracker.shutdown();
		expect(fs.existsSync(sessionFile(dropped.paths, ID))).toBe(false);
	});

	test("on exit a session omp cannot reopen leaves nothing behind", async () => {
		const cases: [string, string | null][] = [
			// `/delete` removed the file before the switch; a session without a reply was never written.
			["deleted or never written", `${tempDir("sb-omp")}/gone.jsonl`],
			["in memory", null],
		];
		for (const [, file] of cases) {
			const h = harness(repo(), null, file);
			await h.tracker.start();
			h.replies.push('{"goal":"g","inProgress":"idle","waitingOnMe":"none","next":"n"}');
			await h.tracker.enable(null);
			await h.tracker.onRunEnd();
			await h.read();
			// The writer's conversation, as the real runner leaves it.
			fs.mkdirSync(h.paths.writers, { recursive: true });
			fs.writeFileSync(writerFile(h.paths, ID), "{}\n");
			await h.tracker.shutdown();
			expect(fs.existsSync(sessionFile(h.paths, ID))).toBe(false);
			expect(fs.existsSync(writerFile(h.paths, ID))).toBe(false);
		}
	});

	test("a session file omp moved is followed, and kept on exit", async () => {
		// The file at start is gone because omp moved it; the new one exists.
		const h = harness(repo(), null, `${tempDir("sb-omp")}/before-move.jsonl`);
		await h.tracker.start();
		await h.tracker.enable(null);
		h.ompFile = ompSessionFile();
		await h.tracker.heartbeat();
		expect((await h.read()).sessionFile).toBe(h.ompFile);
		await h.tracker.shutdown();
		expect((await readState(h.paths, ID))?.live).toBe(false);
	});

	test("after omp switched to another session the last path seen decides", async () => {
		const h = harness(repo());
		await h.tracker.start();
		await h.tracker.enable(null);
		const seen = (await h.read()).sessionFile;
		// `/delete`: omp removed the file, then switched; the getter no longer speaks for this session.
		if (seen) fs.rmSync(seen);
		h.ompFile = undefined;
		await h.tracker.shutdown();
		expect(fs.existsSync(sessionFile(h.paths, ID))).toBe(false);
	});
});

test("readers never observe a partially written state file", async () => {
	const h = harness(tempDir("sb-atomic"));
	await h.tracker.start();
	const file = sessionFile(h.paths, ID);
	const big = { ...await h.read(), title: "y".repeat(2_000_000) };
	await writeState(h.paths, big);
	let reads = 0;
	let writing = true;
	const writer = (async () => {
		try {
			for (let i = 1; i <= 20; i++) await writeState(h.paths, { ...big, turn: i });
		} finally {
			writing = false;
		}
	})();
	try {
		while (writing) {
			JSON.parse(fs.readFileSync(file, "utf8")); // throws on a torn file
			reads++;
			await Bun.sleep(0); // yield to the I/O loop
		}
	} finally {
		await writer;
	}
	expect(reads).toBeGreaterThan(0);
	expect((await h.read()).turn).toBe(20);
}, 15_000);

// Hold a real Windows handle without FILE_SHARE_DELETE in another process.
async function withReader(file: string, run: (release: () => void) => Promise<void>) {
	const child = Bun.spawn(["pwsh.exe", "-NoProfile", "-NonInteractive", "-Command", `
		$ErrorActionPreference = 'Stop'
		$f = [IO.File]::Open($env:SB_READ_PATH, 'Open', 'Read', 'ReadWrite')
		try { [Console]::WriteLine('ready'); [Console]::In.ReadLine() | Out-Null } finally { $f.Dispose() }
	`], { env: { ...process.env, SB_READ_PATH: file }, stdin: "pipe", stdout: "pipe", windowsHide: true });
	let released = false;
	const release = () => {
		if (!released) child.stdin.end();
		released = true;
	};
	try {
		const reader = child.stdout.getReader();
		const { value } = await reader.read();
		reader.releaseLock();
		expect(new TextDecoder().decode(value).trim()).toBe("ready");
		await run(release);
	} finally {
		release();
		await child.exited;
	}
}

test.if(process.platform === "win32")("a persistent lock preserves the previous state and leaves no temporary files", async () => {
	const h = harness(tempDir("sb-lock"));
	await h.tracker.start();
	const prior = await h.read();
	await withReader(sessionFile(h.paths, ID), async () => {
		await expect(writeState(h.paths, { ...prior, title: "blocked" })).rejects.toThrow(/EPERM|EBUSY/);
		expect(await h.read()).toEqual(prior);
		expect(fs.readdirSync(h.paths.sessions).filter(name => name.endsWith(".tmp"))).toEqual([]);
	});
}, 10_000);

test.if(process.platform === "win32")("queued snapshots stay ordered across a temporary lock", async () => {
	const errors: string[] = [];
	const h = harness(tempDir("sb-order"), null, ompSessionFile(), { log: line => errors.push(line) });
	await h.tracker.start();
	await withReader(sessionFile(h.paths, ID), async release => {
		h.tracker.setTitle("first");
		const first = h.tracker.heartbeat();
		// A real lock in another process outlives the first rename attempts;
		// fake timers cannot advance filesystem operations or the reader.
		const until = Date.now() + 2000;
		while (!fs.readdirSync(h.paths.sessions).some(n => n.startsWith(`.${ID}.json.`) && n.endsWith(".tmp"))) {
			if (Date.now() >= until) throw new Error("no pending replacement");
			await Bun.sleep(2);
		}
		h.tracker.setTitle("second");
		const second = h.tracker.heartbeat();
		await Bun.sleep(30); // keep the handle across the first rename attempts
		expect((await readState(h.paths, ID))?.title).toBe("demo");
		release();
		await Promise.all([first, second]);
		expect(errors).toEqual([]);
		expect((await h.read()).title).toBe("second");
	});
}, 10_000);
