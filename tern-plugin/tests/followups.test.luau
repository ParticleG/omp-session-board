--!strict
local i18n = require("./i18n_stub")
local board = require("../board")
local followups = require("../followups")
local settings = require("../settings")

local start = board.epoch("2026-12-21T10:00:00.000Z") :: number
local function iso(offset: number): string
	return os.date("!%Y-%m-%dT%H:%M:%S.000Z", start + offset) :: string
end
local function session(id: string, activity: string): board.Session
	return assert(board.parse({
		schema = board.SCHEMA, sessionId = id, sessionFile = "/sessions/" .. id .. ".jsonl",
		title = id, backend = { kind = "omp", pid = 1 }, live = true, startedAt = iso(-60), heartbeatAt = iso(0),
		activity = { state = activity, since = iso(0), message = "private-answer" }, turn = 0, tracking = false,
		tern = { pane = 7 },
	}))
end
local marks: { [string]: string } = {}
local prefs: board.Prefs = { archived = { hidden = true }, seen = {}, dismissed = marks }
local cfg: board.Settings = { keep_exited = true, idle_after_s = 120 }
local cache = followups.new()
local waiting, working, failed = session("wait", "waiting"), session("run", "working"), session("failed", "failed")
local s, tracked, gone = session("a", "done"), session("writer", "idle"), session("gone", "idle")
tracked.tracking, gone.live = true, false
local in_memory, mismatch = session("memory", "idle"), session("old", "idle")
in_memory.session_file, mismatch.source_activity = nil, "working"
local calls = 0
local localOnly = false
local pending: (any) -> () = function() error("no scan") end
local function tick(n: number, enabled: boolean?, worker: followups.Worker?): board.Model
	local list = { s, working, failed, waiting, tracked, session("hidden", "idle"), gone, in_memory, mismatch }
	for _, row in list do row.heartbeat = start + n end
	followups.sync(cache, list, prefs, enabled ~= false, start + n, function(requests, done)
		assert(#requests == 1 and requests[1].id == "a" and requests[1].path == s.session_file)
		calls += 1
		localOnly = requests[1].localOnly == true
		pending = done
	end, worker)
	return board.build(list, prefs, cfg, start + n)
end
local function answer(anchor: string, recap: boolean, at: number?, observed: number?): any
	return { { id = "a", observedAt = iso(observed or at or 0), recap = recap, hint = {
		anchor = anchor, at = iso(at or 0), historical = observed ~= nil,
		kind = "reply", reason = "A reply may be needed", recap = if recap then "private-recap" else nil,
		prediction = "private-draft", excerpt = "private-excerpt",
	} } }
end
local function card(model: board.Model): board.Card
	for _, group in model.groups do
		for _, c in group.cards do if c.session.id == "a" then return c end end
	end
	error("lost session")
end

local st = settings.new()
assert(settings.event(st, nil, { ev = "change", item = "native", value = "yes" }).kind == "none")
local reset = settings.event(st, nil, { ev = "change", item = "native" })
assert(reset.kind == "apply" and reset.value == nil)
assert(tick(0, false).counts.follow == 0 and calls == 0)
tick(0)
assert(tick(1).counts.follow == 0 and calls == 1)
pending(answer("abc", false))
local m = tick(2)
assert(m.counts.follow == 1 and m.counts.need == 1 and m.counts.working == 1)
assert(not card(m).ask and not card(m).attention and not s.hint and not s.tracking)
assert(m.counts.decide == 0 and m.counts.act == 0)
local hint = assert(card(m).session.hint)
assert(not (hint :: any).excerpt and hint.prediction == "private-draft")
local only = board.build({ card(m).session }, prefs, cfg, start + 2)
local summary = board.summary(only, nil)
assert(summary.text == "widget.count(count=1, group=groups.follow.legend)" and not summary.tone)
local function widget(model: board.Model, now: number, source: string)
	local visit, label, history = false, false, false
	for _, row in board.widget_card(model, nil, {}, {}, function(row) return row.id .. "-key" end, start + now) do
		if row.actions and row.id == "a" then visit = row.actions[1].id == "a-key" end
		if row.label == "follow.reply" then label = true end
		if row.label == source and row.text == hint.reason then history = true end
		assert(not string.find((row.text or "") .. (row.label or ""), "private-", 1, true))
	end
	assert(visit and label and history)
end
widget(only, 2, i18n.t("follow.source", { age = i18n.ago(start, start + 2) }))
marks.a = hint.revision
assert(card(tick(10)).group == "done" and calls == 1, "dismissal must not acknowledge a reply")
prefs.seen.a = s.since
assert(card(tick(12)).group == "idle" and calls == 2)
pending(answer("abc", true))
assert(card(tick(14)).group == "idle" and (card(tick(14)).session.hint :: board.Hint).recap == "private-recap")
marks[s.id] = nil
assert(card(tick(300)).group == "follow" and calls == 2, "reading or restoring is independent of a delayed recap")

local function stop(n: number)
	s.since, s.source_since, s.since_s = iso(n), iso(n), start + n
	tick(n)
end
marks.a = hint.revision
stop(301)
pending(answer("abc", true, 0, 301))
assert(card(tick(302)).group == "done", "a relay cannot undo dismissal")
marks[s.id] = nil
widget(tick(303), 303, i18n.t("follow.earlier", { age = i18n.ago(start, start + 303) }))
marks.a = hint.revision
s.backend_pid = 2
tick(304)
s.session_file = "/sessions/copy.jsonl"
tick(305)
pending(answer("wrong", true, 301))
assert(tick(306).counts.follow == 0)
pending(answer("new", true, 301))
assert(card(tick(307)).group == "follow", "a new answer supersedes the old dismissal")
s.activity = "working"
assert(tick(308).counts.follow == 0 and not next(cache.entries))
s.activity = "done"
stop(309)
pending(answer("old", true))
assert(tick(310).counts.follow == 0)
tick(321)
pending({ { id = "a" } })
local afterRetry = calls
assert(tick(322).counts.follow == 0 and calls == afterRetry)
stop(323)
pending(nil)
local count = calls
assert(tick(324).counts.follow == 0 and cache.unavailable and calls == count)
assert(tick(623).counts.follow == 0 and calls == count + 1)
tick(624, false)
pending(answer("off", true, 323))
assert(tick(625, false).counts.follow == 0 and not next(cache.entries))

-- A clean shutdown removes untracked board state, not the native answer.
followups.dismiss(marks, s.id, hint.revision)
assert(board.prune(prefs, { hidden = true }))
assert(not prefs.seen.a and prefs.archived.hidden)
s = session("a", "idle")
s.started_at, s.since, s.source_since, s.since_s = iso(630), iso(630), iso(630), start + 630
tick(630)
pending(answer("abc", true))
assert(card(tick(631)).group == "idle" and (card(tick(631)).session.hint :: board.Hint).historical)
marks[s.id] = nil

-- A late composer offer and a subsequent deletion both change the display
-- without any change to the session snapshot or activity timestamp.
local reads = calls
assert(tick(929).counts.follow == 1 and calls == reads)
tick(930)
assert(calls == reads + 1)
local late = answer("abc", true)
late[1].hint.prediction = "updated offer"
pending(late)
assert((card(tick(931)).session.hint :: board.Hint).prediction == "updated offer")
tick(1230)
assert(calls == reads + 2)
pending({ { id = "a", recap = false } })
assert(tick(1231).counts.follow == 0)
tick(1242)
pending({ { id = "a", recap = false } })
tick(1541)
assert(calls == reads + 3)
tick(1542)
pending(answer("replacement", true, 1542))
assert(tick(1543).counts.follow == 1)

for i = 1, 512 do marks[tostring(i)] = "answer:" .. iso(i) end
followups.dismiss(marks, "512", "new:" .. iso(513))
assert(marks["1"] and marks["512"] == "new:" .. iso(513))
followups.dismiss(marks, "other", hint.revision)
assert(not marks["1"] and marks["2"] and marks.other == hint.revision)

local bulk = {}
for i = 1, 68 do table.insert(bulk, session("item" .. i, "idle")) end
local sizes = {}
for i = 0, 2 do
	followups.sync(cache, bulk, prefs, true, start + i, function(requests, done)
		table.insert(sizes, #requests)
		local rows = {}
		for _, r in requests do table.insert(rows, { id = r.id, observedAt = iso(0), recap = true }) end
		done(rows)
	end)
end
assert(#sizes == 2 and sizes[1] == 64 and sizes[2] == 4)

local optIn = settings.event(st, nil, { ev = "change", item = "semantic", value = true })
assert(optIn.kind == "apply" and optIn.row == "semantic" and optIn.value == true)
assert(settings.event(st, nil, { ev = "change", item = "semantic", value = "true" }).kind == "none")
assert(settings.event(st, nil, { ev = "action", act = "row", value = "semantic" }).kind == "none")
local resetModel = settings.event(st, nil, { ev = "change", item = "semantic" })
assert(resetModel.kind == "apply" and resetModel.value == nil)

s = session("a", "done")
s.backend_pid, s.since, s.source_since, s.since_s = 2, iso(323), iso(323), start + 323
cache = followups.new()
local launched, cancelled = 0, 0
local finish: ({ string }?) -> () = function() error("no batch") end
local worker: followups.Worker = {
	model = "provider/small",
	run = function(jobs, done)
		assert(#jobs == 1 and jobs[1].id == "a" and jobs[1].key == string.rep("a", 64))
		assert(jobs[1].activity == "done" and jobs[1].since == iso(323) and jobs[1].pid == 2)
		launched += 1
		finish = done
	end,
	cancel = function() cancelled += 1 end,
}
local function analyze(n: number): board.Model
	return tick(n, true, worker)
end
local function decision(code: string): any
	local rows = answer("model", true, 323)
	rows[1].hint.semantic, rows[1].hint.code = true, code
	return rows
end
local queued = answer("model", true, 323)
queued[1].semanticPending, queued[1].key = true, string.rep("a", 64)
analyze(700)
pending(queued)
assert(launched == 0)
prefs.archived.a = true
analyze(701)
assert(launched == 0 and not cache.entries[s.id])
prefs.archived[s.id] = nil
analyze(702)
pending(queued)
local checking = card(analyze(703))
assert(checking.group == "follow" and checking.session.analysis == "pending" and launched == 1)
local reading = calls
analyze(706)
assert(calls == reading and launched == 1)
finish({ "a" })
analyze(707)
pending(decision("choice"))
local proposed = analyze(708)
local suggestion = card(proposed)
local result = assert(suggestion.session.hint)
assert(suggestion.group == "follow" and result.kind == "choice" and result.semantic and not suggestion.session.analysis)
assert(not suggestion.attention and not suggestion.ask and proposed.counts.act == 0 and proposed.counts.decide == 0)
assert(board.hint_source(result, start + 708) == i18n.t("follow.model_source", { age = i18n.ago(start + 323, start + 708) }))
marks.a = result.revision
assert(card(analyze(709)).group == "idle")
tick(710)
pending(answer("model", true, 323))
assert(card(tick(711)).group == "idle" and not (card(tick(711)).session.hint :: board.Hint).semantic)
marks[s.id] = nil

for _, code in { "waiting", "done", "handoff", "unclear" } do
	worker.model = "provider/" .. code
	analyze(720)
	pending(decision(code))
	local passive = card(analyze(721))
	local h = assert(passive.session.hint)
	assert(h.kind == code and h.passive and passive.group == "idle" and not passive.attention and not passive.ask)
end

worker.model = "provider/failed"
analyze(730)
local fallback = answer("rule", true, 323)
fallback[1].semanticFailed = true
fallback[1].resolvedModel = "provider/failed"
pending(fallback)
local beforeRetry = calls
local localHint = card(analyze(1029))
assert(localHint.group == "follow" and localHint.session.analysis == "unavailable" and calls == beforeRetry)
analyze(1030)
assert(not localOnly and calls == beforeRetry + 1)
fallback[1].resolvedModel = nil -- a transient lookup failure must not reset the budget
pending(fallback)
analyze(1330)
assert(localOnly and calls == beforeRetry + 2, "exhaustion must not stop local scans")
local reread = answer("changed", true, 323)
reread[1].resolvedModel = "provider/failed"
pending(reread)
assert((card(analyze(1331)).session.hint :: board.Hint).revision == "changed:" .. iso(323))
assert(calls == beforeRetry + 2)
analyze(1630)
assert(localOnly)
pending({ { id = "a", recap = false, resolvedModel = "provider/fixed" } })
assert(not card(analyze(1631)).session.hint, "a deleted log clears the old fallback")
assert(not localOnly and calls == beforeRetry + 4, "a live role change starts a new retry budget")
pending(decision("done"))

-- Missing preferences are an empty archive; a failed read is not. Invalidate
-- the queue before the model batch leaves the Host, even across multiple ticks.
assert(not board.preferences(true, nil, nil).unavailable)
assert(board.preferences(true, { archived = "invalid" }, nil).unavailable)
assert(board.preferences(true, { archived = { a = true } }, nil).archived.a)
worker.model = "provider/outage"
analyze(1700)
pending(queued)
local prior = prefs
prefs = board.preferences(false, "KV unavailable", nil)
local beforeOutage = calls
analyze(1701)
analyze(1702)
assert(launched == 1 and calls == beforeOutage and not next(cache.entries))
prefs = prior

worker.model = "provider/new"
analyze(2001)
tick(2002)
pending(queued)
tick(2003)
assert(launched == 1, "a callback from before opt-out must not dispatch")
pending(queued)
tick(2004)
assert(launched == 1 and not cache.entries.a.job)
analyze(2005)
pending(queued)
analyze(2006)
assert(launched == 2)
tick(2007, false)
finish({ "a" })
assert(cancelled == 1 and not next(cache.entries))
assert(tick(2008, false).counts.follow == 0 and launched == 2)

-- Model batches are host-wide and bounded independently of the 64-row reader.
-- Archive a queued session and opt out while the first batch is still active.
local pool = followups.new()
local batchSizes: { number } = {}
local batchWorker: followups.Worker = {
	model = "provider/batch", cancel = worker.cancel,
	run = function(jobs, done)
		table.insert(batchSizes, #jobs)
		finish = done
	end,
}
local function batchTick(n: number, enabled: boolean)
	local list = {}
	for i = 1, 12 do table.insert(list, session("bulk" .. i, "idle")) end
	followups.sync(pool, list, prefs, true, start + n, function(requests, done)
		local rows = {}
		for _, request in requests do
			table.insert(rows, { id = request.id, observedAt = iso(0), recap = true, semanticPending = enabled,
				key = if enabled then string.rep("b", 64) else nil })
		end
		done(rows)
	end, if enabled then batchWorker else nil)
end
batchTick(0, true)
batchTick(1, true)
prefs.archived.bulk12 = true
batchTick(2, true)
assert(#batchSizes == 1 and batchSizes[1] == 9 and not pool.entries.bulk12)
batchTick(3, false)
finish({ "bulk1" })
batchTick(4, false)
assert(#batchSizes == 1 and cancelled == 2 and not pool.entries.bulk1.analysis)
print("all passed")
