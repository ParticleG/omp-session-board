--!strict
-- Drive the Window callbacks in different orders without a daemon or network.
local i18n = require("./i18n_stub")
local board = require("../board")
local summary = require("../summary")
local toolbar = require("../toolbar")
local iso = "2026-12-27T06:23:00.000Z"
local now = board.epoch(iso) :: number
local key = string.rep("e", 64)
local function data(name: string, count: number, kind: string, prompt: string?): board.WidgetData
	local list: { board.Session } = {}
	local files, places = {}, {}
	for n = 1, count do
		local id = if n == 1 then "aa-bb" else "bb-" .. n
		files[n] = "/private/" .. name .. "_" .. id .. ".jsonl"
		places[n] = name .. " > " .. n
		table.insert(list, assert(board.parse({
			schema = board.SCHEMA, sessionId = id, title = name .. " session " .. n, live = true,
			tern = { pane = n }, sessionFile = files[n], heartbeatAt = iso,
			activity = { state = kind, since = iso, question = "Which edition?", message = "private reply" },
			tracking = true, columns = { { id = "input", method = if prompt then "prompt" else "raw",
				status = "fresh", text = prompt or "private raw input", attention = kind == "idle" } },
		})))
	end
	local model = board.build(list, { seen = {}, archived = {} }, { keep_exited = true, idle_after_s = 600 }, now)
	return board.widget_data(model, name, places, files, function() return key end, now)
end

local busy = data("busy", 9, "working")
assert(summary.valid(busy) and busy.counts.working == 9 and #busy.rows == 6,
	"empty decision groups must not expand the projection beyond the Window's six-row limit")

local function has(card: { WidgetCardRow }, text: string): boolean
	for _, row in card do if row.text == text then return true end end
	return false
end
local function button(card: { WidgetCardRow }, label: string): WidgetActionEvent
	for _, row in card do
		if row.actions and (row.text == label or row.actions[1].label == label) then
			return { row = assert(row.id), widget = "board", act = row.actions[1].id }
		end
	end
	error("missing button: " .. label)
end
local function source(n: number, count: number): summary.Source
	local name = "host" .. n
	return { id = n, here = n == 1, name = name, connection = "connected", data = data(name, count, "waiting"),
		status = "ready", epoch = tostring(n), pending = false, retryAt = 0 }
end
local function private(value: any): boolean
	if type(value) == "string" then return string.find(value, "private", 1, true) ~= nil end
	if type(value) == "table" then for _, child in value do if private(child) then return true end end end
	return false
end
assert(not private(data("host1", 1, "idle")) and not private(data("host1", 1, "waiting")))
local fenced = data("host1", 1, "idle", "```\nprivate command\n```")
assert(summary.valid(fenced) and fenced.counts.decide == 1 and fenced.rows[1].reason == nil, "an empty Markdown preview does not hide its host")
local crowd = { source(1, 20), source(2, 1) }
local crowded = summary.aggregate(crowd, 1)
local card = assert(crowded.card)
assert(crowded.text == "widget.count(count=21, group=groups.need.legend)" and crowded.tone == "error" and #card <= 32)
assert(has(card, "host2 > 1") and has(card, "Which edition?"))
assert(button(card, "host1 session 1").row ~= button(card, "host2 session 1").row, "same UUID and key must retain both routes")
assert(button(card, "widget.more(count=15)").row == "1", "overflow includes reallocated previews")
for n = 3, 5 do table.insert(crowd, source(n, 10)) end
for page = 1, 2 do
	local view = summary.aggregate(crowd, page)
	local pageRows = assert(view.card)
	assert(view.text == "widget.count(count=51, group=groups.need.legend)" and #pageRows <= 32)
	for n = 1, 5 do assert(has(pageRows, "host" .. n .. " session 1") == (math.ceil(n / 4) == page)) end
	local previews = 0
	for _, row in pageRows do
		assert(row.text and #row.text > 0 and (not row.id or #row.id <= 64))
		if row.actions and row.actions[1].id == key then previews += 1 end
	end
	assert(previews <= 6)
end

-- Same session ID and action key on two machines: keep the local and
-- historical model labels, not the age of either machine's latest activity.
local function suggested(name: string, semantic: boolean, passive: boolean?, legacy: boolean?): board.WidgetData
	local file = "/private/" .. name .. "_aa-bb.jsonl"
	local s = assert(board.parse({
		schema = board.SCHEMA, sessionId = "aa-bb", title = name, live = true, heartbeatAt = iso,
		tracking = false, sessionFile = file, tern = { pane = 3 }, backend = { kind = "omp" },
		activity = { state = "done", since = iso, message = "private reply" },
	}))
	s.hint = {
		kind = if passive then "waiting" elseif semantic then "next" else "reply",
		reason = name .. " reason", revision = "private revision", recap = "private recap", prediction = "private draft",
		at = if semantic then "2026-12-27T06:18:00.000Z" else iso, historical = semantic, semantic = semantic, passive = passive,
	}
	local model = board.build({ s }, { archived = {}, seen = {} }, { keep_exited = true, idle_after_s = 600 }, now)
	return board.widget_data(model, name, {}, { [3] = file }, function() return key end, now, legacy)
end

do
	local a, b = source(1, 0), source(2, 0)
	local localHint, modelHint = suggested("desk", false), suggested("lab", true)
	local legacy = suggested("desk", false, false, true)
	assert(summary.valid(legacy) and not legacy.counts.follow and #legacy.rows == 0)
	assert(summary.valid(localHint) and summary.valid(modelHint) and not private(localHint) and not private(modelHint))
	a.data, b.data = localHint, modelHint
	local both = summary.aggregate({ a, b }, 1)
	assert(both.text == "widget.count(count=2, group=groups.follow.legend)" and not both.tone)
	local previews = assert(both.card)
	assert(button(previews, "desk").row == "1:1" and button(previews, "lab").row == "2:1")
	local origins: { [string]: string } = {}
	for _, row in previews do
		if row.text and row.label then origins[row.text] = row.label end
		if row.actions then
			assert(#row.actions == 1 and (row.actions[1].id == key or row.actions[1].id == "open"))
		end
	end
	assert(origins.desk == "follow.reply" and origins.lab == "follow.next")
	assert(origins["desk reason"] == i18n.t("follow.source", { age = i18n.ago(now, now) }))
	assert(origins["lab reason"] == i18n.t("follow.model_earlier", { age = i18n.ago(now - 300, now) }))
	local passive = suggested("lab", true, true)
	assert(summary.valid(passive) and passive.counts.done == 1 and passive.counts.follow == 0)
	assert(not passive.rows[1].reason and not passive.rows[1].hint_source and not passive.rows[1].hint_kind)
	local old: any = data("old", 20, "waiting")
	old.counts.follow = nil
	assert(summary.valid(old))
	a.data = old
	local mixed = summary.aggregate({ a, b }, 1)
	assert(mixed.tone == "error" and has(assert(mixed.card), "lab reason") and #assert(mixed.card) <= 32)
	assert(button(assert(mixed.card), "widget.more(count=15)").row == "1")
	local bad = modelHint.rows[1]
	bad.hint_kind = "waiting"
	assert(not summary.valid(modelHint))
	bad.hint_kind, bad.hint_source = "choice", "decide"
	assert(not summary.valid(modelHint))
	bad.hint_source, bad.age = "model_source", nil
	assert(not summary.valid(modelHint))
	passive.rows[1].hint_kind = "choice"
	assert(not summary.valid(passive))
end

local remotePane = 2^52 + 8 * 2^46 + 3
local function host(id: number, name: string, pane: number): any
	return { id = id, name = name, address = name, kind = if id == 0 then "local" else "remote",
		state = "connected", panes = { pane }, sessions = { pane + 1 } }
end
local pc, mac = host(0, "PC", 3), host(8, "Mac", remotePane)
local hosts = { mac, pc }
local current, focused, window = pc, 2, "window"
local split, failFocus = false, false
local calls, receipts, boards = {} :: { any }, {} :: { any }, {} :: { any }
local timer, focusCalls = 0, 0
local files: { any } = { { pane = 3, state = "idle", omp_session_file = "C:/pc/a_aa-bb.jsonl" },
	{ pane = remotePane, state = "idle", omp_session_file = "/mac/b_aa-bb.jsonl", host = 8, alive = true } }
local cx: any = {
	hosts = {
		list = function() return hosts end,
		current = function() return current end,
		switch = function(_, id: number) current = if id == 0 then pc else mac end,
		send = function(_, id: number, req: any)
			if req.op == "visited" then table.insert(receipts, { id = id, req = req }) end
			assert(not private(req) and (req.version == summary.VERSION or req.op == "open_how"))
			return { next = function(_, cb: any) table.insert(calls, { id = id, req = req, cb = cb }) end }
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
		current = if p == remotePane then mac else pc
	end },
	new_block = function(_, _, _, mode: string) table.insert(boards, { id = current.id, mode = mode }); return 77 end,
	toast = function() end,
}
local api: any = { plugin = { id = "session-board" }, chrome = { refresh = function() end }, kv = { get = function() return "beside" end },
	now = function() return timer end, json = { encode = tostring }, sha256 = function(s: string) return s end }
local bar = toolbar.new(api)
local function rows(): { WidgetCardRow } return assert(assert(bar.render()).card) end
local function take(id: number, op: string): any
	for i, call in calls do
		if call.id == id and call.req.op == op then return table.remove(calls, i) end
	end
	error("missing " .. op .. " for " .. id)
end
local function reply(h: any, count: number, kind: string): any
	return { version = summary.VERSION, route = h.name .. "-conn", data = data(h.name, count, kind) }
end
local function answer(h: any, count: number, kind: string)
	take(h.id, "summary").cb(reply(h, count, kind), nil, cx)
end
local function visit(h: any, unread: boolean): (number?) -> ()
	local req = take(h.id, "locate")
	assert(req.req.id == "aa-bb" and req.req.route == h.name .. "-conn")
	return function(tab: number?)
		req.cb({ pane = 3, route = req.req.route, shared = true, unread = unread, tab = tab,
			file = if h == pc then "C:/pc/a_aa-bb.jsonl" else "/mac/b_aa-bb.jsonl" }, nil, cx)
	end
end
local function press(text: string) bar.action(button(rows(), text), cx) end
local function refresh()
	bar.poll(cx)
	answer(pc, 1, "waiting")
	answer(mac, 1, "done")
end
bar.poll(cx); bar.poll(cx)
assert(#calls == 2 and calls[1].id == 0)
answer(pc, 1, "waiting")
assert(assert(bar.render()).text == "widget.count(count=1, group=groups.need.legend) · widget.limited")
answer(mac, 2, "waiting")
assert(assert(bar.render()).text == "widget.count(count=3, group=groups.need.legend)" and rows()[1].text == "PC")
bar.poll(cx); answer(pc, 1, "waiting")
bar.poll(cx); answer(pc, 2, "waiting")
assert(assert(bar.render()).text == "widget.count(count=4, group=groups.need.legend)", "slow Host did not block other counts")
take(8, "summary").cb(nil, "timeout", cx)
assert(has(rows(), "widget.unavailable_host") and not has(rows(), "Mac session 1") and has(rows(), "PC session 1"))
bar.poll(cx); answer(pc, 1, "waiting"); assert(#calls == 0, "timeout backs off")
timer += 5001; bar.poll(cx); answer(pc, 1, "waiting")
take(8, "summary").cb({ version = 2 }, nil, cx)
assert(has(rows(), "widget.mismatch"))
local unknown = remotePane + 20
table.insert(mac.panes, unknown)
cx.session.panes = function() return { { block = "session-board.board", pane = unknown } } end
press("widget.mismatch"); take(8, "open_how").cb("glimpse", nil, cx)
assert(boards[1].id == 8 and boards[1].mode == "glimpse" and focusCalls == 0, "do not focus an unverified board on a string-only host")
cx.session.panes = function() return {} end
current = pc; timer += 10000; bar.poll(cx); answer(pc, 1, "waiting"); assert(#calls == 0, "incompatible host backs off")
timer += 60000; refresh()
press("PC session 1"); local delayed = visit(pc, true)
press("Mac session 1"); local latest = visit(mac, true)
latest(); delayed()
assert(focusCalls == 1 and current == mac and focused == remotePane and #receipts == 1)
assert(receipts[1].id == 8 and receipts[1].req.pane == 3 and receipts[1].req.route == "Mac-conn")
press("PC session 1"); visit(pc, false)()
assert(focused == 3 and #receipts == 1, "waiting survives focus")
press("Mac session 1"); local staleSelection = visit(mac, true)
current = mac; bar.sync(cx); current = pc; bar.sync(cx); staleSelection()
assert(focused == 3 and has(rows(), "Mac session 1"), "A -> B -> A cancels navigation, not the source")
local old = button(rows(), "Mac session 1")
bar.action(old, cx); local late = visit(mac, true)
bar.poll(cx); local stale = take(8, "summary")
mac.state = "reconnecting"; bar.sync(cx)
assert(has(rows(), "widget.connecting") and not has(rows(), "Mac session 1"))
mac.state = "connected"; refresh()
stale.cb(reply(mac, 6, "waiting"), nil, cx); late(); bar.action(old, cx)
assert(#calls == 0 and #receipts == 1 and focused == 3 and button(rows(), "Mac session 1").row ~= old.row)
local baseline = focusCalls
split = true; press("Mac session 1"); visit(mac, true)(); split = false
press("Mac session 1"); local changed = visit(mac, true)
files[2].omp_session_file = "/other/b_aa-bb.jsonl"; changed()
assert(focusCalls == baseline and #receipts == 1, "a shared split or wrong file cannot focus or acknowledge")
files[2].omp_session_file = "/mac/b_aa-bb.jsonl"
failFocus = true; press("Mac session 1"); visit(mac, true)(); failFocus = false
assert(focusCalls == baseline + 1 and #receipts == 1, "a rejected focus is not a receipt")
press("Mac session 1"); local prior = visit(mac, true)
bar.poll(cx); answer(pc, 1, "waiting")
local replaced = reply(mac, 1, "done"); replaced.route = "different-conn"
take(8, "summary").cb(replaced, nil, cx); prior()
assert(#receipts == 1 and focused == 3, "a connection replacement between ticks invalidates old actions")
bar.poll(cx); answer(pc, 1, "waiting"); answer(mac, 9, "waiting")
press("widget.more(count=4)"); local earlier = take(8, "open_how")
bar.open(cx); earlier.cb({ route = "Mac-conn", how = "beside", editing = {} }, nil, cx)
assert(#boards == 2 and boards[2].id == 0, "shortcut supersedes an earlier click")
press("widget.more(count=4)"); take(8, "open_how").cb({ route = "stale", how = "beside", editing = {} }, nil, cx)
assert(#boards == 2)
press("widget.more(count=4)"); take(8, "open_how").cb({ route = "Mac-conn", how = "glimpse", editing = {} }, nil, cx)
assert(boards[3].id == 8 and boards[3].mode == "glimpse" and current == mac, "overflow targets its own Host")
current = pc; hosts = { pc }; bar.sync(cx)
assert(not has(rows(), "Mac session 1"))
bar.poll(cx); take(0, "summary").cb(nil, "timeout", cx)
cx.session.panes = function() return { { block = "session-board.board", pane = 73 }, { block = "session-board.board", pane = 83 } } end
table.insert(pc.panes, 83)
bar.open(cx)
assert(focused == 83 and #calls == 0, "the shortcut can focus an existing board without a summary")
table.insert(pc.panes, 73)
press("widget.unavailable_host")
local legacy = take(0, "open_how")
local function editing() return { 83 } end
local legacyAnswer = summary.open_how({ list = true }, "beside", nil, editing)
assert(legacyAnswer.editing[1] == 83 and summary.open_how({}, "glimpse", nil, editing) == "glimpse")
legacy.cb(summary.open_how(legacy.req, "beside", nil, editing), nil, cx)
assert(focused == 73 and #boards == 3, "a card without a route still requests the legacy inventory and skips settings")
hosts = { pc, mac }; timer += 60000; refresh()
press("Mac session 1"); local moved = visit(mac, false)
bar.poll(cx); answer(pc, 1, "waiting")
local reordered = reply(mac, 2, "done")
local entries = reordered.data.rows
entries[2].key = string.rep("d", 64)
entries[1], entries[2] = entries[2], entries[1]
take(8, "summary").cb(reordered, nil, cx)
moved()
assert(focused == remotePane, "a still-visible session may move to a new preview position during Go")
baseline = focusCalls
press("Mac session 1"); local superseded = visit(mac, true)
bar.poll(cx); answer(pc, 1, "waiting")
local nextTurn = reply(mac, 1, "done")
nextTurn.data.rows[1].key = string.rep("b", 64)
take(8, "summary").cb(nextTurn, nil, cx); superseded()
assert(focusCalls == baseline and #receipts == 1, "a changed action key still invalidates the pending visit")
refresh()
files[2].omp_session_file = nil
press("Mac session 1"); bar.invalidate({ pane = remotePane }); visit(mac, true)(4)
press("Mac session 1"); visit(mac, true)(5)
assert(focusCalls == baseline and #receipts == 1, "missing file proof or changed tab cannot authorize a jump")
press("Mac session 1"); visit(mac, true)(4)
assert(focused == remotePane and #receipts == 2 and receipts[2].req.pane == 3)
bar.poll(cx); answer(pc, 1, "waiting")
local bad = reply(mac, 1, "waiting"); bad.data.counts.need = 0
take(8, "summary").cb(bad, nil, cx)
assert(has(rows(), "widget.unavailable_host") and has(rows(), "PC session 1"), "malformed data isolated to one host")
timer += 60000; bar.poll(cx); answer(pc, 1, "waiting"); answer(mac, 9, "waiting")
local draft, list = remotePane + 10, remotePane + 11
table.insert(mac.panes, draft)
cx.session.panes = function() return { { block = "session-board.board", pane = draft }, { block = "session-board.board", pane = list } } end
local function overflow()
	press("widget.more(count=4)")
	take(8, "open_how").cb({ route = "Mac-conn", how = "beside", editing = { 13 } }, nil, cx)
end
overflow()
assert(#boards == 4 and boards[4].id == 8 and focused ~= draft, "leave settings intact and open a separate list")
table.insert(mac.panes, list)
overflow()
assert(#boards == 4 and focused == list, "prefer an existing session list to an earlier settings pane")
print("ok   classic totals, preview fairness, independent polling, scoped navigation, old hosts and stale clicks")
