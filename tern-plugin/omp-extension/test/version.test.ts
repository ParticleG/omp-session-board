import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";

// The Tern plugin's folder: it ships this extension in omp-extension/.
const plugin = path.resolve(import.meta.dir, "../..");

// A release bumps both manifests: Tern installs the plugin, `omp plugin link` its omp-extension/
// folder; the board shows the plugin's version, each session's state file the extension's.
test("both manifests carry the same version", () => {
	const version = /^version\s*=\s*"([^"]+)"/m.exec(fs.readFileSync(path.join(plugin, "plugin.toml"), "utf8"))?.[1];
	expect(version).toMatch(/^\d+\.\d+\.\d+/);
	const parsed: unknown = JSON.parse(fs.readFileSync(path.join(plugin, "omp-extension/package.json"), "utf8"));
	expect(typeof parsed === "object" && parsed !== null ? Reflect.get(parsed, "version") : undefined).toBe(version);
});
