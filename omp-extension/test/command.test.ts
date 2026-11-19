import { expect, test } from "bun:test";
import * as fs from "node:fs";
import { runCommand } from "../src/command";
import { tempDir } from "./helpers";

test("a command reads the source on stdin and runs in the session folder", async () => {
	const dir = tempDir("sb-cmd");
	fs.writeFileSync(`${dir}/marker`, "x");
	const r = await runCommand("tr a-z A-Z; ls", dir, "hello\n");
	expect(r).toEqual({ ok: true, text: "HELLO\nmarker", error: null });
});

test("a failing command reports its exit and stderr", async () => {
	const r = await runCommand("echo out; echo boom >&2; exit 3", tempDir("sb-cmd"), "");
	expect(r).toEqual({ ok: false, text: "out", error: "exit 3: boom" });
});

test("a command past the limit is stopped with its children", async () => {
	const dir = tempDir("sb-cmd");
	const started = Date.now();
	// The background child would outlive `sh` if only `sh` were killed.
	const r = await runCommand(`(sleep 30; touch ${dir}/late) & sleep 30`, dir, "", 1000);
	expect(r.ok).toBe(false);
	expect(r.error).toStartWith("stopped after 1s");
	expect(Date.now() - started).toBeLessThan(5000);
	const ps = Bun.spawnSync(["pgrep", "-f", `touch ${dir}/late`]);
	expect(ps.stdout.toString().trim()).toBe("");
});

test("a background job left running does not hold the result", async () => {
	const dir = tempDir("sb-cmd");
	const started = Date.now();
	// `sh` exits at once, so timeout exits too; the job still has the pipes.
	const r = await runCommand(`echo hi; (sleep 30; touch ${dir}/late) &`, dir, "", 10_000);
	expect(r).toEqual({ ok: true, text: "hi", error: null });
	expect(Date.now() - started).toBeLessThan(3000);
	const ps = Bun.spawnSync(["pgrep", "-f", `touch ${dir}/late`]);
	expect(ps.stdout.toString().trim()).toBe("");
});
