--!strict
-- The UI VM has neither a locale preference nor the host catalog.
local i18n = require("./i18n")

local keys = {
	"tasks", "sessions", "task_search", "all_tasks", "priority", "mine", "choose", "no_tasks", "no_matches",
	"uncovered", "no_actions", "sessions_link", "manage", "live", "session", "run", "progress", "next_step",
	"tracking", "updated", "any", "groups", "not_detected", "manage_tracking", "previous", "next_item",
	"waiting", "working", "done", "idle", "failed", "exited",
	"task_filter", "writer_coverage", "follow", "follow_history", "follow_recent", "follow_source",
	"follow_local", "follow_recap", "follow_suggestion", "semantic", "semantic_coverage", "semantic_source",
	"semantic_unavailable", "semantic_pending", "semantic_role", "semantic_cache", "semantic_quota",
	"semantic_response", "semantic_identity", "semantic_stale",
	"untracked", "pending", "running", "analyzed", "analysis_failed", "stale", "stale_copy", "retry",
	"active", "continue", "decide", "act", "review", "external", "blocked", "paused", "completed", "abandoned", "unknown",
	"owner_me", "owner_agent", "owner_external", "owner_none", "goal", "delivery", "delivered", "remaining", "evidence", "legacy_progress",
	"first_analysis", "records", "messages", "git", "view_records", "go", "manual", "resolve", "later", "abandon",
	"reopen", "basic", "actions", "full", "track_actions", "track_full", "model_cost", "view_session", "more_actions",
}

local function all(): { [string]: string }
	local words: { [string]: string } = {}
	for _, key in keys do words[key] = i18n.t("task_ui." .. key) end
	return words
end

return { all = all }
