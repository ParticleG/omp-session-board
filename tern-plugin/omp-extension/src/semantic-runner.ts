import { Database } from "bun:sqlite";
import { createHash } from "node:crypto";
import { closeSync, constants, fstatSync, openSync, readSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { isRecord } from "./guards";
import { splitThinking } from "./omp-runner";
import { parse, project, prompt, SYSTEM, type Decision, type SemanticItem } from "./semantic";

export interface Options {
	dir: string;
	state: string;
	interactiveZsh?: boolean;
}

// Mirror the Host's size and regular-file limits at the dispatch boundary.
export function readBoardFile(file: string, limit: number): unknown {
	const fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
	try {
		const stat = fstatSync(fd);
		if (!stat.isFile() || !stat.size || stat.size > limit) return;
		const buf = Buffer.allocUnsafe(stat.size);
		if (readSync(fd, buf, 0, buf.length, 0) === buf.length) return JSON.parse(buf.toString("utf8"));
	} finally { closeSync(fd); }
}

// The board's models.json is only an attach-time snapshot. Resolve the live
// role in the same environment and cwd as the print process, never from it.
function command(args: string[], options: Options) {
	const cmd = [Bun.which("omp") ?? "omp", ...args];
	if (options.interactiveZsh && process.platform === "darwin") cmd.unshift("/bin/zsh", "-ic", 'exec "$@"', "session-board");
	const env = { ...process.env };
	for (const name of Object.keys(env)) {
		if (/^(PI_|TERN_|OMP_(SESSION|BASH|PARENT|TUI|AGENT_ID))/.test(name)) delete env[name];
	}
	return { cmd, env, cwd: homedir() };
}

// A fuzzy selector could resolve to a different provider at startup. Accept
// only explicit provider/id selectors, including nested names and model tags.
export function roleModel(config: unknown): string | undefined {
	if (!isRecord(config) || config.key !== "modelRoles" || !isRecord(config.value)) return;
	const roles = config.value;
	let role = "smol";
	const seen = new Set<string>();
	while (!seen.has(role) && Object.hasOwn(roles, role)) {
		seen.add(role);
		const selector = roles[role];
		if (typeof selector !== "string" || selector.length > 512) return;
		const { spec } = splitThinking(selector);
		if (/^@[\w.-]+$/.test(spec)) {
			role = spec.slice(1);
			continue;
		}
		if (/^[\w][\w.-]*\/[\w][\w.-]*(?:\/[\w][\w.-]*)*(?::[\w][\w.-]*)?$/.test(spec)) return spec;
		return;
	}
}

export function smallModel(options: Options): string | undefined {
	const result = Bun.spawnSync({
		...command(["config", "get", "modelRoles", "--json"], options),
		stdin: "ignore", stdout: "pipe", stderr: "ignore", timeout: 3000,
	});
	if (result.exitCode !== 0) return;
	return roleModel(JSON.parse(result.stdout.toString()));
}

// Negative turn values on failed rows preserve the old cache format (-1 = generic).
const failures = ["model", "response", "identity", "stale", "quota"] as const;
class ClassificationError extends Error {
	constructor(readonly reason: typeof failures[number], readonly retryMs = 0) { super(reason); }
}

// A separate print process: no resume, tools, extensions, project context or saved conversation.
// Provider credentials and any provider diagnostics stay with omp.
export async function infer(model: string, items: SemanticItem[], permitted: () => boolean, options: Options): Promise<Decision[]> {
	const processOptions = command(["--print", "--no-session", "--no-tools", "--no-extensions", "--no-rules", "--no-skills",
		"--no-context-files", "--no-title", "--no-prewalk", "--no-spotlight", "--no-judge", "--no-lsp", "--no-pty",
		"--offline", "--mode=json", `--model=${model}`, "--thinking=low", "--max-time=45s", `--system-prompt=${SYSTEM}`], options);
	const stdin = new Blob([prompt(items)]);
	if (!permitted()) throw new ClassificationError("stale");
	const child = Bun.spawn({ ...processOptions, stdin, stdout: "pipe", stderr: "ignore", timeout: 55000 });
	const watch = setInterval(() => { if (!permitted()) child.kill(); }, 500);
	try {
		const text = await new Response(child.stdout).text();
		const status = await child.exited;
		if (!permitted()) throw new ClassificationError("stale");
		// omp includes structured assistant errors even when print exits nonzero.
		const result = readDecisions(text, model, items.length);
		if (status !== 0) throw new ClassificationError("model");
		return result;
	} finally { clearInterval(watch); }
}

export function readDecisions(text: string, model: string, size: number): Decision[] {
	for (const line of text.trimEnd().split("\n").reverse()) {
		if (!line.startsWith("{")) continue;
		let event;
		try { event = JSON.parse(line); } catch { throw new ClassificationError("response"); }
		if (event.type !== "message_end" || event.message?.role !== "assistant") continue;
		const msg = event.message;
		if (`${msg.provider}/${msg.model}` !== model) throw new ClassificationError("identity");
		if (msg.stopReason === "error" && typeof msg.errorMessage === "string" && /\busage_limit_reached\b/i.test(msg.errorMessage)) {
			const delay = Number(/\bretry-after-ms["']?\s*[:=]\s*["']?(\d+)/i.exec(msg.errorMessage)?.[1]);
			throw new ClassificationError("quota", Math.min(86400000, Math.max(300000, delay || 900000)));
		}
		if (msg.stopReason !== "stop" || !Array.isArray(msg.content)) break;
		try {
			return parse(msg.content.filter((b: { type: string }) => b.type === "text").map((b: { text: string }) => b.text).join(""), size);
		} catch { throw new ClassificationError("response"); }
	}
	throw new ClassificationError("model");
}

export interface Candidate {
	key: string;
	model: string;
	item: SemanticItem;
}

// The stopped entry, not a process ID, activity timestamp, delayed prediction or archive
// mtime, identifies an answer. Reopening a board or resuming the same answer is free.
export function candidate(model: string, session: string, item: SemanticItem): Candidate {
	const key = createHash("sha256").update(JSON.stringify([SYSTEM, model, session,
		item.anchors.map((a, i) => [a.anchor, a.at, item.input[i]!.source, item.input[i]!.answer, item.input[i]!.tail]),
	])).digest("hex");
	return { key, item, model };
}

// Only opaque keys and validated decisions persist. A short lease also covers host
// reloads: Tern may let the previous VM's process finish in the background.
export class Decisions {
	private readonly db: Database;
	constructor(file: string) {
		this.db = new Database(file, { create: true });
		this.db.exec(`PRAGMA busy_timeout=1200;
			CREATE TABLE IF NOT EXISTS decisions (key TEXT PRIMARY KEY, code TEXT, turn INTEGER, until_ms INTEGER NOT NULL);
			CREATE TABLE IF NOT EXISTS cooldown (key TEXT PRIMARY KEY, until_ms INTEGER NOT NULL)`);
	}
	close() { this.db.close(); }

	lookup({key, item}: Candidate, now: number) {
		const row = this.db.query<{ code: string | null; turn: number | null; until_ms: number }, [string]>(
			"SELECT code,turn,until_ms FROM decisions WHERE key=?").get(key);
		if (!row) return;
		if (!row.code) return row.until_ms > now ? row.turn === null ? "pending" : "failed" : undefined;
		const [decision] = parse(JSON.stringify([{ i: 0, turn: row.turn, code: row.code }]), 1);
		return project(item, decision!);
	}

	failure({ key }: Candidate) {
		const row = this.db.query<{ turn: number }, [string]>("SELECT turn FROM decisions WHERE key=? AND code IS NULL").get(key);
		return failures[-(row?.turn ?? -1) - 1] ?? "model";
	}

	limited(model: string, now: number) {
		const key = createHash("sha256").update(model).digest("hex");
		return !!this.db.query("SELECT 1 FROM cooldown WHERE key=? AND until_ms>?").get(key, now);
	}

	async run(batch: Candidate[], classify: (items: SemanticItem[]) => Promise<(Decision | undefined)[]>) {
		const model = batch[0]?.model;
		if (!model || batch.some(job => job.model !== model)) return;
		const now = Date.now();
		const lease = now + 75000;
		const work = this.db.transaction(() => {
			if (this.limited(model, now)) return [];
			const claim = this.db.query(`INSERT INTO decisions VALUES (?,NULL,NULL,?)
				ON CONFLICT(key) DO UPDATE SET turn=NULL,until_ms=excluded.until_ms
				WHERE decisions.code IS NULL AND decisions.until_ms<=?`);
			const selected: Candidate[] = [];
			for (const job of batch) {
				if (claim.run(job.key, lease, now).changes) selected.push(job);
				if (selected.length === 9) break;
			}
			return selected;
		}).immediate();
		if (!work.length) return;
		let decisions: (Decision | undefined)[];
		try {
			decisions = await classify(work.map(c => c.item));
			if (decisions.length !== work.length) throw new ClassificationError("response");
			for (const [i, decision] of decisions.entries()) if (decision) project(work[i]!.item, decision);
		} catch (error) {
			const failure = error instanceof ClassificationError ? error : new ClassificationError("model");
			this.db.transaction(() => {
				const at = Date.now();
				if (failure.reason === "quota") {
					const key = createHash("sha256").update(model).digest("hex");
					this.db.query("DELETE FROM cooldown WHERE until_ms<=?").run(at);
					this.db.query(`INSERT INTO cooldown VALUES (?,?) ON CONFLICT(key) DO UPDATE
						SET until_ms=max(until_ms,excluded.until_ms)`).run(key, at + failure.retryMs);
				}
				const failed = this.db.query("UPDATE decisions SET turn=?,until_ms=? WHERE key=? AND until_ms=?");
				for (const job of work) failed.run(-1 - failures.indexOf(failure.reason), at + 290000, job.key, lease);
				this.trim();
			}).immediate();
			return;
		}
		this.db.transaction(() => {
			const save = this.db.query("UPDATE decisions SET code=?,turn=?,until_ms=? WHERE key=? AND until_ms=?");
			const release = this.db.query("DELETE FROM decisions WHERE key=? AND until_ms=? AND turn IS NULL");
			for (const [i, job] of work.entries()) {
				const d = decisions[i];
				if (d) save.run(d.code, d.turn, now, job.key, lease);
				else release.run(job.key, lease);
			}
			this.trim();
		}).immediate();
	}

	private trim() {
		this.db.exec("DELETE FROM decisions WHERE key IN (SELECT key FROM decisions WHERE code IS NOT NULL OR turn IS NOT NULL ORDER BY until_ms DESC LIMIT -1 OFFSET 1024)");
	}
}
