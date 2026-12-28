// Filesystem layout of the board directory and atomic JSON writes.
//
// <root>/v1/sessions/<sessionId>.json   session state (backend writes, frontends read)
// <root>/v1/control/<sessionId>.json    requests from frontends to the backend
// <root>/v1/writers/<sessionId>.jsonl   the column writer's own conversation (backend-private)

import { existsSync } from "node:fs";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { isControlRequest, SESSION_SCHEMA, type ControlRequest, type SessionState } from "./contract";

export function boardRoot(env: Record<string, string | undefined> = process.env): string {
	const explicit = env.OMP_SESSION_BOARD_DIR;
	if (explicit) return explicit;
	if (env.XDG_STATE_HOME) return path.join(env.XDG_STATE_HOME, "omp-session-board");
	let home = env.HOME;
	if (process.platform === "win32" && env.USERPROFILE && home !== env.USERPROFILE &&
		(!home || !existsSync(path.join(home, ".local", "state", "omp-session-board", "v1")))) {
		home = env.USERPROFILE;
	}
	return path.join(home || os.homedir(), ".local", "state", "omp-session-board");
}

export interface BoardPaths {
	sessions: string;
	control: string;
	writers: string;
	/** Shared board configuration (frontends edit it, backends read it). */
	config: string;
	/** Model selectors the backend can resolve, for frontends' model pickers. */
	models: string;
}

export function boardPaths(root: string): BoardPaths {
	const v1 = path.join(root, "v1");
	return {
		sessions: path.join(v1, "sessions"),
		control: path.join(v1, "control"),
		writers: path.join(v1, "writers"),
		config: path.join(v1, "config.json"),
		models: path.join(v1, "models.json"),
	};
}

/** Session ids are UUID-like; anything else could escape the directory. */
export function safeId(id: string): string {
	if (!/^[A-Za-z0-9._-]+$/.test(id) || id.startsWith(".")) throw new Error(`unsafe session id: ${id}`);
	return id;
}

export function sessionFile(paths: BoardPaths, id: string): string {
	return path.join(paths.sessions, `${safeId(id)}.json`);
}

export function controlFile(paths: BoardPaths, id: string): string {
	return path.join(paths.control, `${safeId(id)}.json`);
}

export function writerFile(paths: BoardPaths, id: string): string {
	return path.join(paths.writers, `${safeId(id)}.jsonl`);
}

/**
 * Writes `value` as JSON so a concurrent reader sees either the old file or
 * the complete new one: the bytes go to a temporary file in the same
 * directory, are flushed, then renamed over the target (atomic on POSIX).
 */
export function writeJsonAtomic(file: string, value: unknown): Promise<void> {
	return replaceJson(file, value, "shared");
}

async function replaceJson(file: string, value: unknown, kind: "shared" | "state" | "revision"): Promise<void> {
	const dir = path.dirname(file);
	await fs.mkdir(dir, { recursive: true });
	const tmp = path.join(dir, `.${path.basename(file)}.${process.pid}.${crypto.randomUUID()}.tmp`);
	const handle = await fs.open(tmp, "w", 0o600);
	try {
		try {
			await handle.writeFile(`${JSON.stringify(value, null, "\t")}\n`, "utf8");
			if (kind !== "revision") await handle.sync();
		} finally {
			await handle.close();
		}
		// Only Tracker's serialized snapshots may wait out a Windows reader.
		// Retrying shared writes could overwrite a newer configuration.
		for (let delay = 2; ; delay *= 2) {
			try {
				await fs.rename(tmp, file);
				return;
			} catch (error) {
				if (process.platform !== "win32" || kind === "shared" || delay > 256
					|| !(error instanceof Error) || !("code" in error)
					|| (error.code !== "EPERM" && error.code !== "EBUSY")) throw error;
				await Bun.sleep(delay);
			}
		}
	} catch (error) {
		await fs.rm(tmp, { force: true });
		throw error;
	}
}

export async function readJson(file: string): Promise<unknown | undefined> {
	try {
		return JSON.parse(await fs.readFile(file, "utf8"));
	} catch (error) {
		if (error instanceof Error && "code" in error && error.code === "ENOENT") return undefined;
		throw error;
	}
}

/** The state file only when it carries this contract's schema id; the backend owns its shape. */
export async function readState(paths: BoardPaths, id: string): Promise<SessionState | undefined> {
	const value = await readJson(sessionFile(paths, id));
	if (typeof value !== "object" || value === null || !("schema" in value) || value.schema !== SESSION_SCHEMA) {
		return undefined;
	}
	const state: SessionState = value as SessionState; // written by this backend; schema id checked above
	return state;
}

// The Tern host has no stat or file watcher. This optional, content-free hint lets it
// skip unchanged transcripts. Publish last: a reader must never cache old data under
// a new token. The state file remains authoritative, including after a crash.
function revisionFile(paths: BoardPaths, id: string): string {
	return path.join(paths.sessions, `.${safeId(id)}.rev`);
}

export async function writeState(paths: BoardPaths, state: SessionState): Promise<void> {
	await replaceJson(sessionFile(paths, state.sessionId), state, "state");
	await replaceJson(revisionFile(paths, state.sessionId), crypto.randomUUID(), "revision");
}

export async function removeState(paths: BoardPaths, id: string): Promise<void> {
	await fs.rm(sessionFile(paths, id), { force: true });
	await fs.rm(revisionFile(paths, id), { force: true });
}

/** Forgets the writer's conversation: tracking that starts again starts fresh. */
export async function removeWriter(paths: BoardPaths, id: string): Promise<void> {
	await fs.rm(writerFile(paths, id), { force: true });
}

/** Reads and consumes a pending control request for `id`, if any. */
export async function takeControl(paths: BoardPaths, id: string): Promise<ControlRequest | undefined> {
	const file = controlFile(paths, id);
	let value: unknown;
	try {
		value = await readJson(file);
	} catch {
		value = null; // unreadable request: drop it below
	}
	if (value === undefined) return undefined;
	await fs.rm(file, { force: true });
	return isControlRequest(value) ? value : undefined;
}
