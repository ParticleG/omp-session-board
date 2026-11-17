--!strict
-- Session Board, window half: reads the backend's session state files
-- (docs/contract.md), shows them in one canvas, and handles hide/show,
-- delete, resume and go-to actions. `board.luau` holds the model,
-- `view.luau` the nodes.

local board = require("./board")
local view = require("./view")

local ID = tern.plugin.id
local OPEN = "plugin." .. ID .. ".open"
local TICK_MS = 2000
local MAX_STATE_BYTES = 4 * 1024 * 1024
local ABOUT = "Status of tracked agent sessions: goal, decisions, git work, current step, what waits on you and what comes next. "
	.. "Hide parks a card in the archive; Delete stops tracking it."

local function root(): string
	local explicit = tern.getenv("OMP_SESSION_BOARD_DIR")
	if explicit and explicit ~= "" then
		return explicit
	end
	local xdg = tern.getenv("XDG_STATE_HOME")
	local state = if xdg and xdg ~= "" then xdg else (tern.getenv("HOME") or "") .. "/.local/state"
	return state .. "/omp-session-board"
end

local DIR = root() .. "/v1"
local SESSIONS = DIR .. "/sessions"
local CONTROL = DIR .. "/control"
local EXPORT = tern.plugin.data .. "/rendered.json"

-- Last model and counts, for the status formatter (which may not call any cx).
local last_model: board.Model? = nil
local shown_counts = ""
local drawn: { [number]: string } = {}
local exported = ""

local function prefs(): board.Prefs
	local ok, raw = pcall(tern.kv.get, "prefs")
	local p: { [string]: any } = if ok and type(raw) == "table" then raw else {}
	local function set_of(v: any): { [string]: boolean }
		local out: { [string]: boolean } = {}
		if type(v) == "table" then
			for k, on in v do
				if on == true then
					out[tostring(k)] = true
				end
			end
		end
		return out
	end
	return {
		archived = set_of(p.archived),
		removing = set_of(p.removing),
		keep_exited = p.keep_exited ~= false,
	}
end

local function save_prefs(p: board.Prefs)
	local function obj(set: { [string]: boolean }): any
		return if next(set) == nil then tern.json.null else set
	end
	tern.kv.set("prefs", { archived = obj(p.archived), removing = obj(p.removing), keep_exited = p.keep_exited })
end

local function read_sessions(): { board.Session }
	local out: { board.Session } = {}
	if not tern.fs.exists(SESSIONS) then
		return out
	end
	for _, name in tern.fs.list(SESSIONS) do
		if string.sub(name, 1, 1) ~= "." and string.sub(name, -5) == ".json" then
			local ok, raw = pcall(function()
				return tern.json.decode(tern.fs.read(SESSIONS .. "/" .. name, MAX_STATE_BYTES))
			end)
			local s = if ok then board.parse(raw) else nil
			if s then
				table.insert(out, s)
			end
		end
	end
	return out
end

local function owned(cx: WindowCx): { number }
	local panes: { number } = {}
	for _, c in cx.canvas:list() do
		if c.owner == ID then
			table.insert(panes, c.pane)
		end
	end
	return panes
end

-- The rendered cards as plain data in the plugin's data folder, for scripts
-- and checks that compare the board with the state files.
local function export(model: board.Model)
	local function rows(cards: { board.Card }): any
		local out = tern.json.array()
		for _, c in cards do
			local cols = {}
			for _, col in c.columns do
				cols[col.key] = { text = col.text, status = col.status }
			end
			local decided = tern.json.array()
			for _, d in c.decided do
				table.insert(decided, d.text)
			end
			local commits = tern.json.array()
			for _, cm in c.commits do
				table.insert(commits, cm.sha)
			end
			local files = tern.json.array()
			for _, f in c.files do
				table.insert(files, { path = f.path, status = f.status })
			end
			table.insert(out, {
				id = c.id,
				title = c.title,
				status = c.status,
				turn = c.turn,
				columns = cols,
				decided = decided,
				commits = commits,
				files = files,
			})
		end
		return out
	end
	local text = tern.json.encode({ active = rows(model.active), archived = rows(model.archived), hidden_exited = model.hidden_exited }, true)
	if text ~= exported then
		tern.fs.write(EXPORT, text)
		exported = text
	end
end

local function tick(cx: WindowCx): board.Model
	local p = prefs()
	local sessions = read_sessions()
	-- A removal is done once its state file is gone.
	local present: { [string]: boolean } = {}
	for _, s in sessions do
		present[s.id] = true
	end
	local changed = false
	for id in p.removing do
		if not present[id] then
			p.removing[id] = nil
			p.archived[id] = nil
			changed = true
		end
	end
	if changed then
		save_prefs(p)
	end

	local model = board.build(sessions, p, os.time())
	last_model = model
	local c = string.format("%d/%d", model.counts.needs_you, model.counts.live)
	if c ~= shown_counts then
		shown_counts = c
		tern.chrome.refresh()
	end
	local change = { title = view.title(model), view = view.main(model) }
	local text = tern.json.encode(change)
	for _, pane in owned(cx) do
		if drawn[pane] ~= text then
			cx.canvas:set(pane, change)
			drawn[pane] = text
		end
	end
	export(model)
	return model
end

local function safe_tick(cx: WindowCx): board.Model?
	local ok, result = pcall(tick, cx)
	if not ok then
		tern.log.error("session-board tick failed:", result)
		return nil
	end
	return result
end

local function find(id: string): board.Card?
	local model = last_model
	if not model then
		return nil
	end
	for _, list in { model.active, model.archived } do
		for _, c in list do
			if c.id == id then
				return c
			end
		end
	end
	return nil
end

-- Writes a control request atomically: a temporary file renamed into place.
local function request_untrack(cx: WindowCx, id: string)
	tern.fs.mkdir(CONTROL)
	local final = CONTROL .. "/" .. id .. ".json"
	local tmp = CONTROL .. "/." .. id .. ".json.tmp"
	tern.fs.write(tmp, tern.json.encode({ schema = "omp-session-board/control@1", action = "untrack", at = os.date("!%Y-%m-%dT%H:%M:%S.000Z") }))
	tern.process.run({ "mv", "-f", tmp, final }, { timeout_ms = 5000 }, function(r: ProcessResult, cx2: WindowCx?)
		if r.status ~= 0 and cx2 then
			cx2:toast("error", "Session Board: removing tracking failed", r.stderr)
		end
	end)
end

local function delete(cx: WindowCx, c: board.Card)
	local p = prefs()
	p.removing[c.id] = true
	save_prefs(p)
	request_untrack(cx, c.id)
	if c.status ~= "live" then
		-- No backend runs to act on the request: remove the file now. The request
		-- stays so a later resume of this session keeps tracking off.
		pcall(tern.fs.remove, SESSIONS .. "/" .. c.id .. ".json")
	end
end

local function open(cx: WindowCx)
	local existing = owned(cx)[1]
	if existing then
		cx.layout:focus(existing)
		return
	end
	local model = safe_tick(cx)
	if model == nil then
		cx:toast("error", "Session Board did not open", "Reading the session files failed; see Tern's log.")
		return
	end
	local pane, err = cx.canvas:open({
		title = view.title(model),
		about = ABOUT,
		view = view.main(model),
		how = "beside",
		focus = false,
		dir = "right",
		ratio = 0.4,
	})
	if pane == nil then
		cx:toast("error", "Session Board did not open", err)
	end
end

local function focused_agent(cx: WindowCx): number?
	local pane = cx.session:focused()
	if pane == nil then
		return nil
	end
	for _, a in cx.agents:list() do
		if a.pane == pane then
			return pane
		end
	end
	return nil
end

local function send_board(cx: WindowCx, arg: string)
	local pane = focused_agent(cx)
	if pane == nil then
		cx:toast("info", "Focus an omp agent first", "Then run this command again.")
		return
	end
	local ok, err = pcall(function()
		cx.agents:ask(pane, "/board " .. arg)
	end)
	if not ok then
		cx:toast("error", "Session Board: the agent did not take the command", tostring(err))
	end
end

tern.command({ id = "open", title = "Session Board", icon = "layout", keys = { "ctrl+alt+shift+b" }, run = open })

tern.command({
	id = "track",
	title = "Session Board: track focused omp session",
	icon = "plus",
	run = function(cx: WindowCx)
		send_board(cx, "on")
	end,
})

tern.command({
	id = "untrack",
	title = "Session Board: stop tracking focused omp session",
	icon = "minus",
	run = function(cx: WindowCx)
		send_board(cx, "off")
	end,
})

tern.command({
	id = "keep_exited",
	title = "Session Board: keep exited sessions on or off",
	icon = "eye",
	run = function(cx: WindowCx)
		local p = prefs()
		p.keep_exited = not p.keep_exited
		save_prefs(p)
		cx:toast("info", if p.keep_exited then "Exited sessions stay on the board" else "Exited sessions are hidden")
		safe_tick(cx)
	end,
})

-- Runs one card action; false when `name` is not one. `remove` is Delete after its confirmation.
local function perform(cx: WindowCx, name: string, id: string): boolean
	local c = find(id)
	if c == nil then
		cx:toast("error", "That session is no longer on the board")
		return true
	end
	if name == "focus" then
		local pane = c.pane
		local info = if pane then cx.session:pane(pane) else nil
		if pane == nil or info == nil then
			cx:toast("error", "Its pane is gone", "The session may run outside this window.")
		else
			if info.parked == true then
				cx.layout:unpark(pane)
			end
			cx.layout:focus(pane)
		end
	elseif name == "resume" then
		local pane = cx.layout:new_tab({ cwd = c.resume_cwd, command = board.shell_join(c.resume_argv) })
		if pane == nil then
			cx:toast("error", "Could not open a tab to resume " .. c.title)
		end
	elseif name == "hide" or name == "show" then
		local p = prefs()
		if name == "hide" then
			p.archived[id] = true
		else
			p.archived[id] = nil
		end
		save_prefs(p)
	elseif name == "remove" then
		delete(cx, c)
	else
		return false
	end
	safe_tick(cx)
	return true
end

tern.on("canvas_action", function(ev: CanvasAction, cx: WindowCx): boolean?
	if ev.owner ~= ID then
		return false
	end
	local id = ev.value or ""
	if ev.act ~= "delete" then
		return perform(cx, ev.act, id)
	end
	local c = find(id)
	cx:pick({
		placeholder = "Stop tracking " .. (if c then c.title else id) .. "?",
		action = "confirm",
		icon = "trash",
		items = {
			{ label = "Delete tracking", detail = "removes it from the board; the omp session itself stays", icon = "trash", confirm = true },
			{ label = "Cancel", icon = "x" },
		},
	}):next(function(item: PickItem?, _err: string?, cx2: WindowCx?)
		if item and item.confirm == true and cx2 then
			perform(cx2, "remove", id)
		end
	end)
	return true
end)

-- The tick loop: each callback arms the next before it ticks, so a tick cut
-- off by the window budget does not stop the loop.
local function loop(cx: WindowCx?)
	tern.timer(TICK_MS, loop)
	if cx then
		safe_tick(cx)
	end
end
tern.timer(200, loop)

tern.chrome.status(function(_pane: StatusPaneInfo): { StatusSegment }?
	local model = last_model
	if model == nil or model.counts.needs_you == 0 then
		return nil
	end
	return { { text = model.counts.needs_you .. " need you", icon = "bell", tone = "warning", command = OPEN } }
end)
