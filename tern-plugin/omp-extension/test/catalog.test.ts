import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { COLUMN_METHODS, COLUMN_SOURCES, COMMAND_TEMPLATES, DEFAULT_PRESETS, PROMPT_TEMPLATES } from "../src/config";

// The Tern plugin's catalogs (tern-plugin/locales) against the code that names their keys.
const plugin = path.resolve(import.meta.dir, "../..");
const LOCALES = ["en", "zh-Hans"];

function flatten(value: unknown, prefix: string, out: Map<string, string>): Map<string, string> {
	if (typeof value === "string") {
		out.set(prefix, value);
	} else if (value && typeof value === "object") {
		for (const [k, v] of Object.entries(value)) flatten(v, prefix ? `${prefix}.${k}` : k, out);
	}
	return out;
}

function catalog(locale: string): Map<string, string> {
	const text = fs.readFileSync(path.join(plugin, "locales", `${locale}.toml`), "utf8");
	return flatten(Bun.TOML.parse(text), "", new Map());
}

/** The argument names an ICU message uses; throws on unbalanced braces. */
function argumentsOf(message: string): Set<string> {
	const names = new Set<string>();
	let i = 0;
	const parseMessage = (inBranch: boolean): void => {
		while (i < message.length) {
			const c = message[i]!;
			if (c === "}") {
				if (!inBranch) throw new Error(`unbalanced } in ${JSON.stringify(message)}`);
				return;
			}
			if (c === "{") {
				i++;
				parseArgument();
			} else {
				i++;
			}
		}
		if (inBranch) throw new Error(`unclosed branch in ${JSON.stringify(message)}`);
	};
	const parseArgument = (): void => {
		const head = /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*([,}])/.exec(message.slice(i));
		if (!head) throw new Error(`bad argument at ${i} in ${JSON.stringify(message)}`);
		names.add(head[1]!);
		i += head[0].length;
		if (head[2] === "}") return;
		const kind = /^\s*(plural|select|selectordinal)\s*,/.exec(message.slice(i));
		if (!kind) throw new Error(`bad argument type at ${i} in ${JSON.stringify(message)}`);
		i += kind[0].length;
		for (;;) {
			const branch = /^\s*(=?[A-Za-z0-9_]+)\s*\{/.exec(message.slice(i));
			if (!branch) break;
			i += branch[0].length;
			parseMessage(true);
			i++; // the branch's }
		}
		const close = /^\s*\}/.exec(message.slice(i));
		if (!close) throw new Error(`unclosed argument in ${JSON.stringify(message)}`);
		i += close[0].length;
	};
	parseMessage(false);
	return names;
}

const catalogs = new Map(LOCALES.map(l => [l, catalog(l)]));
const en = catalogs.get("en")!;

test("every catalog has exactly the English keys", () => {
	for (const [locale, messages] of catalogs) {
		const missing = [...en.keys()].filter(k => !messages.has(k));
		const extra = [...messages.keys()].filter(k => !en.has(k));
		expect({ locale, missing, extra }).toEqual({ locale, missing: [], extra: [] });
	}
});

test("every message parses and uses the English message's arguments", () => {
	const wrong: string[] = [];
	for (const [key, message] of en) {
		const want = [...argumentsOf(message)].sort();
		for (const [locale, messages] of catalogs) {
			const other = messages.get(key);
			if (other === undefined) continue;
			const got = [...argumentsOf(other)].sort();
			if (got.join() !== want.join()) wrong.push(`${locale} ${key}: ${got.join()} vs ${want.join()}`);
		}
	}
	expect(wrong).toEqual([]);
});

test("every key the Luau code names exists", () => {
	const missing: string[] = [];
	for (const file of fs.readdirSync(plugin)) {
		if (!file.endsWith(".luau") || file === "tern.d.luau") continue;
		const source = fs.readFileSync(path.join(plugin, file), "utf8");
		// Literal keys only: `i18n.t("a.b")` or `i18n.t("a.b", args)`, not `i18n.t("a." .. id)`.
		for (const m of source.matchAll(/i18n\.t\(\s*"([^"]+)"\s*[,)]/g)) {
			if (!en.has(m[1]!)) missing.push(`${file}: ${m[1]}`);
		}
	}
	expect(missing).toEqual([]);
});

test("every built-in id has a name", () => {
	const board = fs.readFileSync(path.join(plugin, "board.luau"), "utf8");
	const groups = [...board.matchAll(/\{ id = "(\w+)", tone = /g)].map(m => m[1]!);
	expect(groups.length).toBeGreaterThan(0);
	const keys = [
		...DEFAULT_PRESETS.map(p => `presets.${p.id}`),
		...DEFAULT_PRESETS.flatMap(p => p.columns.map(c => `columns.${c.id}`)),
		...PROMPT_TEMPLATES.map(t => `templates.prompts.${t.id}`),
		...COMMAND_TEMPLATES.map(t => `templates.commands.${t.id}`),
		...COLUMN_METHODS.flatMap(m => [`methods.${m}.label`, `methods.${m}.detail`]),
		...COLUMN_SOURCES.flatMap(s => [`sources.${s}.label`, `sources.${s}.detail`]),
		...groups.flatMap(g => [`groups.${g}.title`, `groups.${g}.legend`]),
		"card.failed",
	];
	expect(keys.filter(k => !en.has(k))).toEqual([]);
});
