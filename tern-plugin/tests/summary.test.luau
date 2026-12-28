--!strict
-- luau tests/summary.test.luau
require("./i18n_stub")
local board = require("../board")
local summary = require("../summary")
local reminders = require("../reminders")

local now = board.epoch("2026-11-17T08:00:00.000Z") :: number
local function iso(seconds: number): string
	return os.date("!%Y-%m-%dT%H:%M:%S.000Z", now - seconds) :: string
end

local function session(id: string, activity: string, age: number, attention: string?): board.Session
	local row = board.parse({
		schema = board.SCHEMA, sessionId = id, title = "task " .. id,
		tracking = true, live = true, heartbeatAt = iso(1), tern = { pane = 7 },
		activity = { state = activity, since = iso(age), message = "Running **tests**\nprivate transcript", question = "Approve command?" },
		turn = 3, writer = { state = "idle", coveredTurn = 3 },
		columns = if attention then { {
			id = "attention", method = "prompt", status = "fresh", attention = true, attentionKind = attention,
			text = "Choose `one`", coversTurn = 3, updatedAt = iso(1),
		} } else {},
	}) :: board.Session
	row.location = "Workspace › 2"
	return row
end

local function tasks(s: board.Session, kinds: { string }): board.Session
	s.tasks, s.analysis = {}, "analyzed"
	for i, kind in kinds do
		table.insert(s.tasks, {
			id = "step" .. i, title = "Step " .. i, goal = "Private scope", next = "Next " .. i,
			status = kind, owner = "me", evidence = "Private record", delivered = {}, remaining = {},
			updatedAt = iso(40), revision = iso(40),
		})
	end
	return s
end

local prefs: board.Prefs = { archived = { hidden = true }, seen = {} }
local function model(list: { board.Session }): board.Model
	return board.build(list, prefs, { keep_exited = true, idle_after_s = 600 }, now)
end
local function build(list: { board.Session }, partial: boolean?): any
	return summary.build(model(list), now, "build-box", partial == true)
end

local exited = session("gone", "working", 80)
exited.live = false
local archived = session("hidden", "waiting", 10)
local empty = build({ archived, exited })
assert(empty.total == 0 and #empty.rows == 0)
local quiet = summary.native(empty, "7", true)
assert(quiet.text == "" and quiet.icon == "kanban" and quiet.command == "plugin.session-board.open")
assert(summary.native(empty).text == "build-box", "a Host-only widget must identify its source")
assert(summary.native(build({}, true)).text ~= summary.native(empty).text)

-- The user's three idle sessions: two handoffs and a report with no action.
local first, second = session("handoff", "done", 400, "act"), session("prototype", "idle", 30, "act")
local list = { first, second, session("report", "done", 20, "none") }
for i = 1, 4 do table.insert(list, session("run" .. i, "working", i)) end
local inbox = build(list)
assert(inbox.action == 2 and inbox.working == 4 and inbox.analyzed == 3 and inbox.total == 7)
assert(summary.native(inbox, "7", true).text == "widget.actions(count=2) · widget.running(count=4)")
prefs.seen.handoff = first.since
assert(build(list).action == 2, "reading a reply must not resolve a handoff")
local open = first.tasks[1]
prefs.taskMarks = { handoff = { [open.id] = { revision = open.revision, action = "resolve" } } }
assert(build(list).action == 1)
prefs.taskMarks = nil

local busy = tasks(session("busy", "working", 9), { "act", "review" })
local both = build({ busy })
assert(both.action == 1 and both.working == 1 and #both.rows == 1 and both.rows[1].reason == "Next 1")
local waiting = { session("run", "working", 5), session("choice", "done", 20, "decide"), session("step", "done", 14, "act") }
for n = 10, 1, -1 do table.insert(waiting, session("question" .. n, "waiting", n)) end
local urgent = build(waiting)
assert(urgent.total == 13 and urgent.action == 12 and #urgent.rows == 6)
assert(urgent.rows[1].id == "question1" and urgent.rows[1].since == iso(1) and urgent.rows[1].reason == "Approve command?")
assert(urgent.rows[5].id == "choice" and urgent.rows[5].reason == "Choose one" and urgent.rows[6].id == "step")
assert(urgent.rows[1].pane == nil and urgent.rows[1].session == nil and urgent.rows[1].columns == nil)
urgent.rows[5].key = "choice-key"
for _, row in summary.native(urgent).card :: { WidgetCardRow } do
	assert(not row.actions, "a Host-only fallback cannot acknowledge a client visit")
end
local native = summary.native(urgent, "8", false)
assert(native.tone == "warn" and string.find(native.text, "build-box", 1, true))
local found = false
for _, row in native.card :: { WidgetCardRow } do
	if row.actions and row.actions[1].id == "choice-key" then
		found = row.id == "8:choice" and row.tone == "warn"
	end
end
assert(found, "the click must carry a Host epoch and bound key, not a list index")
local crowded = table.clone(waiting)
table.insert(crowded, session("reply", "done", 4))
local preview = build(crowded)
for _, epoch in { "8", "" } do
	local card = summary.native(preview, if epoch == "" then nil else epoch, true).card :: { WidgetCardRow }
	local hidden = 0
	for _, row in card do
		if row.heading and row.id then
			hidden += 1
			local n = if row.text == "widget.action" then 6 else 1
			if epoch == "" then
				assert(not row.actions and string.find(row.label :: string, "hidden=" .. n, 1, true))
			else
				local more = (row.actions :: { WidgetCardButton })[1]
				assert(more.id == "open" and more.label == "widget.more(count=" .. n .. ")")
			end
		end
	end
	assert(hidden == 3 and #card <= 32, "fully hidden groups and partial groups must report the missing previews")
end
local detached = session("reused", "working", 5)
detached.location = nil
assert(not build({ detached }).rows[1].go, "a remembered pane is not a live destination")
local wide = session("renamed", "idle", 1, "act")
wide.title = "QQ: 调研社区探针与收集器部署方案"
local previewWide = build({ wide })
previewWide.rows[1].key = "bound"
local readable = summary.native(previewWide, "12", true).card :: { WidgetCardRow }
assert(readable[3].text == wide.title and readable[3].actions, "the card must get the full title before layout")
wide.title = "ENDP: " .. string.rep("设计", 80)
wide.location = "AstrBot Child › 3 · WHN #63 · " .. string.rep("头像", 90)
local placed = build({ wide })
placed.rows[1].key = "bound"
local navigating = summary.native(placed, "12", true, wide.id).card :: { WidgetCardRow }
assert(string.find(placed.rows[1].location, "WHN #63", 1, true) and not placed.rows[1].pane)
local heading = navigating[3].text :: string
assert(utf8.len(heading) and string.find(heading, "ENDP", 1, true) and string.sub(heading, -3) == "…")
assert(string.find(navigating[4].text :: string, "WHN #63", 1, true) and (navigating[3].actions :: { WidgetCardButton })[1].selected)
local longId = build({ session(string.rep("a", 61), "waiting", 1) })
longId.rows[1].key = "bound"
local overLimit = summary.native(longId, "100", true).card :: { WidgetCardRow }
assert(overLimit[3].text == longId.rows[1].title and not overLimit[3].actions and not overLimit[3].id)
local failure = session("broken", "failed", 2)
local alert = build({ busy, failure, tasks(session("unfinished", "idle", 2), { "continue" }) })
assert(alert.rows[1].group == "failed" and alert.rows[3].group == "continue" and alert.action == 1)
assert(summary.native(alert).tone == "error" and #(summary.native(alert).card :: { WidgetCardRow }) <= 32)

local running = session("run", "working", 60)
running.title = string.rep("研发", 500)
local activity = build({ session("idle", "idle", 50), session("old", "done", 40), running, session("latest", "done", 10) })
assert(activity.total == 4 and #activity.rows == 3 and activity.analyzed == 0)
assert(activity.rows[1].reason == activity.rows[1].status and activity.rows[1].age == "time.ago(age=ago:60)")
assert(alert.rows[1].reason == "widget.check_error", "a failure must not export the agent's last message")
assert(utf8.len(activity.rows[1].title) == 80 and activity.rows[2].id == "latest" and activity.rows[3].id == "old")
local anonymous = board.with_agents({}, {
	{ pane = 7, state = "working", since = now - 3, alert = false, message = "Running tests" },
}, { [7] = false }, now, true)[1]
local noGo = build({ anonymous, session(string.rep("s", 62), "working", 4) })
assert(noGo.rows[1].go == false and noGo.rows[1].reason == noGo.rows[1].status)
for _, row in summary.native(noGo).card :: { WidgetCardRow } do
	assert(not row.actions, "native action must neither trust a pane nor shorten an identity")
end

local sleeper = tasks(session("asleep", "idle", 60), { "review" })
sleeper.lifecycle = "sleeping"
local alone = session("quiet", "idle", 60)
alone.lifecycle = "sleeping"
local waking = tasks(session("waking", "idle", 60), { "continue" })
waking.lifecycle = "waking"
local uncertain = session("unknown", "idle", 60)
uncertain.lifecycle = "unknown"
local sleep = build({ sleeper, alone, waking, uncertain })
assert(sleep.action == 1 and sleep.unfinished == 1 and sleep.working == 0 and #sleep.rows == 4)
assert(sleep.rows[1].go and sleep.rows[1].wake and sleep.rows[1].reason == "Next 1")
for _, row in sleep.rows do
	if row.go then row.key = "wake-" .. row.id end
end
local states: { [string]: WidgetCardRow } = {}
for _, row in assert(summary.native(sleep, "3", true).card) do
	if row.text then states[row.text] = row end
end
assert(states["task asleep"].label == "browser.sleeping · widget.review")
assert(states["task quiet"].label == "browser.sleeping" and assert(states["task quiet"].actions)[1].label == "browser.wake")
assert(states["task waking"].label == "browser.waking · widget.continue" and not states["task waking"].actions)
assert(states["task unknown"].label == "browser.unknown_lifecycle" and not states["task unknown"].actions)
for _, row in assert(summary.native(sleep).card) do assert(not row.actions) end
alone.location = nil
local unavailable = build({ alone }).rows[1]
assert(not unavailable.go and not unavailable.wake and not unavailable.id)
table.insert(crowded, alone)
local packed = build(crowded)
assert(#packed.rows == 6 and packed.rows[6].id == "step" and #assert(summary.native(packed, "3", true).card) <= 32)

local state = reminders.new()
local function observe(sessions: { board.Session }, on: boolean, unreadable: { [string]: boolean }?)
	reminders.observe(state, model(sessions), now, on, on, unreadable)
end
local function take(token: string?, delay: number?): any
	return reminders.take(state, now + (delay or 0), token or "window")
end
observe({}, true)
local approval = tasks(session("blocked", "waiting", 1), { "decide" })
observe({ busy, approval }, true)
local notice = take("lost")
assert(#notice.notices == 2 and not notice.active["gone/step1"], "only non-blocking tasks trigger extra notifications")
assert(#take().notices == 0, "another window cannot claim the same event")
local retry = take("new", 6)
assert(#retry.notices == 2, "a lost response does not consume a notice")
reminders.ack(state, notice.claim)
assert(#take("renewed", 12).notices == 2, "a late receipt cannot consume another claim")
reminders.ack(state, "renewed")
assert(#take("later", 24).notices == 0)
approval.activity = "idle"
observe({ busy, approval }, true)
local deferred = take()
assert(#deferred.notices == 1 and deferred.notices[1].id == "blocked/step1", "approval defers an independent action")
reminders.ack(state, deferred.claim)
busy.tasks[1].updatedAt = iso(1)
observe({ busy }, true)
assert(#take().notices == 0, "a Writer heartbeat alone is not actionable")
busy.tasks[2].next = "Verify updated build"
observe({ busy }, true)
local changed = take()
assert(#changed.notices == 1 and changed.notices[1].body == "Verify updated build")
reminders.ack(state, changed.claim)
observe({}, true, { busy = true })
observe({ busy }, true)
assert(#take().notices == 0, "an incomplete poll must not re-arm all actions")
busy.tasks[2].next = "Don't announce this"
observe({ busy }, true)
busy.tasks[2].status = "completed"
observe({ busy }, true, { unrelated = true })
local withdrawn = take()
assert(not withdrawn.active["busy/step2"] and #withdrawn.notices == 0, "resolved notices survive neither partial reads nor active claims")
observe({ busy }, false)
observe({ busy }, true)
assert(#take().notices == 0, "enabling reminders must not replay old tasks")
observe({ first }, true)
local legacy = take()
assert(#legacy.notices == 1)
reminders.ack(state, legacy.claim)
local refreshing = session("handoff", "idle", 1)
refreshing.analysis = "running"
observe({ refreshing }, true)
observe({ first }, true)
assert(#take().notices == 0, "legacy columns missing during refresh do not cause repeat notifications")
observe({ first, busy }, true)
local stopped = session("busy", "idle", 1)
stopped.tracking, stopped.analysis = false, "untracked"
observe({ first, stopped }, true, { another = true })
assert(#take().notices == 0, "a stale notice must not disclose stopped content")
print("ok   native actions, coverage, bounded summaries and reminder lifecycle")
