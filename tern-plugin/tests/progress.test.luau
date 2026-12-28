--!strict
require("./i18n_stub")
local board = require("../board")

local stamp = "2026-11-17T08:00:00.000Z"
local later = "2026-11-17T08:00:01.000Z"
local now = board.epoch(stamp) :: number
local settings: board.Settings = { keep_exited = true, idle_after_s = 120 }
local marks: { [string]: board.TaskMark } = {}
local prefs: board.Prefs = { archived = {}, seen = {}, taskMarks = { abc = marks } }
local function item(id: string, status: string): any
	return { id = id, title = id, status = status, owner = "me", next = "Review " .. id,
		goal = "Ship", remaining = { "Check" }, delivered = {}, evidence = "Review requested", updatedAt = stamp }
end
local raw: any = {
	schema = board.SCHEMA, sessionId = "abc", tracking = true, trackingMode = "full", live = true,
	heartbeatAt = stamp, activity = { state = "done", since = stamp }, writer = { state = "idle", coveredTurn = 0 },
	columns = { { id = "old", attention = true, status = "fresh", text = "Old?", coversTurn = 0, updatedAt = stamp } },
	tasks = { version = 1, updatedAt = stamp, items = { item("send", "act"), item("pick", "decide") } },
}
local function card(compact: boolean?, at: number?): board.Card
	local s = board.parse(raw, compact) :: board.Session
	local model = board.build({ s }, prefs, settings, at or now)
	for _, group in model.groups do
		if group.cards[1] then return group.cards[1] end
	end
	error("missing session")
end
local first = card(true)
assert(first.run == "done" and first.analysis == "analyzed" and first.tasks[1].id == "pick" and #first.tasks == 2)
assert(first.attention == "Review pick" and #first.session.columns == 0)
local revision = first.tasks[1].revision
local function mark(id: string, action: string)
	local fresh = card()
	for _, task in fresh.tasks do
		if task.id == id then
			marks[id] = assert(board.task_mark(fresh, id, task.revision, action, now))
			return
		end
	end
	error("missing task " .. id)
end
assert(not board.task_mark(first, "pick", later, "resolve", now))
assert(not board.task_mark(first, "other", revision, "resolve", now))
assert(not board.task_mark(first, "pick", revision, "delete", now))
mark("pick", "resolve")
local resolved = card()
assert(resolved.group == "act" and resolved.tasks[1].id == "send" and resolved.tasks[2].status == "completed")
assert(resolved.session.tasks[1].status == "decide", "an override mutated the source")
assert(not board.task_mark(resolved, "pick", revision, "reopen", now), "a stale client reopened a newer resolution")
assert(resolved.tasks[2].revision == card(true).tasks[2].revision and marks.pick.revision == stamp)
mark("pick", "reopen")
mark("pick", "resolve")
assert(not board.task_mark(card(), "pick", resolved.tasks[2].revision, "reopen", now), "a delayed reopen cannot undo a later resolution")
prefs.archived.abc = true
assert(not board.task_mark(card(), "send", revision, "resolve", now))
prefs.archived.abc = false
raw.live = false
assert(not board.task_mark(card(), "send", revision, "resolve", now))
raw.live = true
mark("send", "later")
assert(not board.task_mark(card(), "send", revision, "resolve", now), "a stale client overwrote a snooze")
raw.tasks.updatedAt = later
raw.heartbeatAt = "2026-11-17T09:00:00.000Z"
assert(card(true, now + 3599).tasks[1].status == "paused" and card(false, now + 3600).group == "act")
mark("send", "abandon")
mark("pick", "reopen")
assert(card().group == "decide" and card().tasks[2].status == "abandoned")
assert(card().tasks[1].owner == "me" and card().tasks[1].revision ~= revision and marks.pick.revision == stamp)
raw.tasks.items[1].updatedAt = later
assert(not card().tasks[2].manual and not board.task_mark(card(), "send", revision, "resolve", now))
raw.writer.state = "failed"
assert(card().analysis == "stale" and card().group == "decide", "failed refresh dropped open work")
raw.activity.state = "waiting"
assert(card().run == "waiting" and card().group == "need" and #card().tasks == 2)
raw.activity.state = "failed"
assert(card().run == "failed" and card().group == "failed")
raw.activity.state, raw.writer.state = "idle", "idle"
raw.tasks.items = { item("paused", "paused") }
mark("paused", "reopen")
assert(card().tasks[1].status == "continue" and card().tasks[1].owner == "agent")
raw.tasks.items = { item("finished", "completed") }
mark("finished", "reopen")
local reopened = card()
assert(reopened.group == "continue" and reopened.tasks[1].status == "continue" and reopened.tasks[1].owner == "agent")
mark("finished", "resolve")
assert(card().group == "idle", "resolving reopened work removes it from unfinished sessions")
raw.tasks.items = {}
assert(card().analysis == "analyzed" and #card().tasks == 0 and not card().ask, "legacy request leaked through an empty result")
for _, invalid in { { item("bad\nid", "act") }, { item("a", "act"), item("a", "review") }, { item("a", "done") } } do
	raw.tasks.items = invalid
	assert(card().analysis == "failed" and not card().ask)
end
raw.tasks = nil
raw.columns = {}
assert(card().analysis == "pending")
raw.writer.state = "running"
assert(card().analysis == "running")
raw.writer.state = "failed"
assert(card().analysis == "failed" and card().run == "idle")
raw.trackingMode = "basic"
assert(card().analysis == "untracked" and card().session.tracking_mode == "basic")
print("all passed")
