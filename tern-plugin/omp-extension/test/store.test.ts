import { expect, test } from "bun:test";
import * as fs from "node:fs/promises";
import * as path from "node:path";
import { boardRoot } from "../src/store";
import { tempDir } from "./helpers";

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
