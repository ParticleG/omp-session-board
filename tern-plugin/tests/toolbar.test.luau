--!strict
-- Exercise the Window callbacks with real board projections but no daemon or network.
require("./i18n_stub")
local board = require("../board")
local navigation = require("../navigation")
local summary = require("../summary")
local toolbar = require("../toolbar")
local version = navigation.VERSION
local iso = "2026-12-27T06:23:00.000Z"
local now = board.epoch(iso) :: number
type Lifecycle = board.Lifecycle
local function data(name: string, count: number, kind: string, lifecycle: Lifecycle?): any
	local list: { board.Session } = {}
	for n = 1, count do
		local id = if n == 1 then "aa-bb" else "bb-" .. n
		local row = assert(board.parse({
			schema = board.SCHEMA, sessionId = id, title = name .. " session " .. n, live = true,
			heartbeatAt = iso, activity = { state = kind, since = iso, question = "Which edition?", message = "private transcript" },
			tracking = false, turn = 1,
		}))
		row.location = name .. " > 1"
		row.pane, row.lifecycle = 3, lifecycle
		table.insert(list, row)
	end
	local model = board.build(list, { seen = {}, archived = {} }, { keep_exited = true, idle_after_s = 600 }, now)
	local d = summary.build(model, now, name, false)
	for _, row in d.rows do
		if row.go then row.key = (if row.wake then "sleep-" else "key-") .. row.id end
	end
	return d
end

local function field(card: { WidgetCardRow }, text: string): WidgetCardRow
	for _, row in card do if row.text == text then return row end end
	error("missing row " .. text)
end
local function button(card: { WidgetCardRow }, text: string): WidgetActionEvent
	local row = field(card, text)
	return { row = assert(row.id), widget = "board", act = assert(row.actions)[1].id }
end
local function has(card: { WidgetCardRow }, text: string): boolean
	for _, row in card do if row.text == text then return true end end
	return false
end
local function source(n: number, count: number): summary.Source
	local label = "host" .. n
	return { id = n, here = n == 1, name = label, connection = "connected", data = data(label, count, "waiting"),
		status = "ready", epoch = tostring(n), pending = false, retryAt = 0 }
end
local crowd = { source(1, 20), source(2, 1) }
local crowded = summary.aggregate(crowd, 1)
local card = assert(crowded.card)
assert(crowded.text == "widget.actions(count=21)" and #card <= 32)
assert(field(card, "host2 session 1").actions and has(card, "host2 > 1") and has(card, "Which edition?"))
assert(button(card, "host1 session 1").row ~= button(card, "host2 session 1").row, "same UUID must retain both routes")
local more = false
for _, row in card do
	if row.id == "1" then more = assert(row.actions)[1].label == "widget.more(count=15)" end
end
assert(more, "count both omitted and reallocated previews")
for n = 3, 5 do table.insert(crowd, source(n, 10)) end
for page = 1, 2 do
	local view = summary.aggregate(crowd, page)
	local pageRows = assert(view.card)
	assert(view.text == "widget.actions(count=51)" and #pageRows <= 32)
	for n = 1, 5 do assert(has(pageRows, "host" .. n .. " session 1") == (math.ceil(n / 4) == page)) end
	for _, row in pageRows do
		assert(row.text and #row.text > 0 and (not row.id or #row.id <= 64))
		assert(not string.find(row.text, "private transcript", 1, true))
	end
end

local function host(id: number, name: string, pane: number): any
	return { id = id, name = name, address = name, kind = if id == 0 then "local" else "remote",
		state = "connected", panes = { pane }, sessions = { pane + 1 } }
end
local remotePane = 2^52 + 8 * 2^46 + 3
local pc, mac = host(0, "PC", 3), host(8, "Mac", remotePane)
local hosts = { mac, pc }
local current, focused, window = pc, 2, ""
local split, failFocus = false, false
local calls: { any } = {}
local receipts: { any } = {}
local acks: { any } = {}
local notices: { string } = {}
local toast = ""
local withdrawals = 0
local boards: { number } = {}
local timer, focusCalls = 0, 0
local files: { any } = { { pane = 3, state = "idle", omp_session_file = "C:/pc/a_aa-bb.jsonl" },
	{ pane = remotePane, state = "idle", omp_session_file = "/mac/b_aa-bb.jsonl" } }
local cx: any = {
	hosts = {
		list = function() return hosts end,
		current = function() return current end,
		switch = function(_, id: number) current = if id == 0 then pc else mac end,
		send = function(_, id: number, req: any, opts: any)
			assert(req.version == version)
			if req.op == "visited" then table.insert(receipts, { id = id, req = req }) end
			if req.op == "ack" then table.insert(acks, { id = id, req = req }) end
			return { next = function(_, cb: any) table.insert(calls, { id = id, req = req, cb = cb, opts = opts }) end }
		end,
	},
	agents = { list = function() return files end },
	window_key = function() return window end,
	session = {
		focused = function() return focused end, panes = function() return {} end,
		tab_of = function(_, p: number) return p + 1 end,
		layout = function(_, tab: number) return { root = if split then { split = "right" } else { pane = tab - 1 }, floats = {} } end,
	},
	layout = { focus = function(_, p: number)
		focusCalls += 1
		if failFocus then return end
		focused = p
		current = if p == 3 then pc else mac
	end },
	new_block = function() table.insert(boards, current.id); return 77 end,
	toast = function(_, _, message: string) toast = message end,
}
local api: any = { plugin = { id = "session-board" }, chrome = { refresh = function() end },
	now = function() return timer end, json = { encode = tostring }, sha256 = function(s: string) return s end }
local bar = toolbar.new(api, function(_, name: string, changes: any)
	if changes then table.insert(notices, name) else withdrawals += 1 end
end)
local function rows(): { WidgetCardRow } return assert(bar.render().card) end
local function take(id: number, op: string): any
	for i, call in calls do
		if call.id == id and call.req.op == op then return table.remove(calls, i) end
	end
	error("missing " .. op .. " for " .. id)
end
local function reply(h: any, count: number, kind: string, lifecycle: Lifecycle?): any
	return { version = version, route = h.name .. "-conn", how = "beside", data = data(h.name, count, kind, lifecycle), reminders = { claim = "a" } }
end
local function answer(h: any, count: number, kind: string)
	take(h.id, "summary").cb(reply(h, count, kind), nil, cx)
end
local function visit(h: any, unread: boolean): any
	local req = take(h.id, "locate")
	assert(req.req.id == "aa-bb" and req.req.route == h.name .. "-conn")
	local file = files[if h == pc then 1 else 2].omp_session_file
	return function()
		req.cb({ pane = 3, route = req.req.route, shared = true, unread = unread,
			file = file }, nil, cx)
	end
end
local function press(text: string) bar.action(button(rows(), text), cx) end
local function refresh()
	bar.poll(cx)
	answer(pc, 1, "waiting")
	answer(mac, 1, "done")
end
bar.poll(cx)
bar.poll(cx)
assert(#calls == 2 and calls[1].id == 0 and calls[1].req.reminders and not calls[2].req.reminders)
answer(pc, 1, "waiting")
assert(bar.render().text == "widget.actions(count=1) · widget.limited")
answer(mac, 2, "waiting")
assert(bar.render().text == "widget.actions(count=3)" and rows()[1].text == "PC")
assert(#acks == 1 and acks[1].id == 0 and #notices == 1, "a background Host never claims or delivers alerts")
bar.poll(cx)
current = mac; bar.sync(cx)
current = pc; bar.sync(cx)
assert(has(rows(), "Mac session 1") and has(rows(), "PC session 1"))
answer(pc, 1, "waiting")
assert(#acks == 1, "a notification for an earlier selection may not be claimed on A -> B -> A")
bar.poll(cx)
answer(pc, 2, "waiting")
assert(bar.render().text == "widget.actions(count=4)", "slow Mac must not block the PC")
take(8, "summary").cb(nil, "timeout", cx)
assert(has(rows(), "widget.unavailable") and not has(rows(), "Mac session 1") and has(rows(), "PC session 1"))
bar.poll(cx)
answer(pc, 1, "waiting")
take(8, "summary").cb({ version = version - 1 }, nil, cx)
assert(has(rows(), "widget.mismatch") and bar.render().text == "widget.actions(count=1) · widget.limited")
timer += 60001
refresh()
press("PC session 1"); local delayed = visit(pc, true)
press("Mac session 1"); local latest = visit(mac, true)
latest(); delayed()
assert(focusCalls == 1 and current == mac and focused == remotePane and #receipts == 1)
assert(receipts[1].id == 8 and receipts[1].req.pane == 3 and receipts[1].req.route == "Mac-conn")
refresh()
press("PC session 1"); visit(pc, false)()
assert(focused == 3 and #receipts == 1 and has(rows(), "PC session 1"), "waiting survives focus")
refresh()
local old = button(rows(), "Mac session 1")
bar.action(old, cx); local late = visit(mac, true)
bar.poll(cx); local stale = take(8, "summary")
mac.state = "reconnecting"; bar.sync(cx)
assert(has(rows(), "widget.connecting") and not has(rows(), "Mac session 1"))
mac.state = "connected"; refresh()
stale.cb(reply(mac, 6, "waiting"), nil, cx); late(); bar.action(old, cx)
assert(#calls == 0 and #receipts == 1 and focused == 3 and bar.render().text == "widget.actions(count=1)")
assert(button(rows(), "Mac session 1").row ~= old.row)
local baseline = focusCalls
split = true; press("Mac session 1"); visit(mac, true)(); refresh(); split = false
press("Mac session 1"); local changed = visit(mac, true)
files[2].omp_session_file = "/other/b_aa-bb.jsonl"; changed(); refresh()
assert(focusCalls == baseline and #receipts == 1, "a shared split or wrong file cannot focus or acknowledge")
files[2].omp_session_file = "/mac/b_aa-bb.jsonl"
failFocus = true; press("Mac session 1"); visit(mac, true)(); refresh(); failFocus = false
assert(focusCalls == baseline + 1 and #receipts == 1, "a rejected focus is not a receipt")
press("Mac session 1"); local prior = visit(mac, true)
bar.poll(cx); answer(pc, 1, "waiting")
local replaced = reply(mac, 1, "done"); replaced.route = "different-conn"
take(8, "summary").cb(replaced, nil, cx); prior()
assert(#receipts == 1 and focused == 3, "a connection replacement between ticks invalidates old actions")
refresh()
bar.open(cx); answer(pc, 1, "waiting")
assert(boards[1] == 0)
bar.poll(cx); answer(pc, 1, "waiting"); answer(mac, 9, "waiting")
for _, row in rows() do
	if row.actions and row.actions[1].label == "widget.more(count=4)" then
		bar.action({ widget = "board", row = assert(row.id), act = "open" }, cx)
	end
end
answer(mac, 9, "waiting")
assert(boards[2] == 8 and current == mac, "overflow opens the source board, not the active board")
current = pc; hosts = { pc }; bar.sync(cx)
assert(not has(rows(), "Mac session 1") and bar.render().text == "widget.actions(count=1)")
local cleared = withdrawals
bar.poll(cx)
take(0, "summary").cb(nil, "timeout", cx)
assert(withdrawals == cleared, "a timeout cannot withdraw a delivered task")
cx.session.panes = function() return { { block = "session-board.board", pane = 73 }, { block = "session-board.board", pane = 83 } } end
table.insert(pc.panes, 83)
bar.open(cx)
assert(focused == 83 and #calls == 0, "ordinary open focuses the existing local board even without a summary")
hosts = { pc, mac }
current = pc
for _, invalid in { "action", "fractional", "coverage", "groups", "wake" } do
	bar.poll(cx)
	answer(pc, 1, "waiting")
	local bad = reply(mac, 1, "waiting")
	if invalid == "action" then bad.data.action = 3
	elseif invalid == "fractional" then bad.data.working = 0.5
	elseif invalid == "coverage" then bad.data.semantic = 1
	elseif invalid == "wake" then bad.data.rows[1].wake = "false"
	else bad.data.sections[1].count = 2 end
	take(8, "summary").cb(bad, nil, cx)
	assert(has(rows(), "widget.unavailable") and bar.render().text == "widget.actions(count=1) · widget.limited")
end
local busy = reply(mac, 1, "waiting")
busy.data.working = 1
bar.poll(cx); answer(pc, 1, "waiting"); take(8, "summary").cb(busy, nil, cx)
assert(bar.render().text == "widget.actions(count=2) · widget.running(count=1)", "running and actionable are not disjoint")

-- An already attached remote Window missed the file when omp -r resumed.
-- Use a real host-8 Lua ID, not the daemon ID, for focus; reverse for visited.
files[2] = { pane = remotePane, state = "idle", alive = true, host = 8 }
local function resume(tab: number?, unread: boolean, during: (() -> ())?)
	press("Mac session 1")
	if during then during() end
	local req = take(8, "locate")
	req.cb({ route = req.req.route, file = "/mac/b_aa-bb.jsonl", pane = 3, tab = tab,
		shared = true, unread = unread }, nil, cx)
	refresh()
end
refresh()
local before = focusCalls
files[2].omp_session_file = "/mac/b_aa-bb.jsonl"
resume(4, true, function() files[2].omp_session_file = nil end)
files[2].omp_session_file = "/other/a_ab-cd.jsonl"
resume(4, true, function() files[2].omp_session_file = nil end)
resume(4, true, function() bar.invalidate({ pane = remotePane }) end)
assert(focusCalls == before and #receipts == 1, "a lost file or agent replacement cannot authorize a fileless jump")
resume(nil, true)
resume(5, true)
split = true; resume(4, true); split = false
assert(focusCalls == before and #receipts == 1, "missing proof, wrong tab and shared split are not visits")
failFocus = true; resume(4, true); failFocus = false
assert(focused == 83 and #receipts == 1)
resume(4, false, function() bar.invalidate({ pane = 3 }) end)
assert(focused == remotePane and current == mac and #receipts == 1, "no read receipt for waiting")
resume(4, true)
assert(#receipts == 2 and receipts[2].id == 8 and receipts[2].req.pane == 3 and receipts[2].req.route == "Mac-conn")
local macFile = "/mac/b_aa-bb.jsonl"
files[2].omp_session_file = macFile
current = pc
local function project(state: Lifecycle?, route: string?)
	bar.poll(cx)
	answer(pc, 1, "waiting")
	local req = take(8, "summary")
	assert(req.req.wake == true)
	local report = reply(mac, 1, "idle", state)
	if route then report.route = route end
	req.cb(report, nil, cx)
end
local function startWake(): (any, WidgetActionEvent)
	project("sleeping")
	local ev = button(rows(), "Mac session 1")
	bar.action(ev, cx)
	local req = take(8, "wake")
	assert(req.req.id == "aa-bb" and req.req.key == "sleep-aa-bb" and req.req.route == "Mac-conn")
	assert(req.opts.timeout_ms == 45000)
	local action = assert(field(rows(), "Mac session 1").actions)[1]
	assert(action.selected and action.label == "browser.waking")
	return req.cb, ev
end
local function awake(tab: number?): any
	return { route = "Mac-conn", pane = 3, tab = tab, file = macFile, shared = true, unread = false }
end
local finish, repeatWake = startWake()
bar.action(repeatWake, cx)
assert(#calls == 0, "repeat wake must neither issue a second request nor cancel the first")
project("waking")
assert(not field(rows(), "Mac session 1").actions)
bar.action(repeatWake, cx)
project(nil)
assert(not has(rows(), "Mac session 1") and #calls == 0)
local priorFocus = focusCalls
local verified = awake(4)
verified.unread = true
finish(verified, nil, cx)
assert(focusCalls == priorFocus + 1 and focused == remotePane and current == mac and #receipts == 2,
	"the sleeping key disappears before focus; wake is never a read receipt")

priorFocus = focusCalls
for _, reason in { "fileless", "different-file", "missing-tab", "changed-tab", "different-pane", "route", "split", "blocked", "timeout" } do
	if reason == "fileless" then files[2].omp_session_file = nil end
	local finishWake = startWake()
	local result = awake(4)
	if reason == "different-file" then files[2].omp_session_file = "/other/a_aa-bb.jsonl"
	elseif reason == "missing-tab" then result.tab = nil
	elseif reason == "changed-tab" then result.tab = 5
	elseif reason == "different-pane" then result.pane = 4
	elseif reason == "route" then result.route = "another-client"
	elseif reason == "split" then split = true
	elseif reason == "blocked" then result = { blocked = true }
	elseif reason == "timeout" then result = nil end
	toast = ""
	finishWake(result, if reason == "timeout" then "timeout" else nil, cx)
	assert(toast == (if reason == "split" or reason == "blocked" then "widget.shared_split" else "widget.wake_failed"), reason)
	assert(focusCalls == priorFocus and #receipts == 2, reason)
	split, files[2].omp_session_file = false, macFile
end
local staleWake = startWake()
project("sleeping", "replacement-client")
staleWake(awake(4), nil, cx)
local oldWindow = startWake()
window = "other"
oldWindow(awake(4), nil, cx)
window = ""
local disconnected = startWake()
mac.state = "reconnecting"; bar.sync(cx)
mac.state = "connected"; bar.sync(cx)
disconnected(awake(4), nil, cx)
local switched = startWake()
current = pc; bar.sync(cx)
current = mac; bar.sync(cx)
switched(awake(4), nil, cx)
local superseded = startWake()
press("PC session 1")
local goNow = visit(pc, true)
superseded(awake(4), nil, cx)
assert(focusCalls == priorFocus and #receipts == 2, "a changed route, window, connection or click cancels wake")
goNow()
assert(focused == 3 and #receipts == 3, "a late wake cannot clear the newer Go")
print("ok   widget wake: one request, retired key, exact remote target, cancellation and no receipt")
print("ok   remote resume: missing identity, changed tab, shared split, failed focus, waiting and unread")
print("ok   independent hosts, paging, scoped alerts, reconnect, last click, split and file guards, receipts, board routing")
