--!strict
local i18n = require("./i18n_stub")
local board = require("../board")
local followups = require("../followups")
local reminders = require("../reminders")
local summary = require("../summary")
local view = require("../view")

local start = board.epoch("2026-12-21T10:00:00.000Z") :: number
local function iso(offset: number): string
	return os.date("!%Y-%m-%dT%H:%M:%S.000Z", start + offset) :: string
end
local function session(id: string, activity: string): board.Session
	local s = assert(board.parse({
		schema = board.SCHEMA, sessionId = id, sessionFile = "/sessions/" .. id .. ".jsonl",
		title = id, backend = { kind = "omp", pid = 1 }, live = true, startedAt = iso(-60), heartbeatAt = iso(0),
		activity = { state = activity, since = iso(0), message = if id == "a" then "private-answer" else "status" }, turn = 0, tracking = false,
	}, true))
	s.location = "workspace › 1"
	return s
end
local p: board.Prefs = { archived = { hidden = true }, seen = {}, taskMarks = {} }
local cfg: board.Settings = { keep_exited = true, idle_after_s = 4 }
local cache = followups.new()
local waiting, working, failed = session("wait", "waiting"), session("run", "working"), session("failed", "failed")
local s, tracked, gone = session("a", "done"), session("writer", "idle"), session("gone", "idle")
tracked.tracking, gone.live = true, false
local calls = 0
local worker: followups.Worker? = nil
local localOnly = false
local pending: (any) -> () = function() error("no read") end
local function tick(n: number, enabled: boolean?): board.Model
	local list = { s, working, failed, waiting, tracked, session("hidden", "idle"), gone }
	for _, row in list do if not row.lifecycle then row.heartbeat = start + n end end
	followups.sync(cache, list, p, enabled ~= false, start + n, function(requests, done)
		assert(#requests == 1 and requests[1].id == "a" and requests[1].path == s.session_file)
		assert(requests[1].sleepingPane == (if s.lifecycle == "sleeping" then s.pane else nil))
		calls += 1
		localOnly = requests[1].localOnly == true
		pending = done
	end, worker)
	return board.build(list, p, cfg, start + n)
end
local function answer(anchor: string, recap: boolean, historical: boolean?): any
	return { { id = "a", observedAt = iso(0), recap = recap, hint = {
		anchor = anchor, at = iso(if historical then -7200 else 0), historical = historical,
		kind = "reply", reason = "Please reply", recap = "private-recap", prediction = "private-draft",
	} } }
end
local function card(model: board.Model): board.Card
	for _, group in model.groups do
		for _, c in group.cards do if c.session.id == "a" then return c end end
	end
	error("lost session")
end
local r = reminders.new()
reminders.observe(r, tick(0), start, true, true)
assert(tick(1).counts.follow == 0 and calls == 1)
pending(answer("abc", false))
local m = tick(2)
assert(m.counts.follow == 1 and m.counts.action == 1 and m.counts.working == 1 and m.counts.failed == 1)
assert(m.counts.analyzed == 0 and card(m).analysis == "untracked" and not card(m).ask and #s.tasks == 0)
reminders.observe(r, m, start + 2, true, true)
assert(#reminders.take(r, start + 2, "client").notices == 0)
local data = summary.build(m, start + 2, "local", false)
assert(data.follow == 1 and data.rows[3].id == "a" and data.rows[3].reason == "Please reply")
data.rows[3].key = "visit-key"
local widget = summary.native(data, "42", true)
assert(string.find(widget.text, "widget.follows(count=1)", 1, true))
local jump = false
for _, row in widget.card :: { WidgetCardRow } do
	if row.actions and row.actions[1].id == "visit-key" then jump = row.id == "42:a" end
	assert(not string.find(row.text or "", "private-", 1, true))
end
assert(jump)
p.seen.a = iso(0)
assert(card(tick(11)).group == "follow" and calls == 1)
local marks: { [string]: board.TaskMark } = {}
p.taskMarks = { a = marks }
local task = card(m).tasks[1]
marks.native = assert(board.task_mark(card(m), "native", task.revision, "resolve", start + 11))
assert(tick(12).counts.follow == 0 and calls == 2)
pending(answer("abc", true))
local closed = card(tick(14))
assert(closed.tasks[1].status == "completed" and closed.session.has_recap)
assert(not board.task_mark(closed, "native", task.revision, "reopen", start + 15))
marks.native = assert(board.task_mark(closed, "native", closed.tasks[1].revision, "reopen", start + 15))
assert(tick(300).counts.follow == 1 and calls == 2)
-- Resume and relays: only a changed source anchor supersedes a mark.
s.started_at, s.since, s.source_since, s.since_s = iso(300), iso(300), iso(300), start + 300
assert(tick(301).counts.follow == 0)
pending(answer("abc", true, true))
local old = card(tick(303))
assert(old.group == "follow" and old.tasks[1].historical and old.tasks[1].manual)
local earlier = summary.build(tick(304), start + 304, "local", false)
assert(earlier.rows[3].age == i18n.ago(start - 7200, start + 304))
earlier.rows[3].key = "earlier-key"
local rows = summary.native(earlier, "42", true).card :: { WidgetCardRow }
local history = false
for i, row in rows do
	if row.actions and row.actions[1].id == "earlier-key" then
		assert(row.label == "task_ui.follow_reply" and row.tone == "warn")
		history = rows[i + 1].label == "task_ui.follow_history" and rows[i + 1].text == s.location
	end
end
assert(history, "show the earlier turn beside its Tern location, not in the action label")
marks.native = assert(board.task_mark(old, "native", old.tasks[1].revision, "later", start + 305))
assert(tick(306).counts.follow == 0 and tick(3905).counts.follow == 1)
s.backend_pid = 2
tick(3906)
s.backend_pid = 3
tick(3907)
pending(answer("wrong", true))
assert(tick(3908).counts.follow == 0)
pending(answer("new", true))
assert(not card(tick(3909)).tasks[1].manual)
assert(tick(3910, false).counts.follow == 0 and not next(cache.entries))
-- A stale or torn log cannot revive a previous question on a newer stop.
s.since, s.source_since, s.since_s = iso(3911), iso(3911), start + 3911
tick(3911)
pending(answer("stale", true))
assert(tick(3913).counts.follow == 0)
tick(3923)
pending({ { id = "a" } })
local staleReads = calls
assert(tick(3924).counts.follow == 0 and calls == staleReads)
s.since, s.source_since, s.since_s = iso(0), iso(0), start
tick(3925)
pending(nil)
local count = calls
assert(tick(3926).counts.follow == 0 and cache.unavailable and calls == count)
assert(tick(4226).counts.follow == 0 and calls == count + 1)
tick(4227, false)
pending(answer("off", true))
assert(tick(4228, false).counts.follow == 0 and not next(cache.entries))

local function stop(at: number)
	s.since, s.source_since, s.since_s = iso(at), iso(at), start + at
	s.turn += 1
	tick(at)
end

local function result(kind: string, at: number): any
	local row = answer("answer" .. at, false)[1]
	row.observedAt, row.hint.at = iso(at), iso(at)
	row.hint.kind, row.hint.semantic = kind, true
	row.hint.reason = "Review the handoff"
	row.hint.excerpt = "private-edge"
	return row
end

-- A rule remains dismissible while the model runs. Its mark applies to
-- the same answer, not to every future request from this session.
local launched, cancelled = 0, 0
local finish: ({ string }?) -> () = function() error("no batch") end
local classifier: followups.Worker = {
	model = "provider/small",
	run = function(jobs, done)
		assert(#jobs == 1 and jobs[1].id == "a" and jobs[1].key == string.rep("a", 64))
		local job = jobs[1]
		assert(job.path == s.session_file)
		if s.lifecycle == "sleeping" then
			assert(job.sleepingPane == s.pane and job.sleepingPane ~= nil)
			assert(not job.pid and not job.startedAt and not job.since and not job.activity and job.turn == nil)
		else
			assert(job.sleepingPane == nil and job.activity == s.source_activity and job.since == s.source_since)
			assert(job.startedAt == s.started_at and job.turn == s.turn and job.pid == s.backend_pid)
		end
		launched += 1
		finish = done
	end,
	cancel = function() cancelled += 1 end,
}
worker = classifier
cfg.idle_after_s = 100
tracked.analysis = "analyzed"
stop(5000)
local queued = result("reply", 5000)
queued.semanticPending, queued.hint.semantic = true, nil
pending({ queued })
local queuedCalls = calls
local waitingModel = tick(5001)
assert(waitingModel.counts.follow == 1 and waitingModel.counts.semanticPending == 1 and waitingModel.counts.semantic == 0)
local provisional = card(waitingModel)
marks.native = assert(board.task_mark(provisional, "native", provisional.tasks[1].revision, "resolve", start + 5001))
assert(tick(5003).counts.follow == 0 and calls == queuedCalls)
tick(5004)
assert(calls == queuedCalls + 1)
pending({ result("act", 5000) })
local dismissed = card(tick(5005))
assert(dismissed.tasks[1].status == "completed" and dismissed.run == "done" and dismissed.group == "done")
marks.native = assert(board.task_mark(dismissed, "native", dismissed.tasks[1].revision, "reopen", start + 5005))
local advisory = tick(5006)
local action = card(advisory)
assert(action.group == "act" and action.run == "done" and not action.ask and not action.attention)
assert(action.analysis == "untracked" and action.tasks[1].owner == "me" and action.tasks[1].manual)
assert(advisory.counts.action == 2 and advisory.counts.analyzed == 1 and advisory.counts.semantic == 1)
assert(advisory.counts.semanticPending == 0 and advisory.counts.eligible == 1)
reminders.observe(r, advisory, start + 5006, true, true)
local delivery = reminders.take(r, start + 5006, "client")
assert(not next(delivery.active) and #delivery.notices == 0, "model suggestions must never become notifications")
local overview = summary.build(advisory, start + 5006, "local", false)
local suggested = overview.rows[3]
assert(suggested.id == "a" and suggested.semantic and suggested.group == "act" and suggested.reason == "Review the handoff")
local native = summary.native(overview, "42", true)
assert(string.find(native.text, "widget.actions(count=2)", 1, true) and string.find(native.text, "widget.running(count=1)", 1, true))
local body = native.card :: { WidgetCardRow }
assert(body[1].label == "widget.semantic(count=1, total=1)" and body[2].text == "widget.coverage(count=1, total=5)")
for _, item in body do assert(not string.find(item.text or "", "private-", 1, true)) end

local info: view.HeadInfo = { source = "local", model = "", model_label = "", model_options = {}, notices = {}, now = start + 5006, bundled = true }
local state: view.ViewState = { collapsed = {}, open = {}, initial = true }
local function page(): any
	local data = view.main(advisory, info, state, cfg)
	assert(data.semantic == 1 and data.analyzed == 1 and data.eligible == 1)
	for _, row in data.rows do if row.id == "a" then return row end end
	error("lost suggestion")
end
local closedRow = page()
assert(closedRow.semantic and closedRow.summary == suggested.reason and closedRow.nativeLease == "native:answer5000")
assert(not closedRow.preview.tasks[1].prediction and not closedRow.tasks[1].recap)
state.open.a = true
local detail = page().detail
assert(not detail.message and not detail.writer and detail.tasks[1].prediction == "private-draft")
assert(not detail.tasks[1].excerpt and not (cache.entries.a.hint :: any).excerpt)
p.seen.a = s.since
local seen = card(tick(5061))
assert(seen.group == "act" and seen.run == "idle" and calls == queuedCalls + 1, "a successful answer is not polled for recaps")

for index, kind in { "continue", "external", "completed", "unknown" } do
	local at = 5100 + index * 10
	stop(at)
	pending({ result(kind, at) })
	local current = tick(at + 1)
	local c = card(current)
	assert(c.tasks[1].status == kind and not c.tasks[1].manual and c.run == "done")
	assert(current.counts.action == 1 and current.counts.follow == 0 and current.counts.semantic == 1)
	local preview = summary.build(current, start + at + 1, "local", false)
	if kind == "continue" then
		assert(c.group == "continue" and preview.unfinished == 1 and c.tasks[1].owner == "agent")
		assert(string.find(summary.native(preview, "42", true).text, "widget.unfinished(count=1)", 1, true))
	else
		assert(c.group == "done" and preview.unfinished == 0, "progress cannot acknowledge an unread reply")
		if kind == "completed" then
			marks.native = assert(board.task_mark(c, "native", c.tasks[1].revision, "reopen", start + at + 1))
			local reopened = card(tick(at + 2))
			assert(reopened.group == "continue" and reopened.tasks[1].next == "")
		end
	end
end

-- A failed model cannot create a task on its own, and cannot requeue
-- indefinitely even if this turn never gets a recap.
stop(5200)
local fallback = result("reply", 5200)
fallback.semanticFailed, fallback.semanticFailure, fallback.hint.semantic = true, "role", nil
pending({ fallback })
local failedCalls = calls
local fallbackModel = tick(5201)
assert(fallbackModel.counts.semanticFailed == 1 and fallbackModel.counts.semantic == 0 and fallbackModel.counts.follow == 1)
assert(card(fallbackModel).session.semantic_failure == "role")
local fallbackData = summary.build(fallbackModel, start + 5201, "local", false)
local warning = false
for _, item in summary.native(fallbackData, "42", true).card :: { WidgetCardRow } do
	if item.text == "widget.fallback(count=1)" and item.tone == "warn" then warning = true end
end
assert(warning, "show the failed session count even when a local rule supplies a follow-up")
tick(5499)
assert(calls == failedCalls)
tick(5500)
assert(calls == failedCalls + 1)
fallback.hint, fallback.semanticFailure = nil, "private-model-message"
pending({ fallback })
local noHint = tick(5799)
assert(noHint.counts.semanticFailed == 1 and #card(noHint).tasks == 0 and calls == failedCalls + 1)
assert(card(noHint).session.semantic_failure == "model")
tick(5800)
assert(calls == failedCalls + 2 and localOnly)
local late = result("reply", 5200)
late.hint.semantic, late.recap, late.hint.prediction = nil, true, "updated draft"
pending({ late })
local refreshed = card(tick(5801))
assert(refreshed.group == "follow" and refreshed.tasks[1].prediction == "updated draft")
assert(refreshed.session.has_recap and refreshed.session.semantic == false and launched == 0)
assert(refreshed.session.semantic_failure == "model")

-- Neither a late inference from the previous generation nor a mismatched
-- non-historical answer returned with a fresh timestamp can take its place.
stop(6100)
stop(6110)
pending({ result("act", 6100) })
assert(tick(6111).counts.semantic == 0)
local mismatched = result("act", 6100)
mismatched.observedAt = iso(6110)
pending({ mismatched })
assert(#card(tick(6112)).tasks == 0)
stop(6200)
pending({ result("act", 6200) })
assert(tick(6201, false).counts.semantic == 0 and not next(cache.entries))

-- Revalidate complete, quiet stops even when the model already answered.
stop(6300)
local completed = result("completed", 6300)
completed.recap = true
pending({ completed })
local reads = calls
assert(tick(6599).counts.semantic == 1 and calls == reads)
tick(6600)
assert(calls == reads + 1 and not localOnly)
pending({ { id = "a", recap = false } })
assert(#card(tick(6601)).tasks == 0)
tick(6612)
pending({ { id = "a", recap = false } })
tick(6911)
assert(calls == reads + 2)
tick(6912)
pending({ result("act", 6300) })
assert(card(tick(6913)).group == "act")

-- Only a fresh Host tick can dispatch a queued answer. Archive, mode and
-- generation changes invalidate stale reads and revoke in-flight jobs.
local function queue(at: number)
	local row = result("reply", at)
	row.hint.semantic, row.semanticPending, row.key = nil, true, string.rep("a", 64)
	row.resolvedModel = "test/initial"
	pending({ row })
end
stop(7000)
queue(7000)
assert(launched == 0)
p.archived.a = true
tick(7001)
assert(launched == 0 and not cache.entries.a)
p.archived[s.id] = nil
tick(7002)
queue(7000)
assert(tick(7003).counts.semanticPending == 1 and launched == 1)
local before = calls
assert(tick(7006).counts.follow == 1 and calls == before)
finish({ "a" })
tick(7007)
pending({ result("act", 7000) })
assert(card(tick(7008)).group == "act")
stop(7010)
worker = nil
tick(7011)
queue(7010)
tick(7012)
queue(7010)
assert(tick(7013).counts.semanticPending == 0 and launched == 1)
worker = classifier
tick(7014)
queue(7010)
tick(7015)
assert(launched == 2)
stop(7020)
assert(cancelled == 1)
finish({ "a" })
queue(7020)
tick(7021)
assert(launched == 3)
tick(7022, false)
finish({ "a" })
assert(cancelled == 2 and not next(cache.entries))

-- A failed worker gets one retry. Even a scanner that keeps returning job
-- keys cannot restart it; local rules and deletion detection remain active.
stop(7100)
queue(7100)
tick(7101)
finish(nil)
local dispatchFailure = tick(7400)
assert(dispatchFailure.counts.semanticFailed == 1 and launched == 4)
assert(card(dispatchFailure).session.semantic_failure == "model" and card(dispatchFailure).group == "follow")
tick(7401)
assert(not localOnly)
queue(7100)
tick(7402)
assert(launched == 5)
finish(nil)
tick(7702)
assert(localOnly)
queue(7100)
assert(tick(7703).counts.follow == 1 and launched == 5)
tick(8002)
pending({ { id = "a", resolvedModel = "test/new" } })
assert(#card(tick(8003)).tasks == 0 and launched == 5)
assert(not localOnly, "a replacement role gets a fresh retry budget")
pending({ result("act", 7100) })

local retained: { [string]: { [string]: board.TaskMark } } = {}
for i = 1, 513 do
	followups.remember(retained, tostring(i), { revision = "native:" .. i, action = "resolved" }, i)
end
assert(not retained["1"] and followups.marked(retained["2"], 600))
assert(not followups.marked({ native = { revision = "native:x", action = "later", untilAt = 599 } }, 600))
assert(not followups.marked({ native = { revision = iso(1), action = "resolved" } }, 600))

local pool = followups.new()
local sizes, batches = {}, {}
local bulkWorker: followups.Worker = {
	model = "provider/batch", cancel = classifier.cancel,
	run = function(jobs, done)
		table.insert(batches, #jobs)
		finish = done
	end,
}
local function batchTick(n: number, enabled: boolean)
	local list = {}
	for i = 1, 68 do table.insert(list, session("bulk" .. i, "idle")) end
	local mismatch = session("mismatch", "idle")
	mismatch.source_activity = "working"
	table.insert(list, mismatch)
	followups.sync(pool, list, p, true, start + n, function(requests, done)
		table.insert(sizes, #requests)
		local rows = {}
		for _, request in requests do
			table.insert(rows, { id = request.id, observedAt = iso(0), recap = true, semanticPending = enabled,
				key = if enabled then string.rep("b", 64) else nil })
		end
		done(rows)
	end, if enabled then bulkWorker else nil)
end
batchTick(0, true)
batchTick(1, true)
p.archived.bulk12 = true
batchTick(2, true)
assert(#sizes == 2 and sizes[1] == 64 and sizes[2] == 4)
assert(#batches == 1 and batches[1] == 9 and not pool.entries.bulk12)
batchTick(3, false)
finish({ "bulk1" })
batchTick(4, false)
assert(#batches == 1 and cancelled == 3 and not pool.entries.bulk1.semantic)
-- A lifecycle label alone is not proof of a sleeping pane.
stop(8100)
queue(8100)
local previousLaunches, previousReads = launched, calls
s.lifecycle = "sleeping"
assert(#followups.project(cache, s, start + 8100).tasks == 0)
tick(8101)
assert(not cache.entries.a and launched == previousLaunches)
s.lifecycle = "waking"
tick(8102)
s.lifecycle = "unknown"
tick(8103)
assert(calls == previousReads and not cache.entries.a)

local function sleeper(snapshot: board.Session?): board.Session
	local owners = { [12] = { file = "/sessions/a.jsonl", sleeping = true } }
	return board.with_agents(if snapshot then { snapshot } else {}, {}, { [12] = "a" }, start + 8112,
		false, nil, nil, owners)[1]
end

-- Matching snapshot: keep the provisional rule visible, but revoke the
-- live lease and verify again before accepting any decision.
s.lifecycle, s.pane = nil, 12
stop(8110)
queue(8110)
tick(8111)
assert(launched == previousLaunches + 1)
local previousCancelled, beforeSleep = cancelled, calls
s.live = false
s = sleeper(s)
local warm = tick(8112)
assert(cancelled == previousCancelled + 1 and calls == beforeSleep + 1)
assert(card(warm).group == "follow" and warm.counts.semanticPending == 0)
finish({ "a" })
assert(tick(8113).counts.semantic == 0 and calls == beforeSleep + 1)
pending({ result("act", 8110) })
local function projected(at: number): board.Card
	local fresh = followups.project(cache, s, start + at)
	return card(board.build({ fresh }, p, cfg, start + at))
end
local sleepingAction = projected(8114)
assert(sleepingAction.group == "act" and sleepingAction.run == "idle" and not sleepingAction.ask)
marks.native = assert(board.task_mark(sleepingAction, "native", sleepingAction.tasks[1].revision, "resolve", start + 8114))

-- No snapshot, no PID, no start or heartbeat. Reconstruct the rule on a
-- cold Host and apply the existing mark by answer, not by feed timestamp.
cache, worker, s = followups.new(), nil, sleeper(nil)
assert(s.kind == "agent" and not s.started_at and not s.heartbeat and not s.backend_pid)
tick(8120)
local localRule = result("reply", 8110)
localRule.hint.semantic, localRule.recap = nil, true
pending({ localRule })
local restored = card(tick(8121))
assert(restored.tasks[1].manual and restored.tasks[1].status == "completed" and not restored.tasks[1].historical)
assert(not s.heartbeat and #s.tasks == 0)
local coldReads = calls
s.since, s.since_s = "new-feed-time", start + 8122
local stillClosed = projected(8122)
marks.native = assert(board.task_mark(stillClosed, "native", stillClosed.tasks[1].revision, "reopen", start + 8122))
assert(card(tick(8122)).group == "follow" and calls == coldReads)

-- A cached decision comes back through the scanner, not a new dispatch.
worker = classifier
assert(#card(tick(8123)).tasks == 0 and calls == coldReads + 1)
pending({ result("act", 8110) })
local cached = tick(8124)
assert(cached.counts.eligible == 1 and cached.counts.semantic == 1 and cached.counts.semanticPending == 0)
assert(card(cached).group == "act" and card(cached).tasks[1].manual and not card(cached).tasks[1].historical)
reminders.observe(r, cached, start + 8124, true, true)
assert(#reminders.take(r, start + 8124, "client").notices == 0)
assert(tick(8422).counts.semantic == 1 and calls == coldReads + 1 and launched == previousLaunches + 1)

-- A changed pane, file or identity cannot borrow a projected task.
local changed = table.clone(s)
changed.pane = 13
assert(#followups.project(cache, changed, start + 8422).tasks == 0)
changed.pane, changed.session_file = 12, "/other/a.jsonl"
assert(#followups.project(cache, changed, start + 8422).tasks == 0)
local rejected = {}
local overrides: { { [string]: any } } = {
	{ native_eligible = false }, { tracking = true }, { tracking_mode = "actions" },
	{ lifecycle = "waking" }, { lifecycle = "unknown" }, { pane = -1 }, { pane = 1.5 },
	{ omp_id = "different" }, { session_file = "relative.jsonl" }, { session_file = "/sessions/a.txt" },
}
for _, override in overrides do
	local invalid = table.clone(s)
	for k, v in override do (invalid :: any)[k] = v end
	assert(#followups.project(cache, invalid, start + 8422).tasks == 0)
	table.insert(rejected, invalid)
end
followups.sync(followups.new(), rejected, p, true, start + 8422, function() error("unverified sleep read") end, worker)

-- Quiet sleepers are revalidated on schedule. A torn/deleted log clears
-- the overlay; activation between scan and dispatch revokes the job.
tick(8423)
assert(calls == coldReads + 2)
pending({ { id = "a", recap = false } })
assert(#projected(8424).tasks == 0)
tick(8435)
queue(8110)
s.lifecycle = "waking"
tick(8436)
assert(not cache.entries.a and launched == previousLaunches + 1)
s.lifecycle = "sleeping"
tick(8437)
queue(8110)
assert(tick(8438).counts.semanticPending == 1 and launched == previousLaunches + 2)
s.lifecycle = "unknown"
tick(8439)
assert(cancelled == previousCancelled + 2 and not cache.entries.a)
finish({ "a" })
s.lifecycle = "sleeping"
tick(8440)
s.pane = 13
tick(8441)
queue(8110)
assert(#card(tick(8442)).tasks == 0 and launched == previousLaunches + 2)
queue(8110)
p.archived.a = true
tick(8443)
assert(not cache.entries.a and launched == previousLaunches + 2)
p.archived.a = false

-- Model permission changes invalidate a stale result without suppressing
-- rules. Failure codes clear on a successful retry.
tick(8450)
worker = nil
tick(8451)
pending({ result("act", 8110) })
assert(#card(tick(8452)).tasks == 0)
pending({ localRule })
assert(card(tick(8453)).group == "follow")
worker = classifier
tick(8454)
localRule.semanticFailed, localRule.semanticFailure = true, "cache"
pending({ localRule })
local fallbackSleep = projected(8455)
assert(fallbackSleep.group == "follow" and fallbackSleep.session.semantic_failure == "cache")
tick(8754)
pending({ result("act", 8110) })
assert(projected(8755).session.semantic and not projected(8755).session.semantic_failure)

-- A provider cooldown neither consumes nor restores the one paid retry.
tick(9054)
localRule.semanticFailure = "model"
pending({ localRule })
for _, at in { 9354, 9654 } do
	tick(at)
	assert(not localOnly)
	localRule.semanticFailure = "quota"
	pending({ localRule })
	local cooldown = projected(at + 1)
	assert(cooldown.group == "follow" and cooldown.session.semantic_failure == "quota")
	local coolingReads = calls
	tick(at + 299)
	assert(calls == coolingReads)
end
tick(9954)
assert(not localOnly)
localRule.semanticFailure = "response"
pending({ localRule })
tick(10254)
assert(localOnly)
pending({ localRule })
assert(projected(10255).group == "follow" and projected(10255).session.semantic_failure == "response")
p.unavailable = true
tick(10256)
assert(not cache.entries.a and #projected(10256).tasks == 0)
p.unavailable = nil
tick(10257)
tick(10258, false)
pending({ result("act", 8110) })
assert(not cache.entries.a and #projected(10259).tasks == 0)
print("all passed")
