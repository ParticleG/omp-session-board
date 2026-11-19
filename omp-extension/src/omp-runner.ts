// The column writer as an omp helper session: its own model, system prompt
// and file-backed conversation (so each update only carries the new delta
// and its history survives restarts), with omp's own compaction keeping that
// history inside the model's context window. No tools, extensions, MCP, LSP or
// context files: it only reads what the tracker sends.

import { isRecord } from "./guards";
import { WRITER_SYSTEM_PROMPT } from "./summary";
import type { ModelRunner } from "./tracker";

const THINKING_LEVELS: Record<string, true> = {
	off: true,
	minimal: true,
	low: true,
	medium: true,
	high: true,
	xhigh: true,
	max: true,
	auto: true,
};

/** `@smol:high` → `{ spec: "@smol", level: "high" }`; a suffix that is no level stays part of the spec. */
export function splitThinking(selector: string): { spec: string; level?: string } {
	const at = selector.lastIndexOf(":");
	if (at > 0) {
		const level = selector.slice(at + 1);
		if (THINKING_LEVELS[level]) return { spec: selector.slice(0, at), level };
	}
	return { spec: selector };
}

/** The parts of omp's extension context the runner needs. */
export interface RunnerHost {
	cwd: string;
	models: { resolve(spec: string): unknown };
	modelRegistry: unknown;
	/** The configured selector of a model role (`modelRoles.<role>`), when set. */
	roleSelector?: (role: string) => string | undefined;
}

interface ModelLike {
	provider: string;
	id: string;
}

function isModel(value: unknown): value is ModelLike {
	return isRecord(value) && typeof value.provider === "string" && typeof value.id === "string";
}

/**
 * The thinking level a selector asks for: its own suffix, else, for a role
 * (`@smol`), the suffix of the role's configured selector, following role
 * aliases (`tiny: "@smol"`) a few hops.
 */
export function selectorLevel(selector: string, roleSelector: RunnerHost["roleSelector"]): string | undefined {
	let current = selector;
	for (let hop = 0; hop < 4; hop++) {
		const { spec, level } = splitThinking(current);
		if (level) return level;
		if (!spec.startsWith("@") || !roleSelector) return undefined;
		const next = roleSelector(spec.slice(1));
		if (!next) return undefined;
		current = next;
	}
	return undefined;
}

/** Text and failure of the helper session's last assistant message. */
interface AssistantOutcome {
	stopReason?: string;
	errorMessage?: string;
}

export async function createOmpRunner(
	host: RunnerHost,
	selector: string,
	sessionId: string,
	writerFile: string,
	writersDir: string,
): Promise<ModelRunner> {
	// Dynamic: the module exists only inside the omp binary, and a static import would
	// stop `bun test` from loading this file's pure helpers.
	const sdk = await import("@oh-my-pi/pi-coding-agent");
	const { spec } = splitThinking(selector);
	const level = selectorLevel(selector, host.roleSelector);
	const model = host.models.resolve(spec);
	if (!isModel(model)) throw new Error(`no available model matches ${selector}`);
	const registry = host.modelRegistry as { authStorage: unknown }; // omp ModelRegistry: SDK docs name this field
	// suppressBreadcrumb: the terminal's `omp -c` must keep pointing at the user's session.
	const sessionManager = await sdk.SessionManager.open(writerFile, writersDir, undefined, {
		initialCwd: host.cwd,
		suppressBreadcrumb: true,
	});
	const { session } = await sdk.createAgentSession({
		cwd: host.cwd,
		authStorage: registry.authStorage,
		modelRegistry: host.modelRegistry,
		model,
		thinkingLevel: level,
		settings: sdk.Settings.isolated({ "compaction.enabled": true }),
		sessionManager,
		systemPrompt: WRITER_SYSTEM_PROMPT,
		toolNames: [],
		restrictToolNames: true,
		disableExtensionDiscovery: true,
		enableMCP: false,
		enableLsp: false,
		enableIrc: false,
		noContextFiles: true,
		hasUI: false,
		skipPythonPreflight: true,
		cacheWarming: false,
		bindProcessState: false,
		agentRegistry: new sdk.AgentRegistry(),
		agentId: `SessionBoard-${sessionId.slice(-8)}`,
		agentDisplayName: "session-board",
	});
	return {
		resolved: `${model.provider}/${model.id}`,
		async run(prompt: string): Promise<string> {
			await session.prompt(prompt, { expandPromptTemplates: false });
			await session.waitForIdle();
			const last: AssistantOutcome | undefined = session.getLastAssistantMessage();
			if (last?.stopReason === "error" || last?.stopReason === "aborted") {
				throw new Error(last.errorMessage || `writer turn ${last.stopReason}`);
			}
			const text = session.getLastAssistantText();
			if (!text) throw new Error("writer returned no text");
			return text;
		},
		async dispose(): Promise<void> {
			await session.dispose();
		},
	};
}
