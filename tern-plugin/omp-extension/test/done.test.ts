import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { captureBaseline, collectDone, parseNameStatus } from "../src/done";
import { git, tempDir } from "./helpers";

const NOW = "2026-11-17T00:00:00.000Z";

describe("collectDone", () => {
	test("reports commits since the baseline and every changed file, matching git", async () => {
		const repo = tempDir("sb-git");
		git(repo, "init", "-q", "-b", "main");
		fs.writeFileSync(path.join(repo, "a.txt"), "a\n");
		fs.writeFileSync(path.join(repo, "old.txt"), "old\n");
		fs.writeFileSync(path.join(repo, "preexisting-untracked.txt"), "x\n");
		git(repo, "add", "a.txt", "old.txt");
		git(repo, "commit", "-q", "-m", "before tracking");

		const baseline = await captureBaseline(repo);
		expect(baseline.untracked).toEqual(["preexisting-untracked.txt"]);

		fs.writeFileSync(path.join(repo, "b.txt"), "b\n");
		git(repo, "add", "b.txt");
		git(repo, "commit", "-q", "-m", "add b");
		git(repo, "mv", "old.txt", "renamed.txt");
		git(repo, "commit", "-q", "-m", "rename old");
		fs.writeFileSync(path.join(repo, "a.txt"), "a changed\n");
		fs.writeFileSync(path.join(repo, "new-untracked.txt"), "n\n");

		const done = await collectDone(baseline, NOW);
		const log = git(repo, "log", "--format=%H %s", `${baseline.head}..HEAD`).trim().split("\n");
		expect(done.commits.map(c => `${c.sha} ${c.subject}`)).toEqual(log);
		expect(done.head).toBe(git(repo, "rev-parse", "HEAD").trim());
		expect(done.files).toEqual([
			{ path: "a.txt", status: "M" },
			{ path: "b.txt", status: "A" },
			{ path: "new-untracked.txt", status: "??" },
			{ path: "renamed.txt", status: "R100" },
		]);
		expect(done.error).toBeNull();
	});

	test("a repository without commits at baseline counts every later commit", async () => {
		const repo = tempDir("sb-git-empty");
		git(repo, "init", "-q", "-b", "main");
		const baseline = await captureBaseline(repo);
		expect(baseline.head).toBeNull();
		fs.writeFileSync(path.join(repo, "a.txt"), "a\n");
		git(repo, "add", "a.txt");
		git(repo, "commit", "-q", "-m", "first");
		const done = await collectDone(baseline, NOW);
		expect(done.commits.map(c => c.subject)).toEqual(["first"]);
		expect(done.files).toEqual([{ path: "a.txt", status: "A" }]);
	});

	test("outside a repository Done carries an error instead of files", async () => {
		const dir = tempDir("sb-nogit");
		const done = await collectDone(await captureBaseline(dir), NOW);
		expect(done.repo).toBeNull();
		expect(done.error).toBe("not a git repository");
		expect(done.files).toEqual([]);
	});

	test("edits made before tracking started are not this session's Done", async () => {
		const repo = tempDir("sb-git-dirty");
		git(repo, "init", "-q", "-b", "main");
		fs.writeFileSync(path.join(repo, "dirty.txt"), "v1\n");
		fs.writeFileSync(path.join(repo, "staged.txt"), "v1\n");
		fs.writeFileSync(path.join(repo, "both.txt"), "v1\n");
		git(repo, "add", ".");
		git(repo, "commit", "-q", "-m", "base");
		fs.writeFileSync(path.join(repo, "dirty.txt"), "user edit\n");
		fs.writeFileSync(path.join(repo, "staged.txt"), "user staged edit\n");
		git(repo, "add", "staged.txt");
		fs.writeFileSync(path.join(repo, "both.txt"), "user edit\n");
		const status = git(repo, "status", "--porcelain");

		const baseline = await captureBaseline(repo);
		expect(baseline.snapshot).toMatch(/^[0-9a-f]{40}$/);
		expect(git(repo, "status", "--porcelain")).toBe(status); // capturing changes nothing
		expect(git(repo, "stash", "list")).toBe("");
		expect((await collectDone(baseline, NOW)).files).toEqual([]);

		fs.writeFileSync(path.join(repo, "both.txt"), "user edit\nagent edit\n");
		const done = await collectDone(baseline, NOW);
		expect(done.files).toEqual([{ path: "both.txt", status: "M" }]);
	});

	test("a pruned baseline snapshot falls back to HEAD at baseline", async () => {
		const repo = tempDir("sb-git-pruned");
		git(repo, "init", "-q", "-b", "main");
		fs.writeFileSync(path.join(repo, "a.txt"), "a\n");
		git(repo, "add", "a.txt");
		git(repo, "commit", "-q", "-m", "base");
		const baseline = await captureBaseline(repo);
		fs.writeFileSync(path.join(repo, "a.txt"), "agent edit\n");
		const done = await collectDone({ ...baseline, snapshot: "0".repeat(40) }, NOW);
		expect(done.error).toBeNull();
		expect(done.files).toEqual([{ path: "a.txt", status: "M" }]);
	});
});

test("parseNameStatus keeps the new path of renames and copies", () => {
	expect(parseNameStatus("M\0a\0R087\0from\0to\0C100\0x\0y\0D\0gone\0")).toEqual([
		{ path: "a", status: "M" },
		{ path: "to", status: "R087" },
		{ path: "y", status: "C100" },
		{ path: "gone", status: "D" },
	]);
});
