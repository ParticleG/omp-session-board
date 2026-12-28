// A short-lived Host helper. The first pass never waits for a provider; a
// separate invocation reopens the same stopped turns for one bounded batch.
import { lstatSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { SESSION_SCHEMA } from "./contract";
import type { Turn } from "./followup";
import { isRecord } from "./guards";
import { readNative } from "./native-reader";
import { prepare } from "./semantic";
import { candidate, Decisions, infer, readBoardFile, smallModel, type Candidate, type Options } from "./semantic-runner";

interface Request { id: string; path: string; localOnly?: boolean; probeRole?: boolean; sleepingPane?: number }
interface Scan { requests: Request[]; state?: string; semantic?: Options }
interface LiveJob extends Request {
	key: string; sleepingPane?: undefined; startedAt: string; pid: number; since: string; activity: string; turn: number;
}
type Job = LiveJob | (Request & { key: string; sleepingPane: number });
interface Batch { requests: Job[]; semantic: Options; permit: string }

// Unlike omp print, inspection must inherit the Host's daemon selection.
function inspectDaemon(): unknown {
	const result = Bun.spawnSync({
		cmd: ["tern", "inspect", "--json"], stdin: "ignore", stdout: "pipe", stderr: "ignore", timeout: 1500,
	});
	if (result.exitCode === 0) return JSON.parse(result.stdout.toString());
}

type Owners = Map<string, { pane: number; file: string } | null>;

// Match agents.from_inspect. Any other non-exited owner (even a live pane
// using a different path for this ID) rules out a unique sleeping owner.
function sleepingOwners(requests: Request[], inspect: typeof inspectDaemon): Owners | undefined {
	if (!requests.some(r => r.sleepingPane !== undefined)) return;
	try {
		const tree = inspect();
		if (!isRecord(tree) || !Array.isArray(tree.panes)) return;
		const panes = new Set<number>();
		const owners: Owners = new Map();
		for (const p of tree.panes) {
			if (!isRecord(p) || typeof p.pane !== "number" || !Number.isSafeInteger(p.pane) || p.pane < 0 || panes.has(p.pane)) return;
			panes.add(p.pane);
			const file = p.omp_session_file;
			if (file == null || file === "") continue;
			if (typeof file !== "string") return;
			const id = /_([a-f\d]+(?:-[a-f\d]+)*)\.jsonl$/i.exec(file)?.[1];
			if (!id) return;
			if (typeof p.exited === "number") continue;
			owners.set(id, owners.has(id) || p.hibernated !== true || p.exited != null ? null : { pane: p.pane, file });
		}
		return owners;
	} catch { return; }
}

function noControl(state: string, id: string) {
	try {
		lstatSync(join(state, "control", `${id}.json`));
		return false;
	} catch (error) { return isRecord(error) && error.code === "ENOENT"; }
}

function stillSleeping(request: Request, state: string | undefined, owners: Owners | undefined) {
	const owner = owners?.get(request.id);
	if (!owner || owner.pane !== request.sleepingPane || owner.file !== request.path || !state || !noControl(state, request.id)) return false;
	const file = join(state, "sessions", `${request.id}.json`);
	try {
		const stat = lstatSync(file);
		if (!stat.isFile() || stat.nlink !== 1) return false;
	} catch (error) { return isRecord(error) && error.code === "ENOENT"; }
	try {
		const s = readBoardFile(file, 4 * 1024 * 1024);
		if (!isRecord(s) || s.schema !== SESSION_SCHEMA || s.sessionId !== request.id || s.sessionFile !== request.path
			|| !isRecord(s.backend) || s.backend.kind !== "omp" || s.tracking !== false
			|| (s.trackingMode !== undefined && s.trackingMode !== "basic")
			|| !isRecord(s.activity) || (s.activity.state !== "idle" && s.activity.state !== "done")) return false;
		// A hibernated backend may have stopped before publishing its exit.
		return s.live === false || (s.live === true && typeof s.heartbeatAt === "string" && Date.now() - Date.parse(s.heartbeatAt) > 120000);
	} catch { return false; }
}

function snapshot({ id, path }: Request, root: string, model?: string) {
	let observedAt: string | undefined;
	let recap = false;
	const turns: (Turn & { historical: boolean })[] | undefined = model ? [] : undefined;
	const hint = readNative(path, id, root, (at, hasRecap) => {
		observedAt = at;
		recap = hasRecap;
	}, turns ? t => turns.push(t) : undefined);
	const row = { id, observedAt, recap, hint: hint ?? undefined };
	const item = turns && prepare(turns);
	return { row, work: model && item ? candidate(model, id, item) : undefined };
}

export function scan({ requests, semantic, state }: Scan, root: string, resolve = smallModel, inspect = inspectDaemon) {
	if (requests.length > 64) throw new RangeError("Too many sessions");
	let cache: Decisions | undefined;
	let model: string | undefined;
	const analyze = requests.some(r => !r.localOnly);
	if (semantic && (analyze || requests.some(r => r.probeRole))) {
		try {
			model = resolve(semantic);
			if (model && analyze) cache = new Decisions(join(semantic.dir, "semantic.sqlite"));
		} catch { /* Keep rules available if role resolution or the decision cache failed. */ }
	}
	try {
		const owners = sleepingOwners(requests, inspect);
		return requests.map(request => {
			if (request.sleepingPane !== undefined && !stillSleeping(request, state ?? semantic?.state, owners)) {
				return { id: request.id, recap: false, hint: undefined, observedAt: undefined, resolvedModel: undefined };
			}
			const { row: observed, work } = snapshot(request, root, request.localOnly ? undefined : cache && model);
			const row = { ...observed, resolvedModel: model };
			if (request.localOnly || !semantic || !row.observedAt) return row;
			if (!model || !cache) return { ...row, semanticFailed: true, semanticFailure: model ? "cache" : "role" };
			// Wait briefly for the idle recap before freezing a decision.
			const now = Date.now();
			if (!row.recap && now - Date.parse(row.observedAt) < 15000) return { ...row, semanticPending: true };
			if (!work) return row;
			try {
				const stored = cache.lookup(work, now);
				if (stored === "failed") return { ...row, semanticFailed: true, semanticFailure: cache.failure(work) };
				if (stored === "pending") return { ...row, semanticPending: true };
				// Redaction can hide a direct question. Keep the rule's own attribution,
				// not a model label, when it wins over a generic next step.
				if (stored?.kind === "continue" && row.hint && row.hint.kind !== "resume") return row;
				if (stored) return { ...row, hint: stored };
				if (cache.limited(model, now)) return { ...row, semanticFailed: true, semanticFailure: "quota" };
				return { ...row, semanticPending: true, key: work.key };
			} catch { return { ...row, semanticFailed: true, semanticFailure: "cache" }; }
		});
	} finally { cache?.close(); }
}

// The Host has checked the pane and archive preferences. Recheck the backend
// generation, activity and tracking independently, including pending controls.
function stillIdle(state: string, job: LiveJob, observedAt: string): boolean {
	try {
		const s = readBoardFile(join(state, "sessions", `${job.id}.json`), 4 * 1024 * 1024);
		if (!isRecord(s) || s.schema !== SESSION_SCHEMA || !isRecord(s.backend) || !isRecord(s.activity)
			|| s.sessionId !== job.id || s.sessionFile !== job.path || s.live !== true || s.tracking !== false
			|| (s.trackingMode !== undefined && s.trackingMode !== "basic")
			|| s.backend.kind !== "omp" || !Number.isInteger(job.pid) || job.pid <= 0 || s.backend.pid !== job.pid
			|| s.startedAt !== job.startedAt || s.turn !== job.turn || s.activity.since !== job.since
			|| s.activity.state !== job.activity || (job.activity !== "done" && job.activity !== "idle")
			|| typeof s.heartbeatAt !== "string" || !noControl(state, job.id)) return false;
		const now = Date.now();
		const started = Date.parse(job.startedAt), since = Date.parse(job.since), observed = Date.parse(observedAt);
		const age = now - Date.parse(s.heartbeatAt);
		return age >= -5000 && age < 120000 && started <= now + 5000 && since <= now + 5000
			&& observed <= now + 5000 && (since <= started || observed >= since - 10000);
	} catch { return false; }
}

export async function dispatch({ requests, semantic, permit }: Batch, root: string, classify: typeof infer, resolve = smallModel, inspect = inspectDaemon) {
	if (!semantic || !permit || !requests.length || requests.length > 9) return [];
	// Process.run children can outlive the Host VM. A disabled or superseded
	// worker must not start a request even if it was already launched.
	function permitted() {
		try { return readBoardFile(join(semantic.dir, "semantic.lease"), 256) === permit; }
		catch { return false; }
	}
	if (!permitted()) return [];
	const model = resolve(semantic);
	if (!model) return [];
	function fresh(job: Job, owners: Owners | undefined) {
		if (job.sleepingPane !== undefined && !stillSleeping(job, semantic.state, owners)) return;
		const { row, work } = snapshot(job, root, model);
		if (!work || work.key !== job.key || !row.observedAt) return;
		if (job.sleepingPane === undefined && !stillIdle(semantic.state, job, row.observedAt)) return;
		return work;
	}
	const batch: Candidate[] = [];
	const jobs = new Map<Candidate["item"], Job>();
	const ids: string[] = [];
	const owners = sleepingOwners(requests, inspect);
	for (const job of requests) {
		if (job.localOnly) continue;
		const work = fresh(job, owners);
		if (work) {
			batch.push(work);
			jobs.set(work.item, job);
			ids.push(job.id);
		}
	}
	if (!batch.length) return ids;
	const cache = new Decisions(join(semantic.dir, "semantic.sqlite"));
	try {
		if (cache.limited(model, Date.now())) return ids;
		await cache.run(batch, async items => {
			if (!permitted() || resolve(semantic) !== model) return items.map(() => undefined);
			// Acquiring SQLite's write lease and resolving the role can both
			// block. Reinspect once and reopen only the claimed turns.
			const claimed = items.map(item => jobs.get(item)!);
			const owners = sleepingOwners(claimed, inspect);
			const refreshed = claimed.map(job => fresh(job, owners)?.item);
			const current = refreshed.filter((item): item is Candidate["item"] => item !== undefined);
			if (!permitted()) return items.map(() => undefined);
			// Release individual stale claims without losing other decisions.
			const decisions = current.length ? await classify(model, current, permitted, semantic) : [];
			if (decisions.length !== current.length) throw new Error("Incomplete semantic batch");
			if (current.length === claimed.length) return decisions;
			let index = 0;
			return refreshed.map(item => item && decisions[index++]);
		});
		return ids;
	} finally { cache.close(); }
}

if (import.meta.main) {
	const root = realpathSync(join(homedir(), ".omp", "agent", "sessions"));
	const input: Scan | Request[] | Batch = JSON.parse(await Bun.stdin.text());
	if (Array.isArray(input)) process.stdout.write(JSON.stringify(scan({ requests: input }, root)));
	else if ("permit" in input) process.stdout.write(JSON.stringify(await dispatch(input, root, infer)));
	else process.stdout.write(JSON.stringify(scan(input, root)));
}
