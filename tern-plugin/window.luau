--!strict
-- Session Board, window half: a palette command and key that open the board
-- block (the host half's widget runs it too), a status line count of this
-- machine's sessions waiting on you, and the feed of agent states. The board
-- itself is the host half's block (host.luau), so it
-- works in every window, including remote clients that do not have this
-- plugin installed; there it opens from the palette's block list.
--
-- Agent state exists only in windows (`cx.agents:list()`), so each window on
-- this machine writes the local agents to `<data>/agents.json` for the board
-- to list every agent, tracked or not. With no window open here, the board
-- asks the daemon (`tern inspect`) and shows omp panes as working or idle.

local agents = require("./agents")
local width = require("./cardwidth")
local i18n = require("./i18n")
local navigation = require("./navigation")

local KIND = tern.plugin.id .. ".board"
local OPEN = "plugin." .. tern.plugin.id .. ".open"
local FEED = tern.plugin.data .. "/" .. agents.FILE
local TICK_MS = 1500
local MAX_FEED_BYTES = 1024 * 1024
-- This machine's pane ids stay below; a remote host's carry a tag above it.
local REMOTE_PANES = 2 ^ 44

local need = 0

-- Opens a board on the current host. `how` is Settings › General › Open the board: a split beside the focused
-- pane, or a floating window over the tab (Tern's glimpse: a click outside or Esc closes it, dragging its
-- header keeps it).
local function open_new(cx: WindowCx, how: any)
	local pane = if how == "glimpse"
		then cx:new_block(KIND, nil, "glimpse", { focus = true })
		else cx:new_block(KIND, nil, "beside", { focus = false, dir = "right", ratio = 0.4 })
	if pane == nil then
		cx:toast("error", i18n.t("window.open_failed"), i18n.t("window.block_not_ready"))
	end
end

-- Goes to the current host's board, or opens one there: a board on another host shows that host's sessions.
local function open(cx: WindowCx, current: () -> boolean)
	local host = cx.hosts:current()
	local here: { [number]: boolean } = {}
	for _, id in host.panes do
		here[id] = true
	end
	for _, p in cx.session:panes() do
		if here[p.pane] and ((p :: any).block == KIND or (p :: any).kind == KIND) then
			cx.layout:focus(p.pane)
			return
		end
	end
	local ok, own = pcall(tern.kv.get, "open_how")
	local how = if ok then own else nil
	if host.kind == "local" then
		open_new(cx, how)
		return
	end
	-- A remote host's board follows that host's setting; without an answer, this machine's.
	local asked = pcall(function()
		cx.hosts:send(host.id, { op = "open_how" }, { timeout_ms = 3000 }):next(function(answer: any, err: any, later: WindowCx?)
			if current() and later and later.hosts:current().id == host.id then
				open_new(later, if err then how else answer)
			end
		end)
	end)
	if not asked then
		open_new(cx, how)
	end
end

local requests = navigation.requests(open)
local card: WidgetView? = nil
local function register_widget()
	tern.chrome.widget("board", if card then {
		name = i18n.t("window.board"),
		description = i18n.t("widget.description"),
		icon = "columns",
		render = function(): WidgetView? return card end,
	} else nil)
end

local function register_open(keys: { string }?)
	local title = i18n.t("window.board")
	tern.command({ id = "open", title = title, group = title, icon = "columns", keys = keys, run = requests.open })
	if card then register_widget() end
end
-- A chord Tern's defaults leave free: Tern leaves a plugin's bind out when they bind the same keys. As of 1.0.2
-- that is every ctrl+alt+shift letter but q and z, some of them not in its docs.
register_open({ "ctrl+alt+shift+z" })
tern.on("locale", function()
	-- Replacing the row preserves the chord registered at startup.
	register_open(nil)
	tern.chrome.refresh()
end)

-- The board's own language (Settings › General › Language), which the host half keeps in tern.kv.
local language: string? = nil
local function follow_language()
	local ok, tag = pcall(tern.kv.get, "language")
	local picked = i18n.set_language(if ok then tag else nil)
	if picked ~= language then
		language = picked
		register_open(nil)
		tern.chrome.refresh()
	end
end
follow_language()

-- Only the initial width belongs to this machine. Dragging changes the open
-- card's inline width, not the preference or the next card.
local applied_width: number? = nil
local function follow_width()
	if not tern.css then return end
	local px = width.read(tern.kv.get)
	if px ~= applied_width then
		tern.css("card-width", '.wgc[data-widget="session-board/board"] { --sb-card-width: ' .. px .. 'px; }')
		applied_width = px
	end
end
follow_width()

-- The board's shortcut in effect, for its settings page: Tern's keymap is read in windows only, so this half
-- keeps it in tern.kv. Settings › Keyboard changes it; the next poll publishes the change.
local published_keys: string? = nil
local function publish_keys(cx: WindowCx)
	local list = tern.json.array()
	for chord, actions in cx.actions:keys() do
		if table.find(actions, OPEN) then
			table.insert(list, chord)
		end
	end
	table.sort(list)
	local encoded = tern.json.encode(list)
	if encoded ~= published_keys then
		tern.kv.set("open_keys", list)
		published_keys = encoded
	end
end

-- ---- the agent feed ----

local memory: agents.Memory = {}
local written = ""
local written_at = 0
local local_host: number? = nil

-- Every window on this machine writes the same file: start from what was
-- written last, so a pane another window saw focused stays seen.
local function load_memory()
	local ok, raw = pcall(function()
		return tern.json.decode(tern.fs.read(FEED, MAX_FEED_BYTES))
	end)
	if ok and type(raw) == "table" then
		memory = agents.decode(raw)
	end
end

local function save_memory(now: number)
	local rows = tern.json.encode(agents.rows(memory))
	if rows == written and now - written_at < agents.HEARTBEAT_S then
		return
	end
	local ok, err = pcall(function()
		tern.fs.mkdir(tern.plugin.data)
		local list = tern.json.array()
		for _, r in agents.rows(memory) do
			table.insert(list, r)
		end
		tern.fs.write(FEED, tern.json.encode({ schema = agents.SCHEMA, at = now, agents = list }))
	end)
	if ok then
		written = rows
		written_at = now
	else
		tern.log.error("session-board: writing the agent feed failed:", err)
	end
end

local function host_id(cx: WindowCx): number?
	if local_host == nil then
		local ok, hosts = pcall(function()
			return cx.hosts:list()
		end)
		if ok then
			for _, h in hosts do
				if h.kind == "local" then
					local_host = h.id
				end
			end
		end
	end
	return local_host
end

local function str(v: any): string?
	return if type(v) == "string" then v else nil
end

-- This machine's agents: the board's Go and Track act on local panes only.
local function local_agents(cx: WindowCx): { agents.Raw }
	local here = host_id(cx)
	local out: { agents.Raw } = {}
	for _, raw in cx.agents:list() do
		-- Fields beyond tern.d.luau's (`host`, `alive`, `title`, `alert`) come at runtime.
		local a: { [string]: any } = raw :: any
		if type(a.pane) == "number" and (type(a.host) ~= "number" or here == nil or a.host == here) then
			table.insert(out, {
				pane = a.pane,
				state = if a.alive == false then "exited" else str(a.state) or "idle",
				alert = a.alert == true,
				cwd = str(a.cwd),
				title = str(a.title),
				last_message = str(a.last_message),
				delivery_error = str(a.delivery_error),
				file_digest = if type(a.omp_session_file) == "string" and a.omp_session_file ~= "" and tern.sha256
					then tern.sha256(a.omp_session_file) else nil,
			})
		end
	end
	return out
end

local function tick(cx: WindowCx)
	load_memory()
	local now = os.time()
	agents.observe(memory, local_agents(cx), now)
	save_memory(now)
end

local function safe_tick(cx: WindowCx)
	local ok, err = pcall(function()
		tick(cx)
	end)
	if not ok then
		tern.log.error("session-board: agent feed tick failed:", err)
	end
end

-- A shell may start another agent before the host answers a click.
tern.on("agent_state", function(ev: AgentStateEvent, cx: WindowCx)
	if not ev.old or ev.old == "exited" or ev.new == "exited" then requests.invalidate(ev) end
	safe_tick(cx)
end)

-- Arms the next timer before ticking: a tick cut off by the window budget
-- would otherwise end the loop.
local function loop(cx: WindowCx?)
	tern.timer(TICK_MS, loop)
	if cx then
		safe_tick(cx)
	end
end
tern.timer(200, loop)

-- ---- the interactive widget ----

-- A window's widget wins over the host's count-only widget of the same id.
-- Ask only the current host, on the existing status tick. Responses from a
-- previous host or connection must not restore its card or steal focus.
local source = -1
local online = false
local pending = false
local generation = 0
local probe_after = 0
local function show_widget(view: WidgetView?)
	if not view and not card then return end
	local changed = (card == nil) ~= (view == nil)
	card = view
	if changed then
		register_widget()
	else
		tern.chrome.refresh()
	end
end

local interactive = false
local function widget(cx: WindowCx, only_changed: boolean)
	local host = cx.hosts:current()
	local connected = host.state == "connected"
	if host.id ~= source or connected ~= online then
		if source ~= -1 then requests.begin(nil) end
		source, online = host.id, connected
		generation += 1
		probe_after = 0
		pending = false
		show_widget(if online then nil else {
			text = i18n.t("widget.offline"), tone = "muted", title = i18n.t("widget.machine", { name = host.name }),
		})
	elseif only_changed then
		return
	end
	if not interactive or not online or pending or os.time() < probe_after then return end
	local ticket = generation
	pending = true
	local ok = pcall(function()
		cx.hosts:send(source, { op = "widget", generation = ticket }, { timeout_ms = 2500 }):next(function(view, err, fresh)
			if ticket ~= generation then return end
			pending = false
			if not fresh then return end
			local now = fresh.hosts:current()
			if now.id ~= source or now.state ~= "connected" then
				widget(fresh, true)
			elseif err or type(view) ~= "table" or type(view.card) ~= "table" then
				-- An older host handles open_how but never answers widget.
				probe_after = os.time() + 60
				show_widget(nil)
			else
				view.command = OPEN
				show_widget(view)
			end
		end)
	end)
	if not ok then
		pending = false
		probe_after = os.time() + 60
		show_widget(nil)
	end
end

local function offered(ev: WidgetActionEvent): boolean
	local view = card
	if not view or not view.card then return false end
	for _, row in view.card do
		if row.id == ev.row and row.actions and row.actions[1] and row.actions[1].id == ev.act then return true end
	end
	return false
end

local function visit(ev: WidgetActionEvent, cx: WindowCx): boolean
	if ev.widget ~= "board" then return false end
	local host = cx.hosts:current()
	local function unavailable(c: WindowCx)
		c:toast("error", i18n.t("widget.unavailable"))
	end
	if host.id ~= source or host.state ~= "connected" or not offered(ev) or not tern.sha256 then
		requests.begin(nil)
		unavailable(cx)
		return true
	end
	if ev.act == "open" then
		-- Preserve any settings drafts and reveal a session list, not a settings page.
		local request = requests.begin(nil)
		cx.hosts:send(source, { op = "open_how", list = true }, { timeout_ms = 3000 }):next(function(reply, err, fresh)
			if not requests.take(request) or not fresh then return end
			local now = fresh.hosts:current()
			if now.id ~= source or now.state ~= "connected" then return end
			if err or type(reply) ~= "table" or type(reply.editing) ~= "table" then
				unavailable(fresh)
				return
			end
			for _, p in fresh.session:panes() do
				if p.block ~= KIND and (p :: any).kind ~= KIND then continue end
				if not table.find(now.panes, p.pane) then continue end
				local editing = false
				for _, pane in reply.editing do
					if navigation.samePlace(p.pane, now, pane) then editing = true; break end
				end
				if not editing then fresh.layout:focus(p.pane); return end
			end
			open_new(fresh, reply.how)
		end)
		return true
	end
	local window = cx:window_key()
	local request = requests.begin(navigation.fileless(cx, host, ev.row))
	cx.hosts:send(source, { op = "locate", id = ev.row, key = ev.act }, { timeout_ms = 5000 }):next(function(reply, err, fresh)
		local current, fileless = requests.take(request)
		if not current or not fresh or fresh:window_key() ~= window then return end
		local now = fresh.hosts:current()
		if now.id ~= source or now.state ~= "connected" or not offered(ev) then return end
		if err or type(reply) ~= "table" or type(reply.file) ~= "string"
			or type(reply.pane) ~= "number" or type(reply.shared) ~= "boolean" then
			unavailable(fresh)
			return
		end
		local pane, tab = navigation.window_target(fresh, now, ev.row, reply, tern.sha256, fileless)
		if not pane or not tab or (reply.shared and not navigation.single(fresh.session:layout(tab), pane)) then
			unavailable(fresh)
			return
		end
		local ok = pcall(function() fresh.layout:focus(pane) end)
		if not ok or fresh.session:focused() ~= pane or fresh.hosts:current().id ~= source then
			unavailable(fresh)
		elseif reply.unread == true then
			fresh.hosts:send(source, { op = "visited", id = ev.row, key = ev.act, pane = reply.pane }, { timeout_ms = 5000 })
		end
	end)
	return true
end

interactive = pcall(function()
	tern.on("command_started", requests.invalidate)
	tern.on("command_finished", requests.invalidate)
	tern.on("pane_closed", requests.invalidate)
	tern.on("widget_action", visit)
end)
tern.on("focus", function(_, cx: WindowCx)
	if interactive then widget(cx, true) end
end)

-- ---- status line ----

-- The host half writes what the board shows, open or not; the count comes from there.
local function poll(cx: WindowCx?)
	tern.timer(3000, poll)
	follow_language()
	follow_width()
	if cx then
		local ok, err = pcall(function()
			publish_keys(cx)
		end)
		if not ok then
			tern.log.error("session-board: publishing the shortcut failed:", err)
		end
		widget(cx, false)
	end
	local ok, raw = pcall(function()
		return tern.json.decode(tern.fs.read(tern.plugin.data .. "/rendered.json", 4 * 1024 * 1024))
	end)
	local n = 0
	if ok and type(raw) == "table" and type(raw.groups) == "table" and type(raw.groups.need) == "table" then
		n = #raw.groups.need
	end
	if n ~= need then
		need = n
		tern.chrome.refresh()
	end
end
tern.timer(500, poll)

tern.chrome.status(function(pane: StatusPaneInfo): { StatusSegment }?
	-- The count is this machine's, and the click opens the focused host's board.
	if need == 0 or pane.pane >= REMOTE_PANES then
		return nil
	end
	return { { text = i18n.t("window.need_you", { count = need }), icon = "bell", tone = "warning", command = OPEN } }
end)
