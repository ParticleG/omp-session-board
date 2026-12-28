import { expect, test } from "bun:test";
import type { Entry } from "../src/delta";
import sessionBoard from "../src/index";
import { boardPaths, readState } from "../src/store";
import { assistant, schemaErrors, tempDir, user } from "./helpers";

// Drive the actual extension callbacks without an OMP process, a session file,
// a model or an active timer. The board root is captured at registration.
type Handler = Parameters<Parameters<typeof sessionBoard>[0]["on"]>[1];
const answer = { role: "assistant", stopReason: "stop", content: [{ type: "text", text: "Ready." }] };

function stopHook(signal: AbortSignal) {
	return { session_id: "alpha", messages: [answer], turn_id: 0, last_assistant_message: answer, stop_hook_active: false, signal };
}

function session() {
	const dir = tempDir("sb-events");
	const paths = boardPaths(dir);
	const handlers = new Map<string, Handler>();
	const session = { id: "alpha", branch: [] as Entry[] };
	const ctx: Parameters<Handler>[1] = {
		cwd: dir,
		agent: { kind: "main" },
		sessionManager: {
			getSessionId: () => session.id,
			getSessionFile: () => undefined,
			getSessionName: () => session.id,
			getCwd: () => dir,
			getBranch: () => session.branch,
		},
		models: { resolve: () => undefined, list: () => [] },
		modelRegistry: {},
		ui: { notify() {}, setStatus() {} },
		setInterval: () => 0,
		clearTimer() {},
	};
	const previous = process.env.OMP_SESSION_BOARD_DIR;
	try {
		process.env.OMP_SESSION_BOARD_DIR = dir;
		sessionBoard({
			on: (name, listener) => handlers.set(name, listener),
			registerCommand() {},
			appendEntry() { throw new Error("untracked session wrote to the transcript"); },
			logger: { warn(message) { throw new Error(message); } },
			pi: { settings: {} },
		});
	} finally {
		if (previous === undefined) delete process.env.OMP_SESSION_BOARD_DIR;
		else process.env.OMP_SESSION_BOARD_DIR = previous;
	}
	return {
		session,
		emit: (type: string, data = {}, kind: "main" | "sub" = "main") => handlers.get(type)?.({ type, ...data } as never, { ...ctx, agent: { kind } }),
		read: (id = session.id) => readState(paths, id),
	};
}

test("OMP events: malformed persisted scope does not restore an enabled full preset", async () => {
	const { session: s, emit, read } = session();
	try {
		s.branch.push({
			type: "custom", id: "tracking", customType: "omp-session-board.tracking",
			data: { enabled: true, trackingMode: null, baseline: { repo: null, head: null, untracked: [] } },
		});
		await emit("session_start");
		expect(await read()).toMatchObject({ tracking: false, trackingMode: "basic", columns: [], writer: { state: "disabled" } });
	} finally {
		await emit("session_shutdown");
	}
});

test("OMP events: stop hooks and loop pauses keep one run open until its final answer", async () => {
	const { session: s, emit, read } = session();
	try {
		await emit("session_start");
		await emit("agent_start");
		await emit("session_stop", stopHook(new AbortController().signal));
		expect((await read())?.activity.state).toBe("working");
		await emit("agent_end", { messages: [answer], willContinue: true });
		await emit("agent_start");
		await emit("agent_end", { messages: [answer], awaitingAsyncWork: true });
		expect((await read())?.activity.state).toBe("working");
		s.branch.push(user("Status?"), assistant("Ready."));
		await emit("agent_end", { messages: [answer] });
		const finished = await read();
		expect(finished).toMatchObject({ activity: { state: "done", message: "Ready." }, tracking: false, turn: 0, columns: [] });
		expect(schemaErrors(finished)).toEqual([]);
		s.branch.push(assistant("Not this run"));
		await emit("agent_end", { messages: [answer] });
		expect(await read()).toEqual(finished);
	} finally {
		await emit("session_shutdown");
	}
});

test("OMP events: a stop-hook interrupt invalidates the clean reply only until a new turn or loop", async () => {
	const { session: s, emit, read } = session();
	try {
		await emit("session_start");
		for (const continuation of [null, "turn_start", "agent_start"]) {
			const stop = new AbortController();
			await emit("agent_start");
			await emit("turn_start");
			s.branch.push(assistant("Ready."));
			await emit("turn_end", { message: answer });
			await emit("session_stop", stopHook(stop.signal));
			stop.abort();
			expect((await read())?.activity.state).toBe("working");
			if (continuation) {
				await emit("agent_end", { messages: [answer], willContinue: true });
				await emit(continuation);
				await emit("turn_end", { message: answer });
			}
			await emit("agent_end", { messages: [answer] });
			expect((await read())?.activity).toMatchObject(
				continuation ? { state: "done", message: "Ready." } : { state: "idle", message: null },
			);
		}
	} finally {
		await emit("session_shutdown");
	}
});

test("OMP events: questions, approvals and reviews resolve independently and restore the underlying activity", async () => {
	const { emit, read } = session();
	const ask = { toolName: "ask", toolCallId: "1", args: { html: "<legend>Ship?</legend>" } };
	const approval = { sessionId: "alpha", toolName: "edit", toolCallId: "1", approvalId: "1" };
	const review = { sessionId: "alpha", reviewId: "1" };
	try {
		await emit("session_start");
		const idle = (await read())?.activity;
		await emit("plan_review_requested", review);
		await emit("plan_review_resolved", review);
		expect((await read())?.activity).toEqual(idle);
		await emit("agent_start");
		const working = (await read())?.activity;
		await emit("tool_execution_start", ask);
		await emit("tool_approval_requested", approval);
		await emit("tool_approval_requested", { ...approval, approvalId: "2", toolName: "bash" });
		await emit("plan_review_requested", review);
		await emit("tool_execution_end", ask, "sub");
		await emit("tool_execution_end", { ...ask, toolCallId: "other" });
		expect((await read())?.activity).toMatchObject({ state: "waiting", question: "Ship?" });
		await emit("tool_execution_end", ask);
		await emit("tool_approval_resolved", { ...approval, approvalId: "2" });
		expect((await read())?.activity.question).toBe("Approve edit?");
		await emit("tool_approval_resolved", approval);
		expect((await read())?.activity.question).toBe("Review the plan");
		await emit("plan_review_resolved", review);
		expect((await read())?.activity).toEqual(working);
		await emit("plan_review_requested", review);
		await emit("agent_end", { messages: [answer] });
		expect((await read())?.activity.state).toBe("waiting");
		await emit("plan_review_resolved", review);
		expect((await read())?.activity.state).toBe("done");
	} finally {
		await emit("session_shutdown");
	}
});

test("OMP events: aborted, errored, pruned and incomplete replies are not successful settles", async () => {
	const { emit, read } = session();
	try {
		await emit("session_start");
		for (const last of [
			{ ...answer, stopReason: "aborted" }, { ...answer, stopReason: "error" },
			{ role: "user" }, { ...answer, content: [{ type: "toolCall" }] },
		]) {
			await emit("agent_start");
			await emit("tool_execution_start", { toolName: "ask", toolCallId: "pending" });
			await emit("agent_end", { messages: [answer, last] });
			const failed = "stopReason" in last && last.stopReason === "error";
			expect((await read())?.activity).toMatchObject({ state: failed ? "failed" : "idle", message: null, question: null });
		}
		await emit("agent_start");
		await emit("turn_start");
		await emit("turn_end", { message: { ...answer, stopReason: "error" } });
		await emit("agent_end", { messages: [answer] });
		const failed = await read();
		expect(failed?.activity.state).toBe("failed");
		expect(schemaErrors(failed)).toEqual([]);
		await emit("agent_start");
		await emit("turn_end", { message: { ...answer, stopReason: "error" } });
		await emit("session_stop", stopHook(AbortSignal.abort()));
		await emit("agent_end", { messages: [{ ...answer, stopReason: "error" }] });
		expect((await read())?.activity.state).toBe("idle");
		await emit("agent_start");
		await emit("agent_end", { messages: [{ ...answer, stopReason: "error" }], willContinue: true });
		await emit("agent_start");
		await emit("turn_start");
		await emit("turn_end", { message: answer });
		await emit("agent_end", { messages: [answer] });
		expect((await read())?.activity.state).toBe("done");
	} finally {
		await emit("session_shutdown");
	}
});

test("OMP events: clear, tree, branch and session switch invalidate old waits and late ends", async () => {
	const { session: s, emit, read } = session();
	try {
		await emit("session_start");
		for (const [type, id] of [["session_clear", "alpha"], ["session_tree", "alpha"], ["session_branch", "beta"], ["session_switch", "gamma"]] as const) {
			const previous = s.id;
			const review = { sessionId: previous, reviewId: "review" };
			await emit("agent_start");
			await emit("plan_review_requested", review);
			s.id = id;
			await emit(type, { reason: type === "session_switch" ? "resume" : "fork" });
			await emit("plan_review_resolved", review);
			await emit("agent_end", { messages: [answer] });
			if (previous !== id) {
				expect(await read(previous)).toBeUndefined();
				await emit("plan_review_requested", review);
			}
			expect(await read()).toMatchObject({ sessionId: id, activity: { state: "idle", message: null, question: null } });
		}
		s.branch.push(assistant("Abandoned"), { type: "reset_boundary", id: "boundary" });
		await emit("agent_start");
		await emit("agent_end", { messages: [answer] });
		expect((await read())?.activity.message).toBeNull();
	} finally {
		await emit("session_shutdown");
	}
});
