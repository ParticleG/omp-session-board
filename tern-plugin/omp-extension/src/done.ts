// The `git` column source: commits and changed files since tracking started,
// read from git. Deterministic; no model involved.

export interface DoneCommit {
	sha: string;
	subject: string;
}

export interface DoneFile {
	path: string;
	status: string;
}

export interface Done {
	updatedAt: string | null;
	repo: string | null;
	baseline: string | null;
	head: string | null;
	commits: DoneCommit[];
	files: DoneFile[];
	error: string | null;
}

/** Git's empty tree: the baseline of a repository that had no commit when tracking started. */
export const EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";

/** Untracked files present when tracking started are not this session's work. */
export const BASELINE_UNTRACKED_LIMIT = 2000;

export interface GitResult {
	code: number;
	stdout: string;
	stderr: string;
}

export type GitRunner = (args: string[], cwd: string) => Promise<GitResult>;

export const runGit: GitRunner = async (args, cwd) => {
	const proc = Bun.spawn(["git", "-c", "core.quotepath=off", ...args], {
		cwd,
		stdout: "pipe",
		stderr: "pipe",
		stdin: "ignore",
		env: { ...process.env, GIT_OPTIONAL_LOCKS: "0", LC_ALL: "C" },
	});
	const [stdout, stderr, code] = await Promise.all([
		new Response(proc.stdout).text(),
		new Response(proc.stderr).text(),
		proc.exited,
	]);
	return { code, stdout, stderr };
};

export interface Baseline {
	/** Repository root, or null outside a repository. */
	repo: string | null;
	/** HEAD when tracking started; null for a repository without commits. */
	head: string | null;
	/**
	 * Commit holding the tracked files' staged and unstaged edits at that moment
	 * (`git stash create`), or null for a clean tree. Edits made before tracking
	 * started are not this session's work, so files are compared with it.
	 */
	snapshot: string | null;
	/** Untracked paths (repo-relative) at that moment. */
	untracked: string[];
}

async function headOf(git: GitRunner, repo: string): Promise<string | null> {
	const r = await git(["rev-parse", "--verify", "--quiet", "HEAD"], repo);
	return r.code === 0 ? r.stdout.trim() : null;
}

export async function repoOf(git: GitRunner, cwd: string): Promise<string | null> {
	const r = await git(["rev-parse", "--show-toplevel"], cwd);
	return r.code === 0 ? r.stdout.trim() : null;
}

function splitZ(text: string): string[] {
	const parts = text.split("\0");
	if (parts.at(-1) === "") parts.pop();
	return parts;
}

async function untrackedOf(git: GitRunner, repo: string): Promise<string[]> {
	const r = await git(["ls-files", "--others", "--exclude-standard", "-z"], repo);
	return r.code === 0 ? splitZ(r.stdout) : [];
}

export async function captureBaseline(cwd: string, git: GitRunner = runGit): Promise<Baseline> {
	const repo = await repoOf(git, cwd);
	if (repo === null) return { repo: null, head: null, snapshot: null, untracked: [] };
	const [head, untracked] = await Promise.all([headOf(git, repo), untrackedOf(git, repo)]);
	// Writes a dangling commit object only; refs, index and worktree stay untouched.
	const stash = head === null ? null : await git(["stash", "create"], repo);
	const snapshot = stash && stash.code === 0 && stash.stdout.trim() !== "" ? stash.stdout.trim() : null;
	return { repo, head, snapshot, untracked: untracked.slice(0, BASELINE_UNTRACKED_LIMIT) };
}

/** Parses `git log --format=%H%x1f%s%x1e` output. */
export function parseLog(text: string): DoneCommit[] {
	const commits: DoneCommit[] = [];
	for (const record of text.split("\x1e")) {
		const line = record.replace(/^\n+/, "");
		if (line === "") continue;
		const sep = line.indexOf("\x1f");
		if (sep < 0) continue;
		commits.push({ sha: line.slice(0, sep), subject: line.slice(sep + 1).trimEnd() });
	}
	return commits;
}

/** Parses `git diff --name-status -z` output; renames and copies report the new path. */
export function parseNameStatus(text: string): DoneFile[] {
	const parts = splitZ(text);
	const files: DoneFile[] = [];
	for (let i = 0; i < parts.length; ) {
		const status = parts[i++];
		if (status === undefined) break;
		const code = status[0];
		if (code === "R" || code === "C") {
			const to = parts[i + 1];
			i += 2;
			if (to) files.push({ path: to, status });
		} else {
			const file = parts[i++];
			if (file) files.push({ path: file, status });
		}
	}
	return files;
}

/**
 * Commits made since `baseline.head`, and files that differ from the tree at
 * baseline (staged, unstaged and committed edits since), plus files that
 * became untracked since then.
 */
export async function collectDone(baseline: Baseline, now: string, git: GitRunner = runGit): Promise<Done> {
	const done: Done = {
		updatedAt: now,
		repo: baseline.repo,
		baseline: baseline.head,
		head: null,
		commits: [],
		files: [],
		error: null,
	};
	if (baseline.repo === null) {
		done.error = "not a git repository";
		return done;
	}
	const repo = baseline.repo;
	done.head = await headOf(git, repo);
	const base = baseline.head ?? EMPTY_TREE;

	if (done.head !== null) {
		const range = baseline.head === null ? [done.head] : [`${baseline.head}..${done.head}`];
		const log = await git(["log", "--format=%H%x1f%s%x1e", ...range], repo);
		if (log.code !== 0) {
			done.error = log.stderr.trim() || `git log exited ${log.code}`;
			return done;
		}
		done.commits = parseLog(log.stdout);
	}

	const diffFrom = (from: string) => git(["diff", "--name-status", "-z", "--find-renames", from], repo);
	let diff = await diffFrom(baseline.snapshot ?? base);
	// The snapshot is an unreferenced commit that `git gc` eventually prunes; then
	// pre-existing edits can no longer be told apart and HEAD at baseline is the best base left.
	if (diff.code !== 0 && baseline.snapshot !== null) diff = await diffFrom(base);
	if (diff.code !== 0) {
		done.error = diff.stderr.trim() || `git diff exited ${diff.code}`;
		return done;
	}
	const files = parseNameStatus(diff.stdout);
	const before = new Set(baseline.untracked);
	for (const file of await untrackedOf(git, repo)) {
		if (!before.has(file)) files.push({ path: file, status: "??" });
	}
	files.sort((a, b) => a.path.localeCompare(b.path));
	done.files = files;
	return done;
}
