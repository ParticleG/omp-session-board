// `command` columns: a shell command run in the session's folder with the
// column's source text on stdin; its output is the column's value.

export const COMMAND_TIMEOUT_MS = 15_000;
export const COMMAND_OUTPUT_LIMIT = 64 * 1024;

export interface CommandResult {
	ok: boolean;
	text: string;
	error: string | null;
}

export type CommandRunner = (command: string, cwd: string, stdin: string) => Promise<CommandResult>;

function cap(text: string): string {
	return text.length <= COMMAND_OUTPUT_LIMIT ? text : `${text.slice(0, COMMAND_OUTPUT_LIMIT)}\n… [output cut]`;
}

export const runCommand = async (command: string, cwd: string, stdin: string, timeoutMs = COMMAND_TIMEOUT_MS): Promise<CommandResult> => {
	// GNU timeout leads its own process group and signals the whole group, so
	// pipelines and children of `sh` stop too; KILL follows 2 s later.
	const seconds = String(timeoutMs / 1000);
	const proc = Bun.spawn(["timeout", "-k", "2", seconds, "sh", "-c", command], {
		cwd,
		stdin: new Blob([stdin]),
		stdout: "pipe",
		stderr: "pipe",
		env: { ...process.env, GIT_OPTIONAL_LOCKS: "0", GIT_PAGER: "cat", PAGER: "cat", NO_COLOR: "1" },
	});
	// Read while it runs, so a full pipe never blocks the command.
	const out = new Response(proc.stdout).text();
	const err = new Response(proc.stderr).text();
	const code = await proc.exited;
	// Background jobs left behind still hold the pipes open; end the group so
	// the reads finish. What they already wrote stays readable.
	try {
		process.kill(-proc.pid, "SIGKILL");
	} catch {
		// ESRCH: nothing left in the group.
	}
	const [stdout, stderr] = await Promise.all([out, err]);
	if (code === 0) return { ok: true, text: cap(stdout.trimEnd()), error: null };
	const reason = code === 124 || code === 137 ? `stopped after ${seconds}s` : `exit ${code}`;
	return { ok: false, text: cap(stdout.trimEnd()), error: `${reason}: ${stderr.trim().split("\n").slice(-3).join(" ")}`.trim() };
};
