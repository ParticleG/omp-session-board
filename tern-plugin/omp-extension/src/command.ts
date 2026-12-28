// `command` columns: a shell command run in the session's folder with the
// column's source text on stdin; its output is the column's value.

import { type BoardConfig, DEFAULT_COMMAND_SHELL, windowsBuiltin } from "./config";

export const COMMAND_TIMEOUT_MS = 15_000;
export const COMMAND_OUTPUT_LIMIT = 64 * 1024;

export interface CommandResult {
	ok: boolean;
	text: string;
	error: string | null;
}

export type CommandRunner = typeof runCommand;

function cap(text: string): string {
	return text.length <= COMMAND_OUTPUT_LIMIT ? text : `${text.slice(0, COMMAND_OUTPUT_LIMIT)}\n… [output cut]`;
}

// Join a private Windows job before running user code. Only pwsh owns the
// non-inheritable handle; closing it on exit kills descendants holding pipes.
const windowsJob = `
try {
	if ($PSVersionTable.PSVersion -lt [semver]'7.2.0') { throw 'PowerShell 7.2+ required' }
	Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class ColumnJob {
	[DllImport("kernel32.dll", SetLastError = true)]
	static extern IntPtr CreateJobObjectW(IntPtr attributes, IntPtr name);
	[DllImport("kernel32.dll", SetLastError = true)]
	static extern bool SetInformationJobObject(IntPtr job, int kind, byte[] info, int size);
	[DllImport("kernel32.dll", SetLastError = true)]
	static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

	public static void Join() {
		var job = CreateJobObjectW(IntPtr.Zero, IntPtr.Zero);
		// JOBOBJECT_EXTENDED_LIMIT_INFORMATION: LimitFlags follows two LARGE_INTEGERs.
		var limits = new byte[IntPtr.Size == 8 ? 144 : 112];
		BitConverter.GetBytes(0x2000).CopyTo(limits, 16); // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
		if (job == IntPtr.Zero || !SetInformationJobObject(job, 9, limits, limits.Length)
				|| !AssignProcessToJobObject(job, new IntPtr(-1)))
			throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
	}
}
'@
	[ColumnJob]::Join()
} catch {
	[Console]::Error.WriteLine($_.Exception.Message)
	exit 1
}
`;

// Pass the sh program as data, never PowerShell syntax. Inherit the original
// stdin handle rather than decoding and re-encoding it through a PS pipeline.
const windowsSh = `
$ErrorActionPreference = 'Stop'
$sh = Get-Command sh.exe -CommandType Application -TotalCount 1 -ErrorAction SilentlyContinue
if (!$sh) { [Console]::Error.WriteLine('cannot start sh.exe: not found on PATH'); exit 1 }
$info = [Diagnostics.ProcessStartInfo]::new($sh.Source)
$info.UseShellExecute = $false
$info.ArgumentList.Add('-c')
$info.ArgumentList.Add($env:SB_COLUMN_SH)
$info.Environment.Remove('SB_COLUMN_SH') | Out-Null
$child = [Diagnostics.Process]::Start($info)
$child.WaitForExit()
exit $child.ExitCode
`;

const windows = process.platform === "win32";

export async function runCommand(
	command: string,
	cwd: string,
	stdin: string,
	timeoutMs = COMMAND_TIMEOUT_MS,
	config?: Pick<BoardConfig, "commandShell">,
): Promise<CommandResult> {
	let shell = config ? config.commandShell : DEFAULT_COMMAND_SHELL;
	if (shell === null) return { ok: false, text: "", error: "unknown commandShell; expected sh or pwsh" };
	if (shell === undefined) {
		// Configurations written before commandShell used sh on every OS.
		const builtin = windows ? windowsBuiltin(command) : undefined;
		shell = builtin === undefined ? "sh" : "pwsh";
		command = builtin ?? command;
	}
	const seconds = String(timeoutMs / 1000);
	const env: NodeJS.ProcessEnv = { ...process.env, GIT_OPTIONAL_LOCKS: "0", GIT_PAGER: "cat", PAGER: "cat", NO_COLOR: "1" };
	// GNU timeout owns a process group; on Windows the job above serves the same purpose.
	const args = windows ? [] : ["timeout", "-k", "2", seconds];
	if (windows || shell === "pwsh") {
		let script = windows ? windowsJob : "";
		if (shell === "sh") {
			env.SB_COLUMN_SH = command;
			script += windowsSh;
		} else {
			script += `[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
${command}
if (!$?) { if ($LASTEXITCODE) { exit $LASTEXITCODE }; exit 1 }`;
		}
		args.push(windows ? "pwsh.exe" : "pwsh", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script);
	} else {
		args.push("sh", "-c", command);
	}

	let proc;
	try {
		proc = Bun.spawn(args, { cwd, windowsHide: true, stdin: new Blob([stdin]), stdout: "pipe", stderr: "pipe", env });
	} catch (error) {
		return { ok: false, text: "", error: `cannot start ${args[0]}: ${error instanceof Error ? error.message : String(error)}` };
	}
	// Read while it runs, so a full pipe never blocks the command.
	const out = new Response(proc.stdout).text();
	const err = new Response(proc.stderr).text();
	let timedOut = false;
	const timer = windows ? setTimeout(() => {
		timedOut = true;
		proc.kill();
	}, timeoutMs) : undefined;
	const code = await proc.exited.finally(() => clearTimeout(timer));
	if (!windows) {
		timedOut = code === 124 || code === 137;
		// End background jobs still holding the pipes after the shell exited.
		try {
			process.kill(-proc.pid, "SIGKILL");
		} catch {
			// ESRCH: nothing left in the group.
		}
	}
	const [stdout, stderr] = await Promise.all([out, err]);
	const text = cap((windows ? stdout.replaceAll("\r\n", "\n") : stdout).trimEnd());
	if (!timedOut && code === 0) return { ok: true, text, error: null };
	const reason = timedOut ? `stopped after ${seconds}s` : `exit ${code}`;
	return { ok: false, text, error: `${reason}: ${stderr.trim().split(/\r?\n/).slice(-3).join(" ")}`.trim() };
}
