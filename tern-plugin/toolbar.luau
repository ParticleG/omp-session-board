--!strict
-- A Window owns the list of sources. Never forward one Host's data to another.
local i18n = require("./i18n")
local navigation = require("./navigation")
local summary = require("./summary")
local toolbar = {}
type Source = summary.Source
local TIMEOUT = { timeout_ms = 2000 }
local VISIT = { timeout_ms = 5000 }
local WAKE = { timeout_ms = 45000 }
local VERSION = navigation.VERSION

local function before(a: Source, b: Source): boolean
	if a.here ~= b.here then return a.here end
	return a.id < b.id
end

local function findRow(source: Source, id: string, key: string): any
	if not source.data then return nil end
	for _, row in source.data.rows do
		if row.id == id and row.key == key then return row end
	end
	return nil
end

local function count(n: any, maximum: number): boolean
	return type(n) == "number" and n >= 0 and n <= maximum and n % 1 == 0
end

-- Reject a broken projection at its boundary, before it can poison every
-- subsequent repaint. Empty Luau tables can arrive as JSON objects or arrays.
local function valid(data: any): boolean
	if type(data) ~= "table" or type(data.rows) ~= "table" or type(data.sections) ~= "table"
		or type(data.source) ~= "string" or type(data.partial) ~= "boolean" or not count(data.total, math.huge)
		or #data.rows > 6 or #data.sections > 6 then return false end
	-- Working and action may overlap. Only the preview groups are disjoint.
	for _, k in { "action", "working", "failed", "unfinished", "follow", "analyzed", "untracked" } do
		if not count(data[k], data.total) then return false end
	end
	if not count(data.eligible, data.untracked) then return false end
	if data.need ~= nil and not count(data.need, data.action) then return false end
	for _, k in { "semantic", "semanticFailed", "semanticPending", "recaps" } do
		if not count(data[k], data.eligible) then return false end
	end
	if data.semantic + data.semanticFailed + data.semanticPending > data.eligible then return false end
	local n, classified = 0, 0
	for i, section in data.sections do
		if type(i) ~= "number" or type(section) ~= "table" or type(section.id) ~= "string"
			or not count(section.count, data.total) or not count(section.shown, section.count) then return false end
		n += section.shown
		classified += section.count
	end
	if n ~= #data.rows or classified > data.total or classified < data.action then return false end
	for i, row in data.rows do
		if type(i) ~= "number" or type(row) ~= "table" or type(row.title) ~= "string" or type(row.group) ~= "string"
			or type(row.reason) ~= "string" or type(row.status) ~= "string" or type(row.age) ~= "string"
			or (row.wake ~= nil and type(row.wake) ~= "boolean")
			or (row.key ~= nil and (row.go ~= true or type(row.id) ~= "string" or type(row.key) ~= "string")) then return false end
	end
	return true
end

local function openFailed(cx: WindowCx)
	cx:toast("error", i18n.t("window.open_failed"), i18n.t("window.block_not_ready"))
end

local function focusBoard(cx: WindowCx, host: ManagedHost, kind: string, editing: { number }?): boolean
	local chosen: number? = nil
	for _, p in cx.session:panes() do
		if (p.block == kind or (p :: any).kind == kind) and table.find(host.panes, p.pane) then
			if editing then
				local skip = false
				for _, pane in editing do
					if navigation.samePlace(p.pane, host, pane) then skip = true; break end
				end
				if skip then continue end
			end
			if p.pane == cx.session:focused() then return true end
			if not chosen or p.pane < chosen then chosen = p.pane end
		end
	end
	if not chosen then return false end
	cx.layout:focus(chosen)
	return true
end

local function showBoard(cx: WindowCx, host: ManagedHost, how: string, kind: string, editing: { number }?)
	if focusBoard(cx, host, kind, editing) then return end
	-- new_block always targets the current Host. switch on an empty Host
	-- would spawn a shell, so never use it to discover a destination.
	if cx.hosts:current().id ~= host.id then
		if #host.sessions == 0 then openFailed(cx); return end
		cx.hosts:switch(host.id)
		if cx.hosts:current().id ~= host.id then openFailed(cx); return end
	end
	local pane = if how == "glimpse" then cx:new_block(kind, nil, "glimpse", { focus = true })
		else cx:new_block(kind, nil, "beside", { focus = false, dir = "right", ratio = 0.4 })
	if not pane then openFailed(cx) end
end

function toolbar.new(api: typeof(tern), notify: (WindowCx, string, any) -> ())
	local kind = api.plugin.id .. ".board"
	local sources: { Source } = {}
	local byId: { [number]: Source } = {}
	local active: Source? = nil
	local selection, serial, click, page = 0, 0, 0, 1
	local opening: { source: Source, route: string? }? = nil
	local jumping: Source? = nil
	local waking: WidgetActionEvent? = nil
	local candidates: navigation.Fileless? = nil

	local function invalidate(ev: { pane: number })
		if candidates then candidates[ev.pane] = nil end
	end
	local widget: WidgetView = { text = "", tone = "muted" }

	local function repaint()
		page = math.clamp(page, 1, math.max(1, math.ceil(#sources / summary.PAGE)))
		widget = summary.aggregate(sources, page)
		api.chrome.refresh()
	end

	local function cancel()
		click += 1
		candidates, waking = nil, nil
		opening = nil
		if jumping then
			jumping.jumping = nil
			jumping = nil
			repaint()
		end
	end

	local function epoch(): string
		serial += 1
		return tostring(serial)
	end

	-- Slot reuse and reconnect replace just one source. Other Hosts keep their
	-- data, in-flight calls and button identities, even across A -> B -> A.
	local function sync(cx: WindowCx): (boolean, { [number]: ManagedHost })
		local hosts: { [number]: ManagedHost } = {}
		local changed = false
		for _, h in cx.hosts:list() do
			hosts[h.id] = h
			local s = byId[h.id]
			if s and s.name == h.name and s.address == h.address and s.connection == h.state and s.here == (h.kind == "local") then continue end
			local status = if h.state == "connected" then "loading"
				elseif h.state == "connecting" or h.state == "verify" or h.state == "reconnecting" then "connecting" else "offline"
			byId[h.id] = { id = h.id, name = h.name, address = h.address, here = h.kind == "local", connection = h.state,
				status = status, data = nil, epoch = epoch(), pending = false, retryAt = 0 }
			changed = true
		end
		for id in byId do
			if not hosts[id] then byId[id] = nil; changed = true end
		end
		if changed then
			table.clear(sources)
			for _, src in byId do table.insert(sources, src) end
			table.sort(sources, before)
		end
		local current = byId[cx.hosts:current().id]
		if current ~= active then
			if active then notify(cx, active.address or active.name, nil) end
			active = current
			selection += 1
			cancel()
			changed = true
		elseif (jumping and byId[jumping.id] ~= jumping) or (opening and byId[opening.source.id] ~= opening.source) then
			cancel()
		end
		if changed then repaint() end
		return changed, hosts
	end

	local function request(cx: WindowCx, s: Source)
		if s.pending or s.connection ~= "connected" or api.now() < s.retryAt then return end
		s.pending = true
		local selected = if s == active then selection else nil
		cx.hosts:send(s.id, { op = "summary", version = VERSION, reminders = selected ~= nil, wake = true }, TIMEOUT):next(function(reply, err, fresh)
			s.pending = false
			if not fresh then return end
			local _, hosts = sync(fresh)
			if byId[s.id] ~= s then return end
			local response = not err and type(reply) == "table"
			local compatible = response and reply.version == VERSION and type(reply.route) == "string"
				and (reply.how == "glimpse" or reply.how == "beside")
			local data = if compatible and valid(reply.data) then reply.data else nil
			local status = if data then "ready" elseif response and reply.version ~= VERSION then "mismatch" else "unavailable"
			local route = if compatible then reply.route else nil
			local replaced = s.route ~= nil and s.route ~= route
			if replaced or (s.data and not data) then
				s.epoch = epoch()
				if jumping == s and (replaced or not waking) then cancel() end
			end
			s.route = route
			s.retryAt = if status == "mismatch" then api.now() + 60000 else 0
			if data and (not s.here or data.source == "") then data.source = s.name end
			local encoded = if data then api.json.encode(data) else nil
			if replaced or s.status ~= status or s.encoded ~= encoded then
				s.data, s.encoded, s.status = data, encoded, status
				repaint()
			end
			-- No answer is not evidence that a previously delivered task went away.
			if data and selected == selection and s == active then
				local changes = reply.reminders
				notify(fresh, s.address or s.name, changes)
				if changes and changes.claim then
					fresh.hosts:send(s.id, { op = "ack", version = VERSION, route = route, claim = changes.claim }, TIMEOUT)
				end
			end
			local intent = opening
			if intent and intent.source == s then
				opening = nil
				if compatible and (not intent.route or intent.route == route) then
					showBoard(fresh, hosts[s.id], reply.how, kind, if type(reply.editing) == "table" then reply.editing else nil)
				else
					openFailed(fresh)
				end
			end
		end)
	end

	local function poll(cx: WindowCx)
		sync(cx)
		for _, s in sources do request(cx, s) end
	end

	local function open(cx: WindowCx)
		local _, hosts = sync(cx)
		cancel()
		local s = active
		if not s or s.connection ~= "connected" then openFailed(cx); return end
		if focusBoard(cx, hosts[s.id], kind, nil) then return end
		opening, s.retryAt = { source = s }, 0
		request(cx, s)
	end

	local function go(cx: WindowCx, s: Source, hostAtClick: ManagedHost, row: any)
		local requestId, window, route = click, cx:window_key(), s.route
		local wake = row.wake == true
		candidates = if wake then nil else navigation.fileless(cx, hostAtClick, row.id)
		jumping, s.jumping = s, row.id
		repaint()
		local message = { op = if wake then "wake" else "locate", version = VERSION, route = route, id = row.id, key = row.key }
		cx.hosts:send(s.id, message, if wake then WAKE else VISIT):next(function(reply, err, fresh)
			if requestId ~= click then return end
			local fileless = candidates
			candidates, waking = nil, nil
			jumping, s.jumping = nil, nil
			repaint()
			if not fresh or fresh:window_key() ~= window then return end
			local _, hosts = sync(fresh)
			-- Waking retires the sleeping key. The route still binds the Host,
			-- client and window, and the Host proves the original target on reply.
			if requestId ~= click or byId[s.id] ~= s or route ~= s.route then return end
			if not wake and not findRow(s, row.id, row.key) then return end
			local host = hosts[s.id]
			local pane: number?, tab: number? = nil, nil
			if not err and type(reply) == "table" and reply.route == route and type(reply.file) == "string"
				and type(reply.shared) == "boolean" and type(reply.pane) == "number" then
				pane, tab = navigation.window_target(fresh, host, row.id, reply, api.sha256, fileless)
			end
			local failure = if wake then "widget.wake_failed" else "widget.jump_failed"
			if not pane or not tab or (wake and (type(reply.tab) ~= "number" or not navigation.samePlace(tab, host, reply.tab))) then
				fresh:toast("error", i18n.t(if type(reply) == "table" and reply.blocked then "widget.shared_split" else failure))
			elseif reply.shared and not navigation.single(fresh.session:layout(tab), pane) then
				fresh:toast("error", i18n.t("widget.shared_split"))
			elseif not pcall(function() fresh.layout:focus(pane) end) or fresh.session:focused() ~= pane or fresh.hosts:current().id ~= s.id then
				fresh:toast("error", i18n.t(failure))
			else
				fresh:toast("info", i18n.t("widget.located"), row.location or row.title)
				if not wake and reply.unread then
					fresh.hosts:send(s.id, { op = "visited", version = VERSION, route = route, id = row.id, key = row.key, pane = reply.pane }, VISIT)
				end
			end
			poll(fresh)
		end)
	end

	local function action(ev: WidgetActionEvent, cx: WindowCx): boolean
		if ev.widget ~= "board" then return false end
		local _, hosts = sync(cx)
		if waking and waking.row == ev.row and waking.act == ev.act then return true end
		cancel()
		if ev.act == "next" and ev.row == "page:" .. page and #sources > summary.PAGE then
			page = page % math.ceil(#sources / summary.PAGE) + 1
			repaint()
			return true
		end
		local prefix, id = string.match(ev.row, "^(%d+):(.+)$")
		local group = string.match(ev.row, "^group%-%a+:(%d+)$")
		for _, s in sources do
			if not s.data then continue end
			if ev.act == "open" and (ev.row == s.epoch or group == s.epoch) then
				opening = { source = s, route = s.route }
				request(cx, s)
				return true
			elseif prefix == s.epoch and id then
				local row = findRow(s, id, ev.act)
				if row then
					if row.wake then waking = ev end
					go(cx, s, hosts[s.id], row)
					return true
				end
			end
		end
		cx:toast("error", i18n.t("widget.jump_failed"))
		return true
	end

	local function localNeed(): number
		local first = sources[1]
		return if first and first.here and first.data then first.data.need or 0 else 0
	end

	return { sync = sync, poll = poll, open = open, action = action, invalidate = invalidate,
		repaint = repaint, render = function() return widget end, localNeed = localNeed }
end

return toolbar
