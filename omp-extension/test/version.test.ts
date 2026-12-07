import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";

const root = path.resolve(import.meta.dir, "../..");

function packageVersion(file: string): unknown {
	const parsed: unknown = JSON.parse(fs.readFileSync(path.join(root, file), "utf8"));
	return typeof parsed === "object" && parsed !== null ? Reflect.get(parsed, "version") : undefined;
}

// A release bumps every manifest: omp installs the root package, `omp plugin link`
// the extension's, Tern the plugin's; the board shows the plugin's.
test("every manifest carries the same version", () => {
	const plugin = /^version\s*=\s*"([^"]+)"/m.exec(fs.readFileSync(path.join(root, "tern-plugin/plugin.toml"), "utf8"))?.[1];
	expect(plugin).toMatch(/^\d+\.\d+\.\d+/);
	expect(packageVersion("package.json")).toBe(plugin);
	expect(packageVersion("omp-extension/package.json")).toBe(plugin);
});
