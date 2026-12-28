import { afterEach, beforeEach, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { runCommand } from "../src/command";
import { CONFIG_SCHEMA, defaultConfig, parseConfig, windowsBuiltin } from "../src/config";

const windows = process.platform === "win32";
let dir: string;
beforeEach(() => {
	dir = fs.mkdtempSync(path.join(os.tmpdir(), "sb-cmd-"));
});
afterEach(() => {
	fs.rmSync(dir, { recursive: true, force: true });
});

test("a new configuration runs in the session folder and reads UTF-8 stdin", async () => {
	fs.writeFileSync(`${dir}/marker`, "x");
	const command = windows
		? "[Console]::In.ReadToEnd().TrimEnd().ToUpperInvariant(); Get-ChildItem -Name"
		: "tr a-z A-Z; ls";
	const r = await runCommand(command, dir, "hello 世界\n", undefined, parseConfig(defaultConfig()));
	expect(r).toEqual({ ok: true, text: "HELLO 世界\nmarker", error: null });
});

test("a failing command reports its exit and stderr", async () => {
	const command = windows ? "'out'; [Console]::Error.WriteLine('boom'); exit 3" : "echo out; echo boom >&2; exit 3";
	const r = await runCommand(command, dir, "");
	expect(r).toEqual({ ok: false, text: "out", error: "exit 3: boom" });
});

test("failure to start in a missing folder is a command failure", async () => {
	const r = await runCommand("echo wrong", path.join(dir, "missing"), "");
	expect(r.ok).toBe(false);
	expect(r.text).toBe("");
	expect(r.error).toBeTruthy();
});

test("an unsupported commandShell never runs the command with a default interpreter", async () => {
	const config = parseConfig({ schema: CONFIG_SCHEMA, commandShell: "future" });
	const r = await runCommand("echo wrong", dir, "", undefined, config);
	expect(r.ok).toBe(false);
	expect(r.error).toContain("commandShell");
});

test("a pre-upgrade custom command still runs as sh or fails if sh is absent", async () => {
	const config = parseConfig({ schema: CONFIG_SCHEMA });
	const command = `IFS= read -r line; printf '%s\\n' '$HOME & "世界"' "$line"`;
	const r = await runCommand(command, dir, "input\n", undefined, config);
	if (windows && !Bun.which("sh.exe")) {
		expect(r.ok).toBe(false);
		expect(r.error).toContain("sh.exe");
	} else {
		expect(r).toEqual({ ok: true, text: '$HOME & "世界"\ninput', error: null });
	}
});

test.if(windows && !!Bun.which("sh.exe"))("legacy commands use only the first sh.exe on PATH", async () => {
	// Supply another match after the working shell, in a separate process so
	// the test never changes another runner's PATH.
	const other = path.join(dir, "second");
	fs.mkdirSync(other);
	fs.writeFileSync(path.join(other, "sh.exe"), "not an executable");
	const child = Bun.spawn([process.execPath, "-e", `
		import { runCommand } from ${JSON.stringify(new URL("../src/command.ts", import.meta.url).href)};
		console.log(JSON.stringify(await runCommand("printf first", process.cwd(), "", undefined, {})));
	`], {
		cwd: dir,
		env: { ...process.env, PATH: `${process.env.PATH};${other}` },
		stdout: "pipe",
		windowsHide: true,
	});
	expect(await new Response(child.stdout).json()).toEqual({ ok: true, text: "first", error: null });
	expect(await child.exited).toBe(0);
}, 10_000);

test.if(!windows)("a copied PowerShell config never falls back to sh on POSIX", async () => {
	const config = parseConfig({ schema: CONFIG_SCHEMA, commandShell: "pwsh" });
	const r = await runCommand("echo $PSVersionTable.PSVersion.Major", dir, "", undefined, config);
	if (Bun.which("pwsh")) {
		expect(r.ok).toBe(true);
		expect(Number(r.text)).toBeGreaterThanOrEqual(7);
	} else {
		expect(r.ok).toBe(false);
		expect(r.error).toContain("pwsh");
	}
});

test.if(windows)("a native exit code of 124 is not a Windows timeout", async () => {
	const r = await runCommand(`& "$PSHOME\\pwsh.exe" -NoProfile -NonInteractive -Command 'exit 124'`, dir, "");
	expect(r.ok).toBe(false);
	expect(r.error).toStartWith("exit 124:");
});

test("source templates select the last 20 lines and case-insensitive TODO lines", async () => {
	const lines = Array.from({ length: 21 }, (_, i) => `line ${i}`);
	lines[1] = "ToDo: 改动";
	const config = defaultConfig();
	for (const [id, text] of [["tail", lines.slice(1).join("\n")], ["grep_todo", lines[1]]] as const) {
		const command = config.templates.commands.find(t => t.id === id)!.command;
		expect(await runCommand(command, dir, lines.join("\n"), undefined, config)).toEqual({ ok: true, text, error: null });
	}
}, 10_000);

test("legacy Windows translation only recognizes whole built-ins, never modified shell text", () => {
	const legacy = parseConfig({ schema: CONFIG_SCHEMA });
	expect(legacy.templates.commands.find(t => t.id === "tail")?.command).toBe("tail -n 20");
	const config = parseConfig({ schema: CONFIG_SCHEMA, commandShell: "pwsh" });
	const grep = config.templates.commands.find(t => t.id === "grep_todo")!.command;
	expect(windowsBuiltin("grep -i 'todo' || true")).toBe(grep);
	expect(windowsBuiltin("grep -i 'todo' || true; echo $HOME")).toBeUndefined();
	expect(windowsBuiltin("tail -n 20 ")).toBeUndefined();
});

test.if(windows)("an unmodified sh template in an old config reads UTF-8 without sh", async () => {
	const config = parseConfig({ schema: CONFIG_SCHEMA });
	const r = await runCommand("grep -i 'todo' || true", dir, "skip\ntodo: 更新\n", undefined, config);
	expect(r).toEqual({ ok: true, text: "todo: 更新", error: null });
});

// A real child with inherited pipes, not a PowerShell job that pwsh cleans up itself.
const backgroundChild = windows
	? `$child = Start-Process "$PSHOME\\pwsh.exe" -NoNewWindow -PassThru -ArgumentList '-NoProfile -NonInteractive -Command Start-Sleep 30'; Set-Content child.pid $child.Id`
	: "sleep 30 & echo $! > child.pid";

function expectChildGone(): void {
	const pid = Number(fs.readFileSync(`${dir}/child.pid`, "utf8"));
	expect(pid).toBeGreaterThan(0);
	if (windows) {
		const ps = Bun.spawnSync(["pwsh.exe", "-NoProfile", "-NonInteractive", "-Command",
			`if (Get-Process -Id ${pid} -ErrorAction SilentlyContinue) { exit 1 }; exit 0`], { windowsHide: true });
		expect(ps.exitCode).toBe(0);
	} else {
		// An unreaped zombie is no longer running.
		const ps = Bun.spawnSync(["ps", "-p", String(pid), "-o", "stat="]);
		expect(ps.stdout.toString().trim()).toMatch(/^(Z.*)?$/);
	}
}

test("a command past the limit is stopped with its children", async () => {
	const started = Date.now();
	const seconds = windows ? 3 : 1;
	const r = await runCommand(`${backgroundChild}\n${windows ? "Start-Sleep" : "sleep"} 30`, dir, "", seconds * 1000);
	expect(r.ok).toBe(false);
	expect(r.error).toStartWith(`stopped after ${seconds}s`);
	expect(Date.now() - started).toBeLessThan(5000);
	expectChildGone();
}, 10_000);

test("a background job left running does not hold the result", async () => {
	const started = Date.now();
	const r = await runCommand(`echo hi; ${backgroundChild}`, dir, "", 10_000);
	expect(r).toEqual({ ok: true, text: "hi", error: null });
	expect(Date.now() - started).toBeLessThan(3000);
	expectChildGone();
}, 10_000);
