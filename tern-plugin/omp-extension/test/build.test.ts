import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { readBuild, restartNotice } from "../src/build";
import { tempDir } from "./helpers";

// A Tern plugin folder holding the extension in omp-extension/, as installed.
function plugin(version: string | null, files: Record<string, unknown> = {}): string {
	const root = tempDir("sb-build");
	const ext = path.join(root, "omp-extension");
	fs.mkdirSync(ext);
	if (version !== null) fs.writeFileSync(path.join(ext, "package.json"), JSON.stringify({ name: "omp-session-board", version }));
	for (const [name, doc] of Object.entries(files)) fs.writeFileSync(path.join(root, name), JSON.stringify(doc));
	return ext;
}

const SHA = "f745c4718d4e55e5f58a73a436c9732a5eea5a1b";

describe("readBuild", () => {
	test("a copy Tern installed from git names its commit", () => {
		const ext = plugin("0.4.0", { ".tern-origin.json": { url: "https://github.com/x/y", path: "tern-plugin", commit: SHA } });
		expect(readBuild(ext)).toEqual({ version: "0.4.0", commit: SHA });
	});

	test("the updater's record wins over Tern's", () => {
		const ext = plugin("0.4.1", { "installed.json": { sha: "abc1234", ref: "v0.4.1" }, ".tern-origin.json": { commit: SHA } });
		expect(readBuild(ext)).toEqual({ version: "0.4.1", commit: "abc1234" });
	});

	test("a checkout knows no commit", () => {
		expect(readBuild(plugin("0.4.0"))).toEqual({ version: "0.4.0", commit: null });
	});

	test("a record that is not a commit is ignored", () => {
		expect(readBuild(plugin("0.4.0", { "installed.json": { sha: "../../etc" } }))?.commit).toBeNull();
	});

	test("no package.json, as while an update replaces the folder: nothing to compare", () => {
		expect(readBuild(plugin(null))).toBeNull();
	});
});

describe("restartNotice", () => {
	const loaded = { version: "0.4.0", commit: SHA };

	test("the same build: nothing to say", () => {
		expect(restartNotice(loaded, { ...loaded })).toBeNull();
		expect(restartNotice(loaded, null)).toBeNull();
	});

	test("a newer version, or another commit of the same one, needs /restart", () => {
		expect(restartNotice(loaded, { version: "0.4.1", commit: "abc1234ff" })).toBe(
			"Session board v0.4.1 (abc1234) is installed; this omp still runs v0.4.0 (f745c47). Run /restart to load it.",
		);
		expect(restartNotice(loaded, { version: "0.4.0", commit: "abc1234ff" })).not.toBeNull();
	});
});
