--!strict
-- One Window toolbar; each Host owns its board, projection and pane identities.
local agents = require("./agents")
local width = require("./cardwidth")
local i18n = require("./i18n")
local navigation = require("./navigation")
local toolbar = require("./toolbar")
local OPEN = "plugin." .. tern.plugin.id .. ".open"
local WIDGET = "board"
local TICK_MS = 1500
local TIMEOUT = { timeout_ms = 2000 }
local posted: { [string]: string } = {}

local function notifications(cx: WindowCx, source: string, changes: any)
	local active = if changes then changes.active else nil
	for id, notification in posted do
		if not active or not active[id] then
			cx:remove_notification(notification)
			posted[id] = nil
		end
	end
	if not changes then return end
	for _, item in changes.notices do
		local id = tern.sha256(source .. "\n" .. item.id)
		local status = if item.status == "review" then i18n.t("widget.review") else i18n.t("groups." .. item.status .. ".title")
		local title = status .. " · " .. item.title
		if changes.background and cx:notify({ id = id, title = title, body = item.body }) then
			posted[item.id] = id
		elseif changes.foreground then
			cx:toast(if item.status == "review" then "info" else "warning", title, item.body)
		end
	end
end

local bar = toolbar.new(tern, notifications)
tern.on("widget_action", bar.action)
tern.on("notification_action", function(ev: NotificationActionEvent, cx: WindowCx)
	bar.sync(cx)
	for id, notification in posted do
		if notification == ev.id then
			posted[id] = nil
			bar.open(cx)
			return
		end
	end
end)

local function register()
	local title = i18n.t("window.board")
	tern.command({ id = "open", title = title, group = title, icon = "kanban", run = bar.open })
	-- The same id as the Host provider: the editor sees exactly one widget.
	tern.chrome.widget(WIDGET, {
		name = title, description = i18n.t("window.description"), icon = "kanban",
		render = bar.render,
	})
end

-- Only machine-local preferences and the effective local keymap use KV.
-- Never read the client's open_how for another Host.
local publishedKeys: string? = nil
local appliedWidth: number? = nil
local function applyWidth()
	local px = width.read(tern.kv.get)
	if px ~= appliedWidth then
		tern.css("card-width", '.wgc[data-widget="session-board/board"] { width: ' .. px .. 'px; }')
		appliedWidth = px
	end
end

local function preferences(cx: WindowCx)
	applyWidth()
	local old = i18n.language()
	local language = i18n.set_language(tern.kv.get("language"))
	if old ~= language then
		bar.repaint()
		register()
	end
	local list = tern.json.array()
	for chord, actions in cx.actions:keys() do
		if table.find(actions, OPEN) then
			table.insert(list, chord)
		end
	end
	table.sort(list)
	local encoded = tern.json.encode(list)
	if encoded ~= publishedKeys then
		tern.kv.set("open_keys", list)
		publishedKeys = encoded
	end
end

-- Agent observations never leave this machine. cx.agents:list() is global
-- across attached sessions, so use the local Host's positive membership,
-- not a missing/unknown host field, as evidence for every pane.
local memory: agents.Memory = {}
local feedHost: number? = nil
local acknowledged: string? = nil
local sentAt = 0
local sending = false
local function sample(cx: WindowCx)
	if sending then
		return
	end
	local here: ManagedHost? = nil
	for _, host in cx.hosts:list() do
		if host.kind == "local" and host.state == "connected" then
			here = host
			break
		end
	end
	if not here or here.id ~= feedHost then
		table.clear(memory)
		acknowledged = nil
		feedHost = if here then here.id else nil
	end
	if not here then
		return
	end
	local membership: { [number]: boolean } = {}
	for _, pane in here.panes do
		membership[pane] = true
	end
	local list: { agents.Raw } = {}
	for _, raw in cx.agents:list() do
		local a: any = raw
		if membership[a.pane] and (a.host == nil or a.host == here.id) and a.alive ~= false and a.state ~= "exited" then
			local pane = cx.session:pane(a.pane)
			table.insert(list, {
				pane = a.pane, state = a.state, busy = a.busy,
				file_digest = if a.omp_session_file and a.omp_session_file ~= "" then tern.sha256(a.omp_session_file) else nil,
				alert = a.alert == true or (pane ~= nil and pane.alert == true), cwd = a.cwd, title = a.title or (if pane then pane.title else nil),
				last_message = if type(a.last_message) == "string" then a.last_message else nil,
				delivery_error = if type(a.delivery_error) == "string" then a.delivery_error else nil,
			})
		end
	end
	local now = os.time()
	agents.observe(memory, list, now)
	local rows = tern.json.array(agents.rows(memory))
	local encoded = tern.json.encode(rows)
	if encoded == acknowledged and now - sentAt < agents.HEARTBEAT_S then
		return
	end
	sending = true
	cx.hosts:send(here.id, { op = "agents", version = navigation.VERSION, key = cx:window_key(), agents = rows }, TIMEOUT):next(function(reply, err)
		sending = false
		if not err and type(reply) == "table" and reply.ok == true then
			acknowledged, sentAt = encoded, now
		end
	end)
end

register()
applyWidth()
-- Keep the binding independent of translated command replacements.
tern.bind("ctrl+alt+shift+z", OPEN)
-- The status line is local even when the toolbar combines several hosts.
tern.chrome.status(function(pane: StatusPaneInfo): { StatusSegment }?
	local count = bar.localNeed()
	if count == 0 or pane.pane >= 2 ^ 44 then return nil end
	return { { text = i18n.t("window.need_you", { count = count }), icon = "bell", tone = "warning", command = OPEN } }
end)
tern.on("locale", function()
	register()
	bar.repaint()
end)
tern.on("focus", function(_, cx: WindowCx)
	if bar.sync(cx) then bar.poll(cx) end
end)

tern.on("command_started", bar.invalidate)
tern.on("command_finished", bar.invalidate)
tern.on("pane_closed", bar.invalidate)
local sampleQueued = false
tern.on("agent_state", function(ev: AgentStateEvent)
	if not ev.old or ev.old == "exited" or ev.new == "exited" then bar.invalidate(ev) end
	if not sampleQueued then
		sampleQueued = true
		tern.timer(80, function(cx)
			sampleQueued = false
			if cx then
				sample(cx)
			end
		end)
	end
end)

local settingsTick = true
local function loop(cx: WindowCx?)
	tern.timer(TICK_MS, loop)
	if not cx then
		return
	end
	if settingsTick then
		preferences(cx)
	end
	settingsTick = not settingsTick
	bar.poll(cx)
	sample(cx)
end
tern.timer(200, loop)
