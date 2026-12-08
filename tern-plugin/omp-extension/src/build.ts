// This extension's build: the version in its package.json and the commit its
// Tern plugin was installed from. omp loads the extension from the Tern
// plugin's omp-extension/ folder; an update replaces that folder under running
// omp sessions, which keep the build they loaded until /restart.

import * as fs from "node:fs";
import * as path from "node:path";
import { isRecord } from "./guards";

export interface Build {
	version: string;
	/** The commit the Tern plugin was installed from; null when unknown (a checkout, a copy installed from a folder by hand). */
	commit: string | null;
}

// Where the plugin records its commit: the board's updater writes installed.json
// into each copy it installs, Tern writes .tern-origin.json when it installs from git.
const COMMIT_FILES = [
	["installed.json", "sha"],
	[".tern-origin.json", "commit"],
] as const;

function readJson(file: string): unknown {
	try {
		return JSON.parse(fs.readFileSync(file, "utf8"));
	} catch {
		return undefined;
	}
}

/**
 * The build in the extension folder `dir` (the Tern plugin is its parent);
 * null while its package.json cannot be read, as while an update replaces it.
 */
export function readBuild(dir: string): Build | null {
	const pkg = readJson(path.join(dir, "package.json"));
	const version = isRecord(pkg) ? pkg.version : undefined;
	if (typeof version !== "string" || version === "") return null;
	for (const [file, key] of COMMIT_FILES) {
		const doc = readJson(path.join(dir, "..", file));
		const sha = isRecord(doc) ? doc[key] : undefined;
		if (typeof sha === "string" && /^[0-9a-f]+$/.test(sha)) return { version, commit: sha };
	}
	return { version, commit: null };
}

/** A build as people read it: "v0.4.0", with its commit when known. */
export function buildLabel(build: Build): string {
	return build.commit ? `v${build.version} (${build.commit.slice(0, 7)})` : `v${build.version}`;
}

/** What omp says once the folder holds another build than the one it loaded; null while they agree. */
export function restartNotice(loaded: Build, onDisk: Build | null): string | null {
	if (!onDisk || (onDisk.version === loaded.version && onDisk.commit === loaded.commit)) return null;
	return `Session board ${buildLabel(onDisk)} is installed; this omp still runs ${buildLabel(loaded)}. Run /restart to load it.`;
}
