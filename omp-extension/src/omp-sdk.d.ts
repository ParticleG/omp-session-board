// The part of omp's package root the writer runner uses (docs: omp://sdk.md).
// omp provides the module at runtime; this package does not depend on it.
declare module "@oh-my-pi/pi-coding-agent" {
	interface HelperSession {
		prompt(text: string, options?: { expandPromptTemplates?: boolean }): Promise<boolean>;
		waitForIdle(): Promise<void>;
		getLastAssistantMessage(): { stopReason?: string; errorMessage?: string; provider?: string; model?: string } | undefined;
		getLastAssistantText(): string | undefined;
		/** Resolves once the last message's entry is in the session file's queue. */
		settleInFlightMessagePersistence(): Promise<void>;
		dispose(): Promise<void>;
	}
	interface HelperSessionManager {
		getLeafId(): string | null;
		getBranch(): { id: string }[];
		/** Moves the active branch past the entry, durably (omp's turn recovery uses it). */
		discardEntryDurably(entryId: string): Promise<void>;
		flush(): Promise<void>;
	}
	export function createAgentSession(options: Record<string, unknown>): Promise<{ session: HelperSession }>;
	export const SessionManager: {
		open(
			filePath: string,
			sessionDir?: string,
			storage?: unknown,
			options?: { initialCwd?: string; suppressBreadcrumb?: boolean },
		): Promise<HelperSessionManager>;
	};
	export const Settings: { isolated(overrides?: Record<string, unknown>): unknown };
	export class AgentRegistry {}
}

// Setting handles (docs: omp://extensions.md, "Runtime setting overrides").
declare module "@oh-my-pi/pi-coding-agent/config/registry" {
	export function lookup(id: string): { get(scope: unknown): unknown } | undefined;
}
