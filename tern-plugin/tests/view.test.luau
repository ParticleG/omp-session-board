--!strict
-- Run with luau tests/view.test.luau. Never needs a Tern window or a pane.
local i18n = require("./i18n_stub")
local board = require("../board")
local view = require("../view")

local time = "2026-11-17T08:00:00.000Z"
local now = board.epoch(time) :: number
local info: view.HeadInfo = {
	bundled = true,
	source = "test", model = "@smol", model_label = "@smol", model_options = {},
	notices = {}, now = now, home = "/home/test",
}
local settings: board.Settings = { keep_exited = true, idle_after_s = 1800 }
local prefs: board.Prefs = { archived = {}, seen = {} }
local state: view.ViewState = { collapsed = {}, open = {} }
local function session(id: string): board.Session
	local s = board.parse({
		schema = board.SCHEMA, sessionId = id, tracking = true, live = true, heartbeatAt = time,
		turn = 4, title = string.rep("会话", 100), cwd = "/home/test/work", sessionFile = "private-session-file",
		resume = { argv = { "private-argument" } }, writer = { state = "failed", lastError = "private-error" },
		activity = { state = "working", since = time }, columns = {
			{ id = "goal", status = "fresh", text = "检查迁移" .. string.rep("细节", 200) .. "private-tail" },
			{ id = "diffstat", method = "command", status = "fresh", text = "private-command-" .. id },
			{ id = "decided", method = "raw", status = "fresh", text = "", items = { { text = "private-item\n`cmd --flag`" } } },
			{ id = "waitingOnMe", attention = true, text = "**旧问题**", status = "fresh", coversTurn = 2, updatedAt = time },
		},
	})
	assert(s)
	return s
end

local a, b = session("a"), session("b")
a.location = "AstrBot Child › 3 · WHN #63"
info.destination = function(s: board.Session): string?
	return if s == a and s.location then s.session_file else nil
end
b.pane = 42
local model = board.build({ a, b }, prefs, settings, now)
local function checkPublic(value: any)
	if type(value) == "string" then
		assert(utf8.len(value), "cut inside a multibyte search term")
		assert(not string.find(value, "private-", 1, true), "closed session leaked a detail")
	elseif type(value) == "table" then
		for _, child in value do checkPublic(child) end
	end
end
for _, method in { "command", "raw" } do
	local confidential = assert(board.parse({
		schema = board.SCHEMA, sessionId = "custom", tracking = true, live = true, heartbeatAt = time,
		activity = { state = "idle", since = time }, turn = 0, writer = { state = "idle", coveredTurn = 0 },
		columns = { { id = "check", method = method, attention = true, text = "private-output\nprivate-more", status = "fresh", coversTurn = 0, updatedAt = time } },
	}))
	local custom = view.main(board.build({ confidential }, prefs, settings, now), info, state, settings)
	assert(custom.action == 1, "a custom attention column still requests action")
	checkPublic(custom)
end
local closed = view.main(model, info, state, settings)
checkPublic(closed)
assert(closed.nativeLeaves == nil and not closed.rows[1].detail)
assert(closed.rows[1].location == a.location and closed.rows[1].jump and not closed.rows[1].pane)
assert(not closed.rows[2].jump, "a saved pane without a current tab is not a destination")
local noFile = table.clone(info)
noFile.destination = function(_s: board.Session): string? return nil end
local readOnly = view.main(model, noFile, state, settings).rows[1]
assert(readOnly.location == a.location and not readOnly.jump, "keep an unverified row readable without a dead Go button")
assert(closed.rows[1].path == "~/work" and string.find(closed.rows[1].summary, "检查迁移", 1, true))

state.open.b = true
local open = view.main(model, info, state, settings)
checkPublic(open.rows[1])
local details = open.rows[2].detail
assert(open.rows[2].since == time and details.error == "private-error")
assert(details.columns[3].items[1].text == "private-item\n`cmd --flag`", "details preserve the entire multiline decision")
assert(details.columns[4].status == "stale" and not details.columns[4].highlight)
local md = open.nativeLeaves[details.columns[4].leaf]
assert(md.kind == "markdown" and md.text == "**旧问题**")
local cmd = open.nativeLeaves[details.columns[2].leaf]
assert(cmd.kind == "code" and cmd.text == "private-command-b")
for _, leaf in open.nativeLeaves do assert(leaf.text ~= "private-command-a") end

-- Expanding two sessions, moving one to another group, then closing the first
-- must never cross-wire the second card's native content or disclose a pane.
state.open.a = true
prefs.archived.a = true
local moved = view.main(board.build({ a, b }, prefs, settings, now), info, state, settings)
for _, row in moved.rows do
	assert(moved.nativeLeaves[row.detail.columns[2].leaf].text == "private-command-" .. row.id)
end
state.open.b = false
local last = view.main(board.build({ a, b }, prefs, settings, now), info, state, settings)
checkPublic(last.rows[1])
assert(last.rows[2].group == "archived" and last.nativeLeaves[last.rows[2].detail.columns[2].leaf].text == "private-command-a")
local transient = session("pane-only")
transient.tracking, transient.kind, transient.omp_id, transient.pane = false, "agent", nil, 22
local unverified = view.main(board.build({ transient }, prefs, settings, now), info, state, settings)
assert(not unverified.rows[1].jump, "a pane number alone cannot identify a safe jump")
do
	local raw: any = {
		schema = board.SCHEMA, sessionId = "progress", tracking = true, trackingMode = "full",
		live = true, heartbeatAt = time, activity = { state = "done", since = time },
		writer = { state = "idle", coveredTurn = 0, lastDelta = { entries = 3 } },
		messages = { items = {}, dropped = 0 },
		columns = { { id = "changes", method = "raw", source = "git", items = {}, status = "fresh" } },
		tasks = { version = 1, updatedAt = time, items = { {
			id = "check", title = "Review", status = "review", owner = "me", next = "Open the page",
			updatedAt = time, goal = "private-goal", delivered = { "private-work" },
			remaining = { "private-step" }, evidence = "private-source", hidden = "private-extra",
		} } },
	}
	local function page(): any
		return view.main(board.build({ board.parse(raw) :: board.Session }, prefs, settings, now), info, state, settings)
	end
	local preview = page()
	checkPublic(preview)
	local row = preview.rows[1]
	assert(row.run == "done" and row.analysis == "analyzed" and row.supportsTasks)
	assert(preview.action == 1 and preview.analyzed == 1 and preview.total == 1)
	assert(row.tasks[1].next == "Open the page" and row.tasks[1].age ~= "" and row.tasks[1].revision)
	state.initial = true
	local initial = page()
	assert(initial.rows[1].preview.tasks[1].evidence == "private-source" and not initial.rows[1].detail)
	assert(initial.nativeLeaves == nil and #initial.rows[1].preview.columns == 0 and not initial.rows[1].preview.message)
	state.open.progress = true
	local leased = page().rows[1].detail
	assert(leased.messageCount == 0 and leased.gitCount == 0 and leased.firstAnalysis and leased.trackingMode == "full")
	assert(leased.tasks[1].evidence == "private-source" and leased.tasks[1].hidden == nil)
	raw.columns[1].status = "failed"
	raw.writer.lastDelta.fromEntry = "older"
	raw.messages = { items = { { text = "private-message" } }, dropped = 2 }
	local nextDetail = page().rows[1].detail
	assert(nextDetail.messageCount == 3 and nextDetail.gitCount == nil and not nextDetail.firstAnalysis)
	raw.trackingMode = "actions"
	local actions = page().rows[1].detail
	assert(actions.trackingMode == "actions" and actions.messageCount == nil and #actions.columns == 0)
end

do
	local s = assert(board.parse({
		schema = board.SCHEMA, sessionId = "hint", title = "Compare storage options", tracking = false,
		live = true, heartbeatAt = time, activity = { state = "idle", since = time, message = "private-activity" },
	}))
	s.tasks = { {
		id = "native", status = "follow", owner = "none", title = "Choose an option", nativeKind = "choice",
		goal = "", delivered = {}, remaining = {}, evidence = "", next = "SQLite or Postgres?",
		revision = "answer42", updatedAt = "2026-11-17T07:50:00.000Z", historical = true,
		recap = "private-recap", prediction = "private-reply `example`",
	} }
	local lease: view.ViewState = { collapsed = {}, open = {} }
	local localPrefs: board.Prefs = { archived = {}, seen = {} }
	local function page(): any
		return view.main(board.build({ s }, localPrefs, settings, now), info, lease, settings)
	end
	local index = page()
	checkPublic(index)
	assert(index.follow == 1 and index.action == 0 and index.analyzed == 0)
	local row = index.rows[1]
	assert(row.group == "follow" and row.analysis == "untracked" and row.summary == "SQLite or Postgres?")
	assert(not row.supportsTasks and not row.jump and not row.keywords)
	assert(row.tasks[1].nativeKind == "choice" and row.tasks[1].historical)
	assert(row.updated == now - 600 and row.age == i18n.ago(now - 600, now) and row.tasks[1].age == row.age)
	local linked = table.clone(info)
	linked.destination = function(_s: board.Session): string? return "verified" end
	s.lifecycle = "sleeping"
	local function linkedRow(): any
		return view.main(board.build({ s }, localPrefs, settings, now), linked, lease, settings).rows[1]
	end
	assert(not linkedRow().jump, "wake requires a binding key as well as a destination")
	linked.wakeKey = function(_s: board.Session): string? return "bound" end
	local sleeping = linkedRow()
	assert(sleeping.wakeKey == "bound")
	assert(sleeping.lifecycle == "sleeping" and sleeping.jump and not sleeping.exited)
	assert(sleeping.tasks[1].status == "follow" and sleeping.tasks[1].revision == "answer42")
	assert(not page().rows[1].jump, "sleep alone is not a verified destination")
	s.lifecycle = "waking"
	local waking = linkedRow()
	assert(waking.lifecycle == "waking" and not waking.jump and not waking.wakeKey)
	s.lifecycle = "unknown"
	local unknown = linkedRow()
	assert(unknown.lifecycle == "unknown" and not unknown.jump and unknown.tasks[1].status == "follow")
	s.lifecycle = nil
	local normal = linkedRow()
	assert(normal.jump and not normal.wakeKey, "ordinary Go never carries a wake key")
	lease.initial = true
	local first = page()
	checkPublic(first)
	local preview = first.rows[1].preview
	assert(preview.tasks[1].next == "SQLite or Postgres?" and preview.tasks[1].revision == "answer42")
	assert(not preview.writer and not first.nativeLeaves)
	lease.open.hint = true
	local opened = page()
	local detail = opened.rows[1].detail
	assert(detail.tasks[1].recap == "private-recap" and detail.tasks[1].prediction == "private-reply `example`")
	assert(not opened.nativeLeaves and not opened.rows[1].preview)
	checkPublic(opened.rows[1].tasks)
	lease.open.hint = false
	localPrefs.taskMarks = { hint = { native = { action = "later", revision = "answer42", untilAt = now + 60 } } }
	local snoozed = page()
	checkPublic(snoozed)
	assert(snoozed.follow == 0 and snoozed.rows[1].preview.tasks[1].status == "paused")
	assert(snoozed.rows[1].tasks[1].nativeKind == "choice" and snoozed.rows[1].tasks[1].manual)
end

print("all passed")
