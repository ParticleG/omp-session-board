// The column writer as an omp helper session: its own model, system prompt
// and file-backed conversation (so each update only carries the new delta
// and its history survives restarts), with omp's own compaction keeping that
// history under the board's token limit and omp's own fallback chain moving to
// the fallback model when the writer model fails a request. No tools,
// extensions, MCP, LSP or context files: it only reads what the tracker sends.

import { isRecord } from "./guards";
import { WRITER_SYSTEM_PROMPT } from "./summary";
import type { ModelRunner, RunnerSpec } from "./tracker";

/**
 * omp's own retries inside one writer request. Few: a failed update is retried
 * later by the board (config `writerRetries`), and every in-request retry keeps
 * the update, and the session's next one, waiting.
 */
const REQUEST_RETRIES = 3;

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
	log: (message: string) => void;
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

/** The parts of the helper session's last assistant message the runner reads. */
interface AssistantOutcome {
	stopReason?: string;
	errorMessage?: string;
	provider?: string;
	model?: string;
}

/** `provider/id`, with the thinking level `selector` asks for: an omp fallback chain entry. */
function chainEntry(host: RunnerHost, selector: string): string | undefined {
	const model = host.models.resolve(splitThinking(selector).spec);
	if (!isModel(model)) return undefined;
	const level = selectorLevel(selector, host.roleSelector);
	return `${model.provider}/${model.id}${level ? `:${level}` : ""}`;
}

export async function createOmpRunner(
	host: RunnerHost,
	spec: RunnerSpec,
	sessionId: string,
	writerFile: string,
	writersDir: string,
): Promise<ModelRunner> {
	// Dynamic: the module exists only inside the omp binary, and a static import would
	// stop `bun test` from loading this file's pure helpers.
	const sdk = await import("@oh-my-pi/pi-coding-agent");
	const level = selectorLevel(spec.model, host.roleSelector);
	const model = host.models.resolve(splitThinking(spec.model).spec);
	if (!isModel(model)) throw new Error(`no available model matches ${spec.model}`);
	const primary = `${model.provider}/${model.id}`;
	const overrides: Record<string, unknown> = { "compaction.enabled": true, "retry.maxRetries": REQUEST_RETRIES };
	if (spec.historyTokens > 0) overrides["compaction.thresholdTokens"] = spec.historyTokens;
	if (spec.fallback) {
		const entry = chainEntry(host, spec.fallback);
		if (!entry) host.log(`the writer fallback ${spec.fallback} matches no available model; the writer runs without one`);
		else if (!entry.startsWith(`${primary}:`) && entry !== primary) overrides["retry.fallbackChains"] = { [primary]: [entry] };
	}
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
		settings: sdk.Settings.isolated(overrides),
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
	let resolved = primary;
	return {
		get resolved() {
			return resolved;
		},
		async run(prompt: string): Promise<string> {
			await session.prompt(prompt, { expandPromptTemplates: false });
			await session.waitForIdle();
			const last: AssistantOutcome | undefined = session.getLastAssistantMessage();
			if (last?.provider && last.model) resolved = `${last.provider}/${last.model}`;
			if (last?.stopReason === "error" || last?.stopReason === "aborted") {
				throw new Error(last.errorMessage || `writer turn ${last.stopReason}`);
			}
			const text = session.getLastAssistantText();
			if (!text) throw new Error("writer returned no text");
			return text;
		},
		checkpoint(): string | null {
			return sessionManager.getLeafId();
		},
		async rollback(checkpoint: string | null): Promise<void> {
			// The failed turn's last entry is written on a promise of its own: wait for it,
			// or it lands after the discard, on the new branch.
			await session.settleInFlightMessagePersistence();
			await sessionManager.flush();
			const branch = sessionManager.getBranch();
			const at = checkpoint === null ? 0 : branch.findIndex(e => e.id === checkpoint) + 1;
			// A checkpoint no longer on the branch: nothing this runner can tell apart.
			if (checkpoint !== null && at === 0) return;
			const first = branch[at];
			// omp moves the branch past the entry, durably; the subtree stays in the file off-branch.
			if (first) await sessionManager.discardEntryDurably(first.id);
		},
		async dispose(): Promise<void> {
			await session.dispose();
		},
	};
}
