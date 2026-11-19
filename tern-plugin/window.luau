--!strict
-- Session Board, window half: a palette command and key that open the board
-- block, a status line count of sessions waiting on you, and the feed of
-- agent states. The board itself is the host half's block (host.luau), so it
-- works in every window, including remote clients that do not have this
-- plugin installed; there it opens from the palette's block list.
--
-- Agent state exists only in windows (`cx.agents:list()`), so each window on
-- this machine writes the local agents to `<data>/agents.json` for the board
-- to list every agent, tracked or not. With no window open here, the board
-- shows the sessions the omp extension reports and says the rest is missing.

local agents = require("./agents")

local KIND = tern.plugin.id .. ".board"
local OPEN = "plugin." .. tern.plugin.id .. ".open"
local FEED = tern.plugin.data .. "/" .. agents.FILE
local TICK_MS = 1500
local MAX_FEED_BYTES = 1024 * 1024

local need = 0

local function open(cx: WindowCx)
	for _, p in cx.session:panes() do
		if (p :: any).block == KIND or (p :: any).kind == KIND then
			cx.layout:focus(p.pane)
			return
		end
	end
	if cx:new_block(KIND, nil, "beside", { focus = false, dir = "right", ratio = 0.4 }) == nil then
		cx:toast("error", "Session Board did not open", "The plugin's board block is not ready on this host.")
	end
end

tern.command({ id = "open", title = "Session Board", icon = "layout", keys = { "ctrl+alt+shift+b" }, run = open })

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
		-- Fields beyond tern.d.luau's (`host`, `alive`, `title`) come at runtime.
		local a: { [string]: any } = raw :: any
		if type(a.pane) == "number" and (type(a.host) ~= "number" or here == nil or a.host == here) then
			table.insert(out, {
				pane = a.pane,
				state = if a.alive == false then "exited" else str(a.state) or "idle",
				cwd = str(a.cwd),
				title = str(a.title),
				command = str(a.command),
				last_message = str(a.last_message),
				delivery_error = str(a.delivery_error),
			})
		end
	end
	return out
end

local function tick(cx: WindowCx)
	load_memory()
	local now = os.time()
	agents.observe(memory, local_agents(cx), cx.session:focused(), now)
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

tern.on("agent_state", function(_ev: AgentStateEvent, cx: WindowCx)
	safe_tick(cx)
end)

tern.on("agent_finished", function(ev: AgentFinishedEvent, cx: WindowCx)
	load_memory()
	agents.finished(memory, ev.pane, ev.result, cx.session:focused(), os.time())
	save_memory(os.time())
	safe_tick(cx)
end)

tern.on("focus", function(ev: FocusEvent, _cx: WindowCx)
	load_memory()
	if agents.see(memory, ev.pane) then
		save_memory(os.time())
	end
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

-- ---- status line ----

-- The board block writes what it shows; the count comes from there.
local function poll()
	tern.timer(3000, poll)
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

tern.chrome.status(function(_pane: StatusPaneInfo): { StatusSegment }?
	if need == 0 then
		return nil
	end
	return { { text = need .. " need you", icon = "bell", tone = "warning", command = OPEN } }
end)
