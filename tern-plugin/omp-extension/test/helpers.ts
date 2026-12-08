import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import Ajv2020 from "ajv/dist/2020";
import addFormats from "ajv-formats";
import type { Entry } from "../src/delta";

const schemaPath = path.join(import.meta.dir, "..", "..", "..", "schema", "session.v2.schema.json");
const ajv = new Ajv2020({ allErrors: true, strict: true });
addFormats(ajv);
export const validateSession = ajv.compile(JSON.parse(fs.readFileSync(schemaPath, "utf8")));

export function schemaErrors(value: unknown): string[] {
	return validateSession(value) ? [] : (validateSession.errors ?? []).map(e => `${e.instancePath} ${e.message}`);
}

export function tempDir(prefix: string): string {
	return fs.mkdtempSync(path.join(os.tmpdir(), `${prefix}-`));
}

let seq = 0;
export function user(text: string): Entry {
	return { type: "message", id: `e${++seq}`, message: { role: "user", content: [{ type: "text", text }] } };
}
export function assistant(text: string): Entry {
	return { type: "message", id: `e${++seq}`, message: { role: "assistant", content: [{ type: "text", text }] } };
}

export function git(cwd: string, ...args: string[]): string {
	const r = Bun.spawnSync(["git", ...args], {
		cwd,
		env: {
			...process.env,
			GIT_AUTHOR_NAME: "t",
			GIT_AUTHOR_EMAIL: "t@example.com",
			GIT_COMMITTER_NAME: "t",
			GIT_COMMITTER_EMAIL: "t@example.com",
		},
	});
	if (r.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr.toString()}`);
	return r.stdout.toString();
}
