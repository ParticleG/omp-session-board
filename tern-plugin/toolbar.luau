--!strict
-- A Window owns the list of sources. Never forward one Host's data to another.
local i18n = require("./i18n")
local navigation = require("./navigation")
local summary = require("./summary")
local toolbar = {}
type Source = summary.Source
local TIMEOUT = { timeout_ms = 2500 }
local VISIT = { timeout_ms = 5000 }
local VERSION = summary.VERSION

local function before(a: Source, b: Source): boolean
	if a.here ~= b.here then return a.here end
	return a.id < b.id
end

local function openFailed(cx: WindowCx)
	cx:toast("error", i18n.t("window.open_failed"), i18n.t("window.block_not_ready"))
end

local function focusBoard(cx: WindowCx, host: ManagedHost, kind: string, editing: { number }?): boolean
	local chosen: number? = nil
	for _, p in cx.session:panes() do
		if (p.block ~= kind and (p :: any).kind ~= kind) or not table.find(host.panes, p.pane) then continue end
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
	if not chosen then return false end
	cx.layout:focus(chosen)
	return true
end

local function newBoard(cx: WindowCx, host: ManagedHost, how: any, kind: string)
	-- new_block targets the current Host; switch on an empty Host spawns a shell.
	if cx.hosts:current().id ~= host.id then
		if #host.sessions == 0 then openFailed(cx); return end
		cx.hosts:switch(host.id)
		if cx.hosts:current().id ~= host.id then openFailed(cx); return end
	end
	local pane = if how == "glimpse" then cx:new_block(kind, nil, "glimpse", { focus = true })
		else cx:new_block(kind, nil, "beside", { focus = false, dir = "right", ratio = 0.4 })
	if not pane then openFailed(cx) end
end

function toolbar.new(api: typeof(tern))
	local kind = api.plugin.id .. ".board"
	local sources: { Source } = {}
	local byId: { [number]: Source } = {}
	local active: Source? = nil
	local serial, click, page = 0, 0, 1
	local candidates: navigation.Fileless? = nil
	local widget: WidgetView? = nil

	local function invalidate(ev: { pane: number })
		if candidates then candidates[ev.pane] = nil end
	end

	local function repaint()
		page = math.clamp(page, 1, math.max(1, math.ceil(#sources / summary.PAGE)))
		local view = summary.aggregate(sources, page)
		view.command = "plugin." .. api.plugin.id .. ".open"
		widget = view
		api.chrome.refresh()
	end

	local function cancel()
		click += 1
		candidates = nil
	end

	local function epoch(): string
		serial += 1
		return tostring(serial)
	end

	-- Slot reuse and reconnect replace just one source. A selection change
	-- cancels navigation, not the independent polls for all attached Hosts.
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
			repaint()
		end
		local current = byId[cx.hosts:current().id]
		if current ~= active then
			active = current
			cancel()
			changed = true
		end
		return changed, hosts
	end

	local function request(cx: WindowCx, s: Source)
		if s.pending or s.connection ~= "connected" or api.now() < s.retryAt then return end
		s.pending = true
		local function answered(reply: any, err: any, fresh: WindowCx?)
			s.pending = false
			if not fresh then return end
			sync(fresh)
			if byId[s.id] ~= s then return end
			local response = not err and type(reply) == "table"
			local compatible = response and reply.version == VERSION and type(reply.route) == "string" and reply.route ~= ""
			local data = if compatible and summary.valid(reply.data) then reply.data else nil
			local status = if data then "ready" elseif response and reply.version ~= VERSION then "mismatch" else "unavailable_host"
			local route = if compatible then reply.route else nil
			local replaced = s.route ~= route or (s.data ~= nil) ~= (data ~= nil)
			if replaced then s.epoch = epoch() end
			s.route = route
			-- An old Host may not answer this operation at all. Never let a
			-- failed probe hold up the others or display its previous totals.
			s.retryAt = if data then 0 else api.now() + (if status == "mismatch" or s.status == status then 60000 else 5000)
			local encoded = if data then api.json.encode(data) else nil
			if replaced or s.status ~= status or s.encoded ~= encoded then
				s.data, s.encoded, s.status = data, encoded, status
				repaint()
			end
		end
		local ok = pcall(function()
			cx.hosts:send(s.id, { op = "summary", version = VERSION, follow = true }, TIMEOUT):next(answered)
		end)
		if not ok then answered(nil, true, cx) end
	end

	local function poll(cx: WindowCx)
		sync(cx)
		for _, s in sources do request(cx, s) end
	end

	-- The shortcut and older Hosts still use open_how, independently of
	-- summary availability. A card with a route must verify it before opening.
	local function openSource(cx: WindowCx, s: Source, host: ManagedHost, list: boolean)
		if s.connection ~= "connected" then openFailed(cx); return end
		if not list and focusBoard(cx, host, kind, nil) then return end
		local ok, own = pcall(api.kv.get, "open_how")
		local fallback = if ok then own else nil
		if not list and s.here then newBoard(cx, host, fallback, kind); return end
		local route = if list then s.route else nil
		local requestId, window, ticket = click, cx:window_key(), s.epoch
		local function opened(answer: any, err: any, fresh: WindowCx?)
			if requestId ~= click or not fresh or fresh:window_key() ~= window then return end
			local _, hosts = sync(fresh)
			if requestId ~= click or byId[s.id] ~= s or (route and ticket ~= s.epoch) then return end
			if route and (err or type(answer) ~= "table" or answer.route ~= route or type(answer.editing) ~= "table") then
				openFailed(fresh)
				return
			end
			local how = if type(answer) == "table" then answer.how else answer
			local editing = if not err and type(answer) == "table" and type(answer.editing) == "table" then answer.editing else nil
			-- Without a list of settings panes an old Host can tell us how to
			-- open a new board, but not which existing board is safe to reuse.
			if (not list or editing) and focusBoard(fresh, hosts[s.id], kind, editing) then return end
			newBoard(fresh, hosts[s.id], if how == "beside" or how == "glimpse" then how else fallback, kind)
		end
		local asked = pcall(function()
			cx.hosts:send(s.id, { op = "open_how", list = list, version = if route then VERSION else nil, route = route }, TIMEOUT):next(opened)
		end)
		if not asked then opened(nil, true, cx) end
	end

	local function open(cx: WindowCx)
		local _, hosts = sync(cx)
		cancel()
		if not active then openFailed(cx); return end
		openSource(cx, active, hosts[active.id], false)
	end

	local function offered(id: string, act: string): boolean
		local view = widget
		if not view or not view.card then return false end
		for _, row in view.card do
			if row.id == id and row.actions and row.actions[1].id == act then return true end
		end
		return false
	end

	-- A poll may reorder the previews while locate is in flight. Check the
	-- current button for this session, not the old occupant of a row number.
	local function visible(s: Source, id: string, key: string): boolean
		if not s.data then return false end
		for i, row in s.data.rows do
			if row.id == id and row.key == key then return offered(s.epoch .. ":" .. i, key) end
		end
		return false
	end

	local function go(cx: WindowCx, s: Source, host: ManagedHost, ev: WidgetActionEvent, id: string)
		local requestId, window, route, ticket = click, cx:window_key(), s.route, s.epoch
		candidates = navigation.fileless(cx, host, id)
		cx.hosts:send(s.id, { op = "locate", version = VERSION, route = route, id = id, key = ev.act }, VISIT):next(function(reply, err, fresh)
			if requestId ~= click then return end
			local fileless = candidates
			candidates = nil
			if not fresh or fresh:window_key() ~= window then return end
			local _, hosts = sync(fresh)
			if requestId ~= click or byId[s.id] ~= s or ticket ~= s.epoch or route ~= s.route or not visible(s, id, ev.act) then return end
			local pane: number?, tab: number? = nil, nil
			if not err and type(reply) == "table" and reply.route == route and type(reply.file) == "string"
				and type(reply.shared) == "boolean" and type(reply.pane) == "number" then
				pane, tab = navigation.window_target(fresh, hosts[s.id], id, reply, api.sha256, fileless)
			end
			if not pane or not tab or (reply.shared and not navigation.single(fresh.session:layout(tab), pane)) then
				fresh:toast("error", i18n.t("widget.unavailable"))
			elseif not pcall(function() fresh.layout:focus(pane) end) or fresh.session:focused() ~= pane or fresh.hosts:current().id ~= s.id then
				fresh:toast("error", i18n.t("widget.unavailable"))
			elseif reply.unread == true then
				fresh.hosts:send(s.id, { op = "visited", version = VERSION, route = route, id = id, key = ev.act, pane = reply.pane }, VISIT)
			end
		end)
	end

	local function action(ev: WidgetActionEvent, cx: WindowCx): boolean
		if ev.widget ~= "board" then return false end
		local _, hosts = sync(cx)
		cancel()
		if not offered(ev.row, ev.act) then cx:toast("error", i18n.t("widget.unavailable")); return true end
		if ev.act == "next" then
			page = page % math.ceil(#sources / summary.PAGE) + 1
			repaint()
			return true
		end
		local prefix, index = string.match(ev.row, "^(%d+):(%d+)$")
		local group = string.match(ev.row, "^group%-%a+:(%d+)$")
		for _, s in sources do
			if ev.act == "open" and (ev.row == s.epoch or group == s.epoch) then
				openSource(cx, s, hosts[s.id], true)
				return true
			elseif prefix == s.epoch and index and s.data then
				local row = s.data.rows[tonumber(index) :: number]
				if row.id and row.key == ev.act then go(cx, s, hosts[s.id], ev, row.id); return true end
			end
		end
		return true
	end

	return { sync = sync, poll = poll, open = open, action = action, invalidate = invalidate,
		repaint = repaint, render = function() return widget end }
end

return toolbar
