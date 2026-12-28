import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import type { CommandResult, CommandRunner } from "../src/command";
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
type Reply = string | Error | Promise<string> | (() => Promise<string>);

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
const EMPTY = '{"$tasks":[],"goal":null,"inProgress":null,"waitingOnMe":null,"next":null}';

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
	options: Pick<TrackerDeps, "git" | "command"> & Partial<Pick<TrackerDeps, "log">> & { paths?: BoardPaths } = {},
): Harness {
	const paths = options.paths ?? boardPaths(tempDir("sb-board"));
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
						const next = h.replies.shift();
						const reply = (await (typeof next === "function" ? next() : next)) ?? EMPTY;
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
			git: options.git,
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

async function request(paths: BoardPaths, action: "track" | "track-actions" | "untrack" | "retry", mode?: string): Promise<void> {
	await writeJsonAtomic(controlFile(paths, ID), { schema: "omp-session-board/control@1", action, mode, at: "2026-11-17T00:00:00.000Z" });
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
		await h.tracker.onWait("ask:1", "Pick A or B?");
		state = await h.read();
		expect(state.activity).toMatchObject({ state: "waiting", question: "Pick A or B?" });
		await h.tracker.onWait("ask:1", null);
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
		await first.tracker.onWait("ask:1", "A or B?");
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
			JSON.stringify({ $tasks: [], goal: { kind: "decide", text: "g" }, inProgress: "idle", waitingOnMe: { kind: "act", text: "Run `make deploy`." }, next: "n" }),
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

		h.replies.push(JSON.stringify({ $tasks: [], waitingOnMe: { kind: "none", text: "none" } }));
		await h.tracker.onRunEnd();
		expect(col(await h.read(), "waitingOnMe")).toMatchObject({ text: "none", attentionKind: "none" });
	});

	test("raw columns hold the user's words and git work; prompt columns follow each run", async () => {
		const dir = repo();
		const h = harness(dir);
		await h.tracker.start();
		h.replies.push('{"$tasks":[],"goal":"Build the board","inProgress":"idle","waitingOnMe":"none","next":"wait"}');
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
		h.replies.push('{"$tasks":[],"goal":null,"inProgress":"committing","waitingOnMe":"none","next":"open PR"}');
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
		h.replies.push('{"$tasks":[],"goal":"G","inProgress":"I","waitingOnMe":"none","next":"N"}');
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
		h.replies.push('{"$tasks":[],"goal":null,"inProgress":"back","waitingOnMe":null,"next":null}');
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
		h.replies.push('{"$tasks":[],"goal":null,"risks":"none yet"}');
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

describe("task analysis", () => {
	const noRepo = async () => ({ code: 1, stdout: "", stderr: "not a repository" });
	const build = {
		id: "build", title: "Release", goal: "Build, test and deploy", status: "continue", owner: "agent",
		next: "Test", delivered: ["Build"], remaining: ["Test", "Deploy"], evidence: "Build committed",
	};
	const approval = {
		id: "approval", title: "Region", goal: "Select a region", status: "decide", owner: "me",
		next: "Pick a region", delivered: [], remaining: ["Pick a region"], evidence: "Which region?",
	};

	test("actions-only waits for a transcript and keeps each scope decision on the selected branch", async () => {
		const h = harness(tempDir("sb-empty-actions"));
		h.config.autoTrack = true;
		h.config.trackingMode = "actions";
		h.branch.push({ type: "custom", id: "settings" });
		await h.tracker.start();
		expect((await h.read()).tasks).toBeUndefined();
		expect(h.prompts).toEqual([]);
		h.branch.push(assistant("Build committed"));
		h.replies.push(JSON.stringify({ $tasks: [build] }));
		await h.tracker.onRunEnd();
		expect((await h.read()).tasks?.items).toMatchObject([build]);
		h.persisted.length = 0;
		await h.tracker.resetContext(true);
		expect(h.persisted.at(-1)).toMatchObject({ enabled: true, trackingMode: "actions" });
		await h.tracker.disable();
		h.persisted.length = 0;
		await h.tracker.resetContext(true);
		expect(h.persisted.at(-1)?.enabled).toBe(false);
	});

	test("basic stays private; manual actions reads the first tail but never runs columns or records messages", async () => {
		const h = harness(tempDir("sb-actions"), null, ompSessionFile(), {
			git: async () => { throw new Error("unexpected git access"); },
		});
		h.config.trackingMode = "basic";
		h.config.autoTrack = true;
		h.config.activePreset = "review";
		h.branch.push(user("Build, test and deploy"), assistant("Build committed"));
		await h.tracker.start();
		await request(h.paths, "track", "typo");
		await h.tracker.heartbeat();
		expect(await h.read()).toMatchObject({ tracking: false, trackingMode: "basic", writer: { state: "disabled" } });
		expect(h.prompts).toEqual([]);
		h.replies.push(JSON.stringify({ $tasks: [build] }));
		await request(h.paths, "track-actions");
		await Promise.all([h.tracker.applyControl(), h.tracker.heartbeat()]);
		const state = await h.read();
		expect(schemaErrors(state)).toEqual([]);
		expect(state).toMatchObject({
			trackingMode: "actions", tracking: true, preset: null, columns: [], messages: { items: [] },
			writer: { coveredTurn: 0, lastDelta: { fromEntry: null, entries: 2 } },
			tasks: { version: 1, items: [build] },
		});
		expect(h.prompts).toHaveLength(1);
		expect(h.prompts[0]).toContain("Build, test and deploy");
		expect(h.prompts[0]).not.toContain("## Columns");
		expect(h.persisted.at(-1)?.trackingMode).toBe("actions");
		h.config.trackingMode = "full";
		await h.tracker.onInput("Don't store me as raw input");
		await h.tracker.heartbeat();
		await h.tracker.onRunEnd();
		await h.read();
		expect(h.prompts).toHaveLength(1);
		h.branch.push(assistant("Waiting for CI"));
		await h.tracker.onRunEnd();
		expect((await h.read()).messages.items).toEqual([]);
		expect(h.commands).toEqual([]);
		expect(h.prompts).toHaveLength(2);
		expect(h.prompts[1]).not.toContain("Don't store me as raw input");
		await request(h.paths, "untrack");
		await h.tracker.applyControl();
		const cleared = await h.read();
		expect(cleared).toMatchObject({ trackingMode: "basic", tracking: false, writer: { state: "disabled", lastDelta: null } });
		expect(cleared.tasks).toBeUndefined();
		expect(fs.existsSync(writerFile(h.paths, ID))).toBe(false);
	});

	test("one writer serves custom columns and independent tasks; omission, repeated results and resolution preserve unrelated items", async () => {
		const h = harness(tempDir("sb-custom"), null, ompSessionFile(), { git: noRepo });
		h.config.presets[0]!.columns = [{ ...h.config.presets[0]!.columns[0]!, id: "tasks" }];
		h.branch.push(user("Build, test and deploy"), assistant("Build committed. Which region?"));
		h.replies.push(JSON.stringify({ tasks: "Custom column text", $tasks: [build, approval] }));
		await h.tracker.start();
		await h.tracker.enable(null, "full");
		const first = await h.read();
		expect(first.trackingMode).toBe("full");
		expect(col(first, "tasks").text).toBe("Custom column text");
		expect(first.tasks?.items).toMatchObject([build, approval]);
		expect(h.prompts).toHaveLength(1);
		h.config.presets[0]!.columns = [];
		await h.tracker.heartbeat();
		await h.read();
		expect(h.prompts).toHaveLength(1);
		h.branch.push(user("What time is it?"), assistant("Noon"));
		h.replies.push(JSON.stringify({ $tasks: [build] }));
		await h.tracker.onRunEnd();
		const repeated = await h.read();
		expect(repeated.tasks?.items).toEqual(first.tasks!.items);
		expect(repeated.tasks?.updatedAt).not.toBe(first.tasks!.updatedAt);
		const selected = { ...approval, status: "completed", owner: "none", next: "", remaining: [], delivered: ["EU"], evidence: "Use EU" };
		h.branch.push(user("Use EU"));
		h.replies.push(JSON.stringify({ $tasks: [selected] }));
		await h.tracker.onRunEnd();
		const done = await h.read();
		expect(done.tasks?.items[0]).toEqual(first.tasks!.items[0]);
		expect(done.tasks?.items[1]).toMatchObject({ ...selected, updatedAt: done.tasks?.updatedAt });
		expect(done.tasks?.items[1]?.updatedAt).not.toBe(first.tasks!.items[1]!.updatedAt);
		expect(h.prompts).toHaveLength(3);
		expect(h.prompts[2]).toContain("USER: Use EU");
		expect(h.prompts[2]).not.toContain("What time is it?");
		expect(schemaErrors(done)).toEqual([]);
	});

	test("an interruption before append preserves the same branch's tasks, columns and Writer history", async () => {
		const h = harness(tempDir("sb-before-append"), null, ompSessionFile(), { git: noRepo });
		await h.tracker.start();
		await h.tracker.enable(null);
		await h.read();
		await h.tracker.onInput("Build it");
		h.branch.push(user("Build it"), assistant("Build committed"));
		h.replies.push(JSON.stringify({ goal: "Release", $tasks: [build] }));
		await h.tracker.onRunEnd();
		const first = await h.read();
		await h.tracker.onInput("Never appended");
		await h.tracker.onRunStart();
		await h.tracker.onRunInterrupted();
		await h.tracker.shutdown();

		const resumed = harness(first.cwd, h.persisted.at(-1), first.sessionFile, { git: noRepo, paths: h.paths });
		resumed.branch.push(...h.branch);
		await resumed.tracker.start();
		const restored = await resumed.read();
		expect(restored.messages).toEqual(first.messages);
		expect(col(restored, "decided").items).toEqual(col(first, "decided").items);
		expect(restored.tasks).toEqual(first.tasks);
		expect(restored.tasks?.items).toMatchObject([build]);
		expect(col(restored, "goal")).toMatchObject({ text: "Release", status: "stale" });
		expect(restored.writer.lastDelta).toEqual(first.writer.lastDelta);
		expect(fs.existsSync(writerFile(h.paths, ID))).toBe(true);
		expect(resumed.prompts).toEqual([]);
	});

	test("a refused request replays context but cannot use an old instruction to pause a task", async () => {
		const h = harness(tempDir("sb-replay"));
		h.branch.push(user("Pause deployment"), user("Resume deployment"), assistant("Build committed"));
		h.replies.push(JSON.stringify({ $tasks: [build] }));
		await h.tracker.start();
		await h.tracker.enable(null, "actions");
		const first = await h.read();
		h.branch.push(user("Status?"), assistant("Testing now"));
		const paused = { ...build, status: "paused", owner: "none", evidence: "Pause deployment" };
		const testing = { ...build, status: "active", evidence: "Testing now" };
		h.replies.push(new Error("413 too large"), JSON.stringify({ $tasks: [paused] }), JSON.stringify({ $tasks: [testing] }));
		await h.tracker.onRunEnd();
		const updated = await h.read();
		expect(h.prompts[1]).not.toContain("Pause deployment");
		expect(h.prompts[2]).toContain("USER: Pause deployment");
		expect(h.prompts[3]).toContain("evidence for build");
		expect(updated.tasks?.items).toMatchObject([testing]);
		expect(updated.writer.lastDelta).toMatchObject({ fromEntry: first.writer.lastDelta!.toEntry, toEntry: h.branch.at(-1)!.id, entries: 2 });
	});

	test("a failed analysis preserves tasks, columns, cursor and history until explicit retry succeeds", async () => {
		const h = harness(tempDir("sb-retry"), null, ompSessionFile(), { git: noRepo });
		h.branch.push(assistant("Build committed"));
		h.replies.push(JSON.stringify({ goal: "Build", $tasks: [build] }));
		await h.tracker.start();
		await h.tracker.enable(null);
		const first = await h.read();
		const history = [...h.history];
		h.branch.push(user("Pause deployment"));
		const bogus = JSON.stringify({ goal: "unpublished", $tasks: [{ ...build, status: "paused", owner: "none", evidence: "fake" }] });
		h.replies.push(bogus, bogus, bogus);
		await h.tracker.onRunEnd();
		const failed = await h.read();
		expect(failed.activity.state).toBe("done");
		expect(failed.writer).toMatchObject({ state: "failed", lastDelta: first.writer.lastDelta, coveredTurn: 0 });
		expect(failed.tasks).toEqual(first.tasks);
		expect(col(failed, "goal")).toMatchObject({ status: "failed", text: "Build" });
		expect(h.history).toEqual(history);
		const paused = { ...build, status: "paused", owner: "none", evidence: "Pause deployment" };
		h.replies.push(JSON.stringify({ $tasks: [paused] }));
		await request(h.paths, "retry");
		await h.tracker.applyControl();
		const retried = await h.read();
		expect(retried.writer).toMatchObject({ state: "idle", retryAt: null, coveredTurn: 1 });
		expect(retried.tasks?.items[0]).toMatchObject(paused);
		expect(h.prompts.at(-1)).toContain("USER: Pause deployment");
		await request(h.paths, "retry");
		await h.tracker.applyControl();
		await h.read();
		expect(h.prompts).toHaveLength(5);
	});

	test("an older result rolls back; a failed run and a cancellation do not close or refresh tasks", async () => {
		const h = harness(tempDir("sb-order"));
		h.config.autoTrack = true;
		h.config.trackingMode = "actions";
		h.branch.push(assistant("Build committed"));
		h.replies.push(JSON.stringify({ $tasks: [build] }));
		await h.tracker.start();
		await h.read();
		const pending = Promise.withResolvers<string>();
		const started = Promise.withResolvers<void>();
		h.branch.push(user("Pause deployment"));
		h.replies.push(() => { started.resolve(); return pending.promise; });
		await h.tracker.onRunEnd();
		await started.promise;
		h.branch.push(user("Cancel deployment"));
		const abandoned = { ...build, status: "abandoned", owner: "none", remaining: [], next: "", evidence: "Cancel deployment" };
		h.replies.push(JSON.stringify({ $tasks: [abandoned] }));
		await h.tracker.onRunStart();
		await h.tracker.onRunEnd();
		pending.resolve(JSON.stringify({ $tasks: [{ ...build, status: "paused", owner: "none", evidence: "Pause deployment" }] }));
		const latest = await h.read();
		expect(latest.tasks?.items[0]).toMatchObject(abandoned);
		expect(h.history).toHaveLength(4);
		for (const failed of [true, false]) {
			await h.tracker.onRunStart();
			await h.tracker.onRunInterrupted(failed);
			const state = await h.read();
			expect(state.activity.state).toBe(failed ? "failed" : "idle");
			expect(state.writer.invalidatedThrough).toBe(latest.turn);
			expect(state.tasks).toEqual(latest.tasks);
		}
		expect(h.prompts).toHaveLength(3);
	});

	test("archive and resume keep actions with no extra call; branch rollback and clear cannot revive discarded tasks", async () => {
		const h = harness(tempDir("sb-reopen"));
		h.branch.push(assistant("Build committed"));
		h.replies.push(JSON.stringify({ $tasks: [build] }));
		await h.tracker.start();
		await h.tracker.enable(null, "actions");
		const first = await h.read();
		await h.tracker.shutdown();
		const resumed = harness(first.cwd, h.persisted.at(-1), first.sessionFile, { paths: h.paths });
		resumed.branch.push(...h.branch);
		await resumed.tracker.start();
		expect(await resumed.read()).toMatchObject({ trackingMode: "actions", tasks: first.tasks });
		expect(resumed.prompts).toEqual([]);
		await resumed.tracker.shutdown();
		const moved = harness(first.cwd, resumed.persisted.at(-1), first.sessionFile, { paths: h.paths });
		moved.branch.push({ id: "discarded", type: "branch_summary", summary: "Build committed" }, assistant("Which region?"));
		moved.replies.push(JSON.stringify({ $tasks: [approval] }));
		await moved.tracker.start();
		expect((await moved.read()).tasks?.items).toMatchObject([approval]);
		expect(moved.prompts[0]).not.toContain("Build committed");
		await moved.tracker.resetContext();
		const cleared = await moved.read();
		expect(cleared.tasks).toBeUndefined();
		expect(cleared.trackingMode).toBe("actions");
		expect(fs.existsSync(writerFile(h.paths, ID))).toBe(false);
	});

	test("legacy card waits for the next normal update, then gets a bounded first task analysis", async () => {
		const h = harness(tempDir("sb-legacy"), null, ompSessionFile(), { git: noRepo });
		h.branch.push(assistant("Build committed"));
		await h.tracker.start();
		h.replies.push('{"goal":"Build","waitingOnMe":"none","$tasks":[]}');
		await h.tracker.enable(null);
		const state = await h.read();
		await h.tracker.shutdown();
		delete state.tasks;
		delete state.trackingMode;
		expect(schemaErrors(state)).toEqual([]);
		await writeJsonAtomic(sessionFile(h.paths, ID), state);
		const legacy = h.persisted.at(-1)!;
		delete legacy.trackingMode;
		const resumed = harness(state.cwd, legacy, state.sessionFile, { git: noRepo, paths: h.paths });
		resumed.config.trackingMode = "actions";
		resumed.branch.push(...h.branch);
		await resumed.tracker.start();
		const restored = await resumed.read();
		expect(restored.trackingMode).toBe("full");
		expect(col(restored, "goal").text).toBe("Build");
		expect(resumed.prompts).toEqual([]);
		resumed.replies.push(JSON.stringify({ $tasks: [build] }));
		resumed.branch.push(user("Status?"));
		await resumed.tracker.onRunEnd();
		expect((await resumed.read()).tasks?.items).toMatchObject([build]);
		expect(resumed.prompts).toHaveLength(1);
		expect(resumed.prompts[0]).toContain("ASSISTANT: Build committed");
	});
});

describe("run lifecycle", () => {
	const decision = '{"$tasks":[],"waitingOnMe":{"kind":"decide","text":"Ship?"}}';
	const manual = '{"$tasks":[],"waitingOnMe":{"kind":"act","text":"Deploy."}}';
	const noRepo = async () => ({ code: 1, stdout: "", stderr: "not a git repository" });

	async function started(): Promise<Harness> {
		const h = harness(tempDir("sb-plain"), null, ompSessionFile(), { git: noRepo });
		await h.tracker.start();
		h.replies.push(decision);
		await h.tracker.enable(null);
		expect(col(await h.read(), "waitingOnMe")).toMatchObject({ status: "fresh", attentionKind: "decide" });
		return h;
	}

	test("an interruption invalidates attention through re-layout and restart without advancing the turn", async () => {
		const h = await started();
		await h.tracker.onRunStart();
		expect(col(await h.read(), "waitingOnMe").status).toBe("stale");
		await h.tracker.onWait("ask:1", "Keep going?");
		await h.tracker.onRunInterrupted();
		h.config.presets[0]!.name = "Renamed";
		await h.tracker.heartbeat();
		const state = await h.read();
		expect(state).toMatchObject({ turn: 0, activity: { state: "idle", question: null, message: null } });
		expect(col(state, "waitingOnMe")).toMatchObject({ status: "stale", text: "Ship?" });
		expect(h.prompts).toHaveLength(1);

		await h.tracker.shutdown();
		expect(await readState(h.paths, ID)).toMatchObject({ live: false, tern: { pane: null } });
		const resumed = harness(state.cwd, h.persisted.at(-1), state.sessionFile, { git: noRepo, paths: h.paths });
		await resumed.tracker.start();
		await resumed.tracker.heartbeat();
		expect(col(await resumed.read(), "waitingOnMe").status).toBe("stale");
		expect(resumed.prompts).toEqual([]);
		resumed.replies.push(EMPTY, manual);
		await resumed.tracker.onRunStart();
		await resumed.tracker.onRunEnd();
		expect(col(await resumed.read(), "waitingOnMe")).toMatchObject({ status: "stale", coversTurn: 0 });
		await resumed.tracker.onRunStart();
		await resumed.tracker.onRunEnd();
		expect(col(await resumed.read(), "waitingOnMe")).toMatchObject({ status: "fresh", attentionKind: "act", coversTurn: 2 });
	});

	test("a failed writer can retry after restart without null confirming a cancelled decision", async () => {
		const h = await started();
		await h.tracker.onRunStart();
		await h.tracker.onRunInterrupted();
		h.replies.push(new Error("503 busy"));
		await h.tracker.onRunStart();
		await h.tracker.onRunEnd();
		const failed = await h.read();
		expect(failed).toMatchObject({ turn: 1, activity: { state: "done" }, writer: { state: "failed", coveredTurn: 0 } });
		expect(schemaErrors(failed)).toEqual([]);
		await h.tracker.shutdown();

		const resumed = harness(failed.cwd, h.persisted.at(-1), failed.sessionFile, { git: noRepo, paths: h.paths });
		resumed.replies.push(EMPTY, manual);
		await resumed.tracker.start();
		expect((await resumed.read()).writer.retryAt).toBe(failed.writer.retryAt);
		clock = Date.parse(failed.writer.retryAt!);
		await resumed.tracker.heartbeat();
		const retried = await resumed.read();
		expect(retried.writer).toMatchObject({ state: "idle", coveredTurn: 1, retryAt: null });
		expect(resumed.prompts[0]).not.toContain("Now: Ship?");
		expect(col(retried, "waitingOnMe")).toMatchObject({ status: "stale", text: "Ship?", coversTurn: 0 });
		expect(schemaErrors(retried)).toEqual([]);

		await resumed.tracker.onRunStart();
		await resumed.tracker.onRunEnd();
		expect(col(await resumed.read(), "waitingOnMe")).toMatchObject({ status: "fresh", text: "Deploy.", coversTurn: 2 });
	});

	test("shutdown during the initial writer update does not suspend it on resume", async () => {
		const h = harness(tempDir("sb-plain"), null, ompSessionFile(), { git: noRepo });
		const writing = Promise.withResolvers<void>();
		const pending = Promise.withResolvers<string>();
		await h.tracker.start();
		h.replies.push(() => {
			writing.resolve();
			return pending.promise;
		});
		await h.tracker.enable(null);
		await writing.promise;
		await h.tracker.shutdown();
		pending.resolve(decision);
		const exited = await h.read();
		expect(exited).toMatchObject({ live: false, turn: 0, activity: { state: "idle" }, writer: { state: "idle" } });
		expect(col(exited, "waitingOnMe").status).toBe("pending");
		expect(schemaErrors(exited)).toEqual([]);

		const resumed = harness(exited.cwd, h.persisted.at(-1), exited.sessionFile, { git: noRepo, paths: h.paths });
		resumed.replies.push(manual);
		await resumed.tracker.start();
		const ready = await resumed.read();
		expect(col(ready, "waitingOnMe")).toMatchObject({ status: "fresh", text: "Deploy.", coversTurn: 0 });
		expect(schemaErrors(ready)).toEqual([]);
	});

	test("a tree move retains only recorded inputs on the selected branch, even with repeated text", async () => {
		const h = harness(tempDir("sb-plain"), null, ompSessionFile(), { git: noRepo });
		h.branch.push(user("Before tracking"), user("Repeat"));
		await h.tracker.start();
		h.replies.push(decision);
		await h.tracker.enable(null);
		await h.read();
		await h.tracker.onInput("  Repeat  ");
		await h.tracker.onRunStart();
		h.branch.push(user("Repeat"), assistant("Kept reply"));
		await h.tracker.onRunEnd();
		const kept = await h.read();
		const fork = h.branch.length;

		await h.tracker.onInput("Repeat");
		await h.tracker.onInput("Abandoned");
		await h.tracker.onRunStart();
		h.branch.push(user("Repeat"), user("Abandoned"), assistant("Old branch"));
		h.replies.push(manual);
		await h.tracker.onRunEnd();
		expect(col(await h.read(), "waitingOnMe").text).toBe("Deploy.");

		h.branch.splice(fork, h.branch.length - fork, user("Repeat"), user("Unrecorded"), assistant("Other branch"));
		await h.tracker.resetContext(true);
		const moved = await h.read();
		expect(moved.messages.items).toEqual(kept.messages.items);
		expect(col(moved, "decided").items).toEqual([{ text: "Repeat", detail: null, icon: "user", at: kept.messages.items[0]!.at }]);
		expect(moved.writer).toMatchObject({ state: "idle", lastDelta: null, retryAt: null });
		expect(col(moved, "waitingOnMe")).toMatchObject({ status: "pending", text: null });
		expect(fs.existsSync(writerFile(h.paths, ID))).toBe(false);
		expect(schemaErrors(moved)).toEqual([]);

		await h.tracker.onRunStart();
		h.branch.push(assistant("New answer"));
		await h.tracker.onRunEnd();
		await h.read();
		expect(h.prompts.at(-1)).toContain("## Human messages since last update (verbatim)\n- Repeat\n\n## Git");
		expect(h.prompts.at(-1)).not.toContain("Abandoned");
		expect(h.prompts.at(-1)).not.toContain("Deploy.");
		await h.tracker.resetContext();
		const cleared = await h.read();
		expect(cleared.messages).toEqual({ items: [], dropped: 0 });
		expect(schemaErrors(cleared)).toEqual([]);
	});

	test("an interrupted submission without an entry cannot bind to a pre-tracking duplicate on resume", async () => {
		const h = harness(tempDir("sb-unlinked"), null, ompSessionFile(), { git: noRepo });
		h.branch.push(user("Repeat"), assistant("Shared answer"));
		await h.tracker.start();
		await h.tracker.enable(null);
		const first = await h.read();
		await h.tracker.onInput("Repeat");
		await h.tracker.onRunStart();
		await h.tracker.onRunInterrupted();
		await h.tracker.shutdown();
		const resumed = harness(first.cwd, h.persisted.at(-1), first.sessionFile, { git: noRepo, paths: h.paths });
		resumed.branch.push(...h.branch, assistant("Selected answer"));
		await resumed.tracker.start();
		const moved = await resumed.read();
		expect(moved.messages.items).toEqual([]);
		expect(col(moved, "decided").items).toEqual([]);
		expect(resumed.prompts).toEqual([]);
	});

	for (const outcome of ["aborted", "failed", "writer failed"] as const) {
		test(`resume drops linked inputs after a shared cursor when a run ${outcome}`, async () => {
			const h = await started();
			await h.tracker.onInput("Kept");
			h.branch.push(user("Kept"), assistant("Shared answer"));
			await h.tracker.onRunEnd();
			const shared = await h.read();
			const fork = h.branch.length;
			await h.tracker.onInput("Discarded");
			await h.tracker.onRunStart();
			h.branch.push(user("Discarded"));
			if (outcome === "writer failed") {
				h.branch.push(assistant("Other answer"));
				h.replies.push(new Error("503 busy"));
				await h.tracker.onRunEnd();
			} else {
				await h.tracker.onRunInterrupted(outcome === "failed");
			}
			const old = await h.read();
			expect(old.messages.items.at(-1)!.entryId).toBe(h.branch[fork]!.id);
			expect(old.writer.lastDelta).toEqual(shared.writer.lastDelta);
			await h.tracker.shutdown();

			const resumed = harness(old.cwd, h.persisted.at(-1), old.sessionFile, { git: noRepo, paths: h.paths });
			resumed.branch.push(...h.branch.slice(0, fork), assistant("Selected answer"));
			const columns = resumed.config.presets[0]!.columns;
			columns.push({ ...columns[0]!, method: "command", id: "echo", command: "cat", source: "user_messages" });
			columns[0]!.source = "user_messages";
			await resumed.tracker.start();
			const moved = await resumed.read();
			expect(moved.messages).toEqual(shared.messages);
			expect(col(moved, "decided").items).toEqual(col(shared, "decided").items);
			if (outcome !== "writer failed") expect(resumed.prompts).toEqual([]);
			await resumed.tracker.onRunStart();
			resumed.branch.push(assistant("New reply"));
			await resumed.tracker.onRunEnd();
			await resumed.read();
			expect(resumed.commands.at(-1)?.stdin).toBe("Kept");
			expect(resumed.commands.every(c => !c.stdin.includes("Discarded"))).toBe(true);
			expect(resumed.prompts.at(-1)).toContain("Kept");
			expect(resumed.prompts.join("\n")).not.toContain("Discarded");
		});
	}

	test("resuming an omitted or invalidated attention column costs nothing; a new prompt still runs", async () => {
		for (const kind of ["first omission", "later omission", "interrupted"]) {
			const h = harness(tempDir("sb-plain"), null, ompSessionFile(), { git: noRepo });
			h.replies.push(kind === "first omission" ? '{"$tasks":[]}' : decision);
			await h.tracker.start();
			await h.tracker.enable(null);
			await h.read();
			if (kind !== "first omission") {
				if (kind === "interrupted") await h.tracker.onRunInterrupted();
				h.replies.push(kind === "interrupted" ? EMPTY : '{"$tasks":[]}');
				await h.tracker.onRunStart();
				await h.tracker.onRunEnd();
			}
			const before = await h.read();
			await h.tracker.shutdown();
			const resumed = harness(before.cwd, h.persisted.at(-1), before.sessionFile, { git: noRepo, paths: h.paths });
			await resumed.tracker.start();
			const restored = await resumed.read();
			expect(resumed.prompts).toEqual([]);
			expect(col(restored, "waitingOnMe")).toMatchObject({ status: "stale", updatedAt: col(before, "waitingOnMe").updatedAt });
			resumed.config.presets[0]!.columns.push({ ...resumed.config.presets[0]!.columns[0]!, id: "added" });
			resumed.replies.push('{"$tasks":[],"added":"New result"}');
			await resumed.tracker.heartbeat();
			expect(col(await resumed.read(), "added").text).toBe("New result");
			expect(resumed.prompts).toHaveLength(1);
		}
	});

	test("same-turn reanalysis cannot silently reconfirm an omitted decision on resume", async () => {
		const h = await started();
		const initial = await h.read();
		expect(col(initial, "waitingOnMe").status).toBe("fresh");
		h.config.presets[0]!.columns.push({ ...h.config.presets[0]!.columns[0]!, id: "added" });
		h.replies.push('{"$tasks":[],"added":"New result"}');
		await h.tracker.heartbeat();
		const reanalyzed = await h.read();
		expect(reanalyzed.turn).toBe(initial.turn);
		expect(col(reanalyzed, "added").text).toBe("New result");
		expect(col(reanalyzed, "waitingOnMe").status).toBe("stale");
		const attention = h.config.presets[0]!.columns.find(c => c.id === "waitingOnMe")!;
		attention.attention = false;
		await h.tracker.heartbeat();
		expect(col(await h.read(), "waitingOnMe").attention).toBe(false);
		attention.attention = true;
		await h.tracker.heartbeat();
		expect(col(await h.read(), "waitingOnMe")).toMatchObject({ attention: true, status: "stale" });
		await h.tracker.shutdown();
		const resumed = harness(initial.cwd, h.persisted.at(-1), initial.sessionFile, { git: noRepo, paths: h.paths });
		resumed.config.presets = h.config.presets;
		await resumed.tracker.start();
		expect(col(await resumed.read(), "waitingOnMe").status).toBe("stale");
		expect(resumed.prompts).toEqual([]);
	});

	test("a missing attention key never confirms the previous decision", async () => {
		const h = await started();
		h.replies.push('{"$tasks":[],"goal":"review"}');
		await h.tracker.onRunStart();
		await h.tracker.onRunEnd();
		const state = await h.read();
		expect(state.writer).toMatchObject({ state: "idle", coveredTurn: 1 });
		expect(col(state, "waitingOnMe")).toMatchObject({ status: "stale", coversTurn: 0, text: "Ship?" });
	});

	test("a writer still in flight cannot settle a later cancelled run or leave a retry behind", async () => {
		const h = await started();
		const pending = Promise.withResolvers<string>();
		const writing = Promise.withResolvers<void>();
		h.replies.push(() => {
			writing.resolve();
			return pending.promise;
		});
		const history = [...h.history];
		await h.tracker.onRunStart();
		await h.tracker.onRunEnd();
		await writing.promise;
		expect(col(h.tracker.state!, "waitingOnMe").status).toBe("stale");
		await h.tracker.onRunStart();
		await h.tracker.onRunInterrupted();
		pending.resolve(manual);
		const state = await h.read();
		expect(state).toMatchObject({ turn: 1, activity: { state: "idle" }, writer: { state: "idle", coveredTurn: 0, retryAt: null } });
		expect(col(state, "waitingOnMe")).toMatchObject({ status: "stale", text: "Ship?" });
		expect(h.history).toEqual(history);
		expect(schemaErrors(state)).toEqual([]);
	});

	test("retries wait through open runs and a clear drops their context, not the tracking choice", async () => {
		const h = await started();
		h.replies.push(new Error("503 unavailable"));
		await h.tracker.onInput("old input");
		await h.tracker.onRunStart();
		await h.tracker.onRunEnd();
		const failed = await h.read();
		expect(col(failed, "waitingOnMe").status).toBe("failed");
		clock = Date.parse(failed.writer.retryAt!);
		await h.tracker.onRunStart();
		await h.tracker.onWait("approval:1", "Approve?");
		await h.tracker.heartbeat();
		await h.tracker.resetContext();
		await h.tracker.heartbeat();
		const cleared = await h.read();
		expect(cleared).toMatchObject({
			tracking: true, activity: { state: "idle", question: null, message: null },
			messages: { items: [] }, writer: { state: "idle", retryAt: null, lastDelta: null },
		});
		expect(col(cleared, "waitingOnMe")).toMatchObject({ status: "pending", text: null, attentionKind: null });
		expect(h.prompts).toHaveLength(2);
		expect(fs.existsSync(writerFile(h.paths, ID))).toBe(false);
		await h.tracker.onRunStart();
		h.replies.push(manual);
		await h.tracker.onRunEnd();
		expect(col(await h.read(), "waitingOnMe")).toMatchObject({ status: "fresh", text: "Deploy." });
		expect(h.prompts.at(-1)).not.toContain("old input");
		expect(h.prompts.at(-1)).not.toContain("Ship?");
	});

	test("a late command cannot replace a newer turn's attention or publish after shutdown", async () => {
		const first = Promise.withResolvers<CommandResult>();
		const last = Promise.withResolvers<CommandResult>();
		const replies = [first.promise, Promise.resolve({ ok: true, text: "new", error: null }), last.promise];
		const h = harness(tempDir("sb-plain"), null, ompSessionFile(), { git: noRepo, command: () => replies.shift()! });
		const preset = h.config.presets[0]!;
		preset.columns = [{ ...preset.columns[0]!, method: "command", command: "read-status", attention: true }];
		await h.tracker.start();
		await h.tracker.enable(null);
		await h.tracker.onRunStart();
		await h.tracker.onRunEnd();
		first.resolve({ ok: true, text: "old", error: null });
		expect((await h.read()).columns[0]).toMatchObject({ status: "fresh", coversTurn: 1, text: "new" });
		await h.tracker.onRunStart();
		await h.tracker.onRunEnd();
		await h.tracker.shutdown();
		last.resolve({ ok: true, text: "late", error: null });
		const state = await h.read();
		expect(state).toMatchObject({ live: false, tern: { pane: null } });
		expect(state.columns[0]).toMatchObject({ status: "stale", coversTurn: 1, text: "new" });
	});
});

describe("writer failures", () => {
	const OK = '{"$tasks":[],"goal":"G","inProgress":"I","waitingOnMe":"none","next":"N"}';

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
		h.replies.push(new Error("400 Invalid request (type=bad_response_status_code)"), '{"$tasks":[],"inProgress":"after"}');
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

	test("a requested retry during a run waits for its result rather than the old timer", async () => {
		const h = await started();
		h.replies.push(new Error("503 busy"));
		await h.tracker.onRunEnd();
		const failed = await h.read();
		const sent = h.prompts.length;
		await h.tracker.onRunStart();
		await request(h.paths, "retry");
		await h.tracker.applyControl();
		expect((await h.read()).writer.retryAt).not.toBe(failed.writer.retryAt);
		expect(h.prompts.length).toBe(sent);
		h.branch.push(assistant("New result"));
		await h.tracker.onRunEnd();
		expect((await h.read()).writer.state).toBe("idle");
		expect(h.prompts.at(-1)).toContain("New result");
	});

	test("changing model while closed gives a failed session a new retry budget", async () => {
		const h = await started();
		h.config.writerRetries = 0;
		h.replies.push(new Error("503 busy"));
		await h.tracker.onRunEnd();
		const failed = await h.read();
		expect(failed.writer).toMatchObject({ state: "failed", retryAt: null });
		await h.tracker.shutdown();
		const resumed = harness(failed.cwd, h.persisted.at(-1), failed.sessionFile, { paths: h.paths });
		resumed.config.writerModel = "@other";
		await resumed.tracker.start();
		expect((await resumed.read()).writer).toMatchObject({ state: "idle", model: "@other", retries: 0 });
		expect(resumed.models).toEqual(["@other"]);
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

	test("an actions-only request left while closed never runs the default full preset", async () => {
		const h = harness(tempDir("sb-closed-actions"));
		h.branch.push(user("Review the build"));
		await request(h.paths, "track-actions");
		await h.tracker.start();
		expect(await h.read()).toMatchObject({ tracking: true, trackingMode: "actions", preset: null, columns: [] });
		expect(h.prompts[0]).not.toContain("## Columns");
		expect(h.commands).toEqual([]);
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
			h.replies.push('{"$tasks":[],"goal":"g","inProgress":"idle","waitingOnMe":"none","next":"n"}');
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

test.if(process.platform === "win32")("a locked snapshot fails without replacing state or advancing its revision", async () => {
	const h = harness(tempDir("sb-lock"));
	await h.tracker.start();
	const prior = await h.read();
	const file = sessionFile(h.paths, ID);
	const hint = `${h.paths.sessions}/.${ID}.rev`;
	const rev = fs.readFileSync(hint, "utf8");
	await withReader(file, async () => {
		await expect(writeState(h.paths, { ...prior, title: "blocked" })).rejects.toThrow(/EPERM|EBUSY/);
		expect(await h.read()).toEqual(prior);
		expect(fs.readFileSync(hint, "utf8")).toBe(rev);
		expect(fs.readdirSync(h.paths.sessions).filter(name => name.endsWith(".tmp"))).toEqual([]);
	});
}, 10_000);

for (const part of ["state", "revision"]) {
	test.if(process.platform === "win32")(`queued snapshots stay ordered across a temporary ${part} lock`, async () => {
		const errors: string[] = [];
		const h = harness(tempDir("sb-order"), null, ompSessionFile(), { log: line => errors.push(line) });
		await h.tracker.start();
		const file = sessionFile(h.paths, ID);
		const hint = `${h.paths.sessions}/.${ID}.rev`;
		const rev = fs.readFileSync(hint, "utf8");
		const name = part === "state" ? `${ID}.json` : `.${ID}.rev`;
		await withReader(part === "state" ? file : hint, async release => {
			h.tracker.setTitle("first");
			const first = h.tracker.heartbeat();
			// The other process owns the handle; fake clocks can't drive kernel I/O.
			const until = Date.now() + 2000;
			while (!fs.readdirSync(h.paths.sessions).some(n => n.startsWith(`.${name}.`) && n.endsWith(".tmp"))) {
				if (Date.now() >= until) throw new Error("no pending replacement");
				await Bun.sleep(2);
			}
			h.tracker.setTitle("second");
			const second = h.tracker.heartbeat();
			await Bun.sleep(30); // keep the handle across the first rename attempts
			expect((await readState(h.paths, ID))?.title).toBe(part === "state" ? "demo" : "first");
			expect(fs.readFileSync(hint, "utf8")).toBe(rev);
			release();
			await Promise.all([first, second]);
			expect(errors).toEqual([]);
			expect((await h.read()).title).toBe("second");
			expect(fs.readFileSync(hint, "utf8")).not.toBe(rev);
		});
	}, 10_000);
}
