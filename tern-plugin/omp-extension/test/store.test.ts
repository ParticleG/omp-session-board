import { expect, test } from "bun:test";
import * as fs from "node:fs/promises";
import * as path from "node:path";
import { newState } from "../src/contract";
import { boardRoot, boardPaths, readJson, readState, removeState, writeState } from "../src/store";
import { tempDir } from "./helpers";

test("two changes within one clock tick invalidate the host cache; removal leaves no hint", async () => {
	const dir = tempDir("sb-revision");
	try {
		const paths = boardPaths(dir);
		const state = newState({ sessionId: "s", title: "Board", cwd: dir, sessionFile: null,
			backend: { kind: "omp", pid: 1 }, pane: 1, model: "@smol", now: "2026-12-19T00:00:00Z" });
		const hint = path.join(paths.sessions, ".s.rev");
		await writeState(paths, state);
		const first = await readJson(hint);
		state.activity.state = "waiting";
		await writeState(paths, state);
		expect(await readJson(hint)).not.toEqual(first);
		expect((await readState(paths, "s"))?.activity.state).toBe("waiting");
		await removeState(paths, "s");
		expect(await fs.readdir(paths.sessions)).toEqual([]);
	} finally {
		await fs.rm(dir, { recursive: true, force: true });
	}
});

test("explicit and XDG roots win; preserve an existing HOME board across Windows upgrades", async () => {
	const dir = tempDir("sb-home");
	try {
		const HOME = path.join(dir, "home");
		const USERPROFILE = path.join(dir, "profile");
		const existing = path.join(HOME, ".local", "state", "omp-session-board");
		expect(boardRoot({ HOME, USERPROFILE })).toBe(process.platform === "win32"
			? path.join(USERPROFILE, ".local", "state", "omp-session-board") : existing);
		await fs.mkdir(path.join(existing, "v1"), { recursive: true });
		expect(boardRoot({ HOME, USERPROFILE })).toBe(existing);
		expect(boardRoot({ HOME, USERPROFILE, XDG_STATE_HOME: dir })).toBe(path.join(dir, "omp-session-board"));
		expect(boardRoot({ HOME, USERPROFILE, XDG_STATE_HOME: dir, OMP_SESSION_BOARD_DIR: HOME })).toBe(HOME);
	} finally {
		await fs.rm(dir, { recursive: true, force: true });
	}
});
