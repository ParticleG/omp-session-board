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
local toolbar = require("./toolbar")

local bar = toolbar.new(tern)
local OPEN = "plugin." .. tern.plugin.id .. ".open"
local FEED = tern.plugin.data .. "/" .. agents.FILE
local TICK_MS = 1500
local MAX_FEED_BYTES = 1024 * 1024
-- This machine's pane ids stay below; a remote host's carry a tag above it.
local REMOTE_PANES = 2 ^ 44

local need = 0

-- A Window widget wins over the count-only Host provider of the same id.
-- Leave that provider in place on older clients without interactive cards.
local interactive = pcall(function()
	tern.on("command_started", bar.invalidate)
	tern.on("command_finished", bar.invalidate)
	tern.on("pane_closed", bar.invalidate)
	tern.on("widget_action", bar.action)
end) and tern.sha256 ~= nil

local function register_open(keys: { string }?)
	local title = i18n.t("window.board")
	tern.command({ id = "open", title = title, group = title, icon = "columns", keys = keys, run = bar.open })
	if interactive then
		tern.chrome.widget("board", {
			name = title, description = i18n.t("widget.description"), icon = "columns", render = bar.render,
		})
	end
end
-- A chord Tern's defaults leave free: Tern leaves a plugin's bind out when they bind the same keys. As of 1.0.2
-- that is every ctrl+alt+shift letter but q and z, some of them not in its docs.
register_open({ "ctrl+alt+shift+z" })
tern.on("locale", function()
	-- Replacing the row preserves the chord registered at startup.
	register_open(nil)
	if interactive then bar.repaint() else tern.chrome.refresh() end
end)

-- The board's own language (Settings › General › Language), which the host half keeps in tern.kv.
local language: string? = nil
local function follow_language()
	local ok, tag = pcall(tern.kv.get, "language")
	local picked = i18n.set_language(if ok then tag else nil)
	if picked ~= language then
		language = picked
		register_open(nil)
		if interactive then bar.repaint() else tern.chrome.refresh() end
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
		if type(a.pane) == "number" and a.pane < REMOTE_PANES and (a.host == nil or a.host == here) then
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

tern.on("agent_state", function(ev: AgentStateEvent, cx: WindowCx)
	if not ev.old or ev.old == "exited" or ev.new == "exited" then bar.invalidate(ev) end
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

tern.on("focus", function(_, cx: WindowCx)
	if interactive and bar.sync(cx) then bar.poll(cx) end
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
		if interactive then bar.poll(cx) end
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
