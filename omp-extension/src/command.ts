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

export const runCommand: CommandRunner = async (command, cwd, stdin) => {
	const proc = Bun.spawn(["sh", "-c", command], {
		cwd,
		stdin: new Blob([stdin]),
		stdout: "pipe",
		stderr: "pipe",
		env: { ...process.env, GIT_OPTIONAL_LOCKS: "0", GIT_PAGER: "cat", PAGER: "cat", NO_COLOR: "1" },
	});
	const timer = setTimeout(() => proc.kill(), COMMAND_TIMEOUT_MS);
	try {
		const [stdout, stderr, code] = await Promise.all([
			new Response(proc.stdout).text(),
			new Response(proc.stderr).text(),
			proc.exited,
		]);
		if (code === 0) return { ok: true, text: cap(stdout.trimEnd()), error: null };
		const reason = proc.signalCode ? `killed (${proc.signalCode}) after ${COMMAND_TIMEOUT_MS / 1000}s` : `exit ${code}`;
		return { ok: false, text: cap(stdout.trimEnd()), error: `${reason}: ${stderr.trim().split("\n").slice(-3).join(" ")}`.trim() };
	} finally {
		clearTimeout(timer);
	}
};
