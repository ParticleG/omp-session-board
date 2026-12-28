// A short-lived Host helper. The first pass never waits for a provider; a
// separate invocation reopens the same stopped turns for one bounded batch.
import { existsSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { SESSION_SCHEMA } from "./contract";
import type { Turn } from "./followup";
import { isRecord } from "./guards";
import { readNative } from "./native-reader";
import { prepare } from "./semantic";
import { candidate, Decisions, infer, readBoardFile, smallModel, type Candidate, type Options } from "./semantic-runner";

interface Request { id: string; path: string; localOnly?: boolean; probeRole?: boolean }
interface Scan { requests: Request[]; semantic?: Options }
interface Job extends Request { key: string; startedAt: string; pid: number; since: string; activity: string; turn: number }
interface Batch { requests: Job[]; semantic: Options; permit: string }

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

export function scan({ requests, semantic }: Scan, root: string, resolve = smallModel) {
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
		return requests.map(request => {
			const { row: observed, work } = snapshot(request, root, request.localOnly ? undefined : cache && model);
			const row = { ...observed, resolvedModel: model };
			if (request.localOnly || !semantic || !row.observedAt) return row;
			if (!cache) return { ...row, semanticFailed: true };
			// Wait briefly for the idle recap before freezing a decision.
			const now = Date.now();
			if (!row.recap && now - Date.parse(row.observedAt) < 15000) return { ...row, semanticPending: true };
			if (!work) return row;
			try {
				const stored = cache.lookup(work, now);
				if (stored === "failed") return { ...row, semanticFailed: true };
				if (stored === "pending") return { ...row, semanticPending: true };
				// Redaction can hide a direct question. Keep the rule's own attribution,
				// not a model label, when it wins over a generic next step.
				if (stored?.kind === "continue" && row.hint && row.hint.kind !== "resume") return row;
				if (stored) return { ...row, hint: stored };
				return { ...row, semanticPending: true, key: work.key };
			} catch { return { ...row, semanticFailed: true }; }
		});
	} finally { cache?.close(); }
}

// The Host has checked the pane and archive preferences. Recheck the backend
// generation, activity and tracking independently, including pending controls.
function stillIdle(state: string, job: Job, observedAt: string): boolean {
	try {
		const s = readBoardFile(join(state, "sessions", `${job.id}.json`), 4 * 1024 * 1024);
		if (!isRecord(s) || s.schema !== SESSION_SCHEMA || !isRecord(s.backend) || !isRecord(s.activity)
			|| s.sessionId !== job.id || s.sessionFile !== job.path || s.live !== true || s.tracking !== false
			|| (s.trackingMode !== undefined && s.trackingMode !== "basic")
			|| s.backend.kind !== "omp" || !Number.isInteger(job.pid) || job.pid <= 0 || s.backend.pid !== job.pid
			|| s.startedAt !== job.startedAt || s.turn !== job.turn || s.activity.since !== job.since
			|| s.activity.state !== job.activity || (job.activity !== "done" && job.activity !== "idle")
			|| typeof s.heartbeatAt !== "string" || existsSync(join(state, "control", `${job.id}.json`))) return false;
		const now = Date.now();
		const started = Date.parse(job.startedAt), since = Date.parse(job.since), observed = Date.parse(observedAt);
		const age = now - Date.parse(s.heartbeatAt);
		return age >= -5000 && age < 120000 && started <= now + 5000 && since <= now + 5000
			&& observed <= now + 5000 && (since <= started || observed >= since - 10000);
	} catch { return false; }
}

export async function dispatch({ requests, semantic, permit }: Batch, root: string, classify: typeof infer, resolve = smallModel) {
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
	const batch: Candidate[] = [];
	const jobs = new Map<Candidate["item"], Job>();
	const ids: string[] = [];
	for (const job of requests) {
		if (job.localOnly) continue;
		const { row, work } = snapshot(job, root, model);
		if (work && work.key === job.key && row.observedAt && stillIdle(semantic.state, job, row.observedAt)) {
			batch.push(work);
			jobs.set(work.item, job);
			ids.push(job.id);
		}
	}
	if (!batch.length) return ids;
	const cache = new Decisions(join(semantic.dir, "semantic.sqlite"));
	try {
		await cache.run(batch, items => {
			if (!permitted() || resolve(semantic) !== model) throw new Error("Stale classification");
			// Acquiring SQLite's write lease and resolving the role can both
			// block. Reopen only claimed turns and send only the fresh evidence.
			const current = items.map(item => {
				const job = jobs.get(item)!;
				const { row, work } = snapshot(job, root, model);
				if (!work || work.key !== job.key || !row.observedAt || !stillIdle(semantic.state, job, row.observedAt)) {
					throw new Error("Stale semantic evidence");
				}
				return work.item;
			});
			if (!permitted()) throw new Error("Classification cancelled");
			return classify(model, current, permitted, semantic);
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
