--!strict
-- Every coding agent Tern runs on this machine, as Tern reports it. A window
-- lists agents with `cx.agents:list()`: the state (working, waiting_input,
-- idle, exited) and `alert`, the unseen mark of Tern's inbox, which makes an
-- idle agent with an unseen finished turn "done" here as in the inbox. Tern
-- keeps both; the board adds only when each state started, which Tern does not
-- report. Agent state exists only in windows, so window.luau writes this to a
-- file in the plugin's data folder, where the board block (host.luau) reads
-- it. With no window open here, the board falls back to the daemon's
-- `tern inspect`: omp panes, working or idle. Pure Luau with no `tern` access,
-- so tests run under the plain `luau` CLI.

local agents = {}

agents.SCHEMA = "omp-session-board/agents@2"
agents.FILE = "agents.json"
-- A window rewrites the file at least this often; the board trusts it this long.
agents.HEARTBEAT_S = 5
agents.STALE_S = 15
-- The feed keeps an agent's last reply as one line, the way its card shows it:
-- untracked sessions' message bodies stay out of files (docs/contract.md).
agents.HEADLINE_CHARS = 160

-- One agent as Tern reports it, as plain data.
export type Raw = {
	pane: number,
	-- working, waiting_input, idle or exited.
	state: string,
	-- Tern's unseen mark (an inbox entry the user has not looked at).
	alert: boolean,
	cwd: string?,
	title: string?,
	last_message: string?,
	delivery_error: string?,
	file_digest: string?,
}

-- What the board knows about one agent pane. Times are os.time().
export type Row = {
	pane: number,
	state: string,
	alert: boolean,
	-- When the state started, as far as the board saw it.
	since: number,
	title: string?,
	cwd: string?,
	message: string?,
	error: string?,
	file_digest: string?,
}

export type Memory = { [string]: Row }

local function str(v: any): string?
	return if type(v) == "string" and v ~= "" then v else nil
end

-- The first non-blank line of `text`, trimmed and cut to HEADLINE_CHARS characters.
function agents.headline(text: string?): string?
	if text == nil then
		return nil
	end
	for line in string.gmatch(text, "[^\n]+") do
		local t = string.match(line, "^%s*(.-)%s*$") or ""
		if t ~= "" then
			local n = utf8.len(t)
			if n == nil or n <= agents.HEADLINE_CHARS then
				return t
			end
			return string.sub(t, 1, (utf8.offset(t, agents.HEADLINE_CHARS) :: number) - 1) .. "…"
		end
	end
	return nil
end

-- Bound the work before looking for a non-blank line, even on a huge column.
function agents.preview(text: string?): string?
	if not text then return nil end
	local limit = agents.HEADLINE_CHARS * 2
	if #text > limit then
		local stop = utf8.offset(text, limit + 1)
		if stop then text = string.sub(text, 1, stop - 1) end
	end
	return agents.headline(text)
end

-- Updates `memory` from the agents listed now; panes no longer listed are
-- forgotten. A state seen first, or changed, starts at `now` unless `started`
-- says when it began.
function agents.observe(memory: Memory, list: { Raw }, now: number, started: { [number]: number }?)
	local present: { [string]: boolean } = {}
	for _, a in list do
		local key = tostring(a.pane)
		present[key] = true
		local m = memory[key]
		if m == nil or m.state ~= a.state or m.file_digest ~= a.file_digest then
			local at = if started then started[a.pane] else nil
			m = { pane = a.pane, state = a.state, alert = a.alert, since = at or now }
			memory[key] = m
		end
		m.alert = a.alert
		m.file_digest = a.file_digest
		m.title = str(a.title)
		m.cwd = str(a.cwd)
		m.message = agents.headline(a.last_message)
		m.error = agents.headline(a.delivery_error)
	end
	for key in memory do
		if not present[key] then
			memory[key] = nil
		end
	end
end

-- The rows in pane order, for the file.
function agents.rows(memory: Memory): { Row }
	local out: { Row } = {}
	for _, m in memory do
		table.insert(out, m)
	end
	table.sort(out, function(a: Row, b: Row): boolean
		return a.pane < b.pane
	end)
	return out
end

-- A decoded file's rows as memory; anything malformed is skipped.
function agents.decode(raw: any): Memory
	local memory: Memory = {}
	if type(raw) ~= "table" or raw.schema ~= agents.SCHEMA or type(raw.agents) ~= "table" then
		return memory
	end
	for _, r in raw.agents do
		if type(r) == "table" and type(r.pane) == "number" and type(r.state) == "string" and type(r.since) == "number" then
			memory[tostring(r.pane)] = {
				pane = r.pane,
				state = r.state,
				alert = r.alert == true,
				since = r.since,
				title = str(r.title),
				cwd = str(r.cwd),
				message = agents.headline(str(r.message)),
				error = agents.headline(str(r.error)),
				file_digest = str(r.file_digest),
			}
		end
	end
	return memory
end

-- The activity a row stands for, in the backend's words (docs/contract.md):
-- waiting, working, done (idle with an unseen finished turn) or idle; nil when exited.
function agents.activity(r: Row): string?
	if r.state == "exited" then
		return nil
	elseif r.state == "waiting_input" then
		return "waiting"
	elseif r.state == "working" then
		return "working"
	elseif r.alert then
		return "done"
	end
	return "idle"
end

function agents.session_id(file: string?): string?
	return if file then string.match(file, "_([%x%-]+)%.jsonl$") else nil
end

-- Resolve a click against a fresh inspection, not the pane saved by the extension.
-- The same file can be open twice, or still listed on an exited pane.
function agents.target(tree: any, id: string, file: string, client: number, window: string): number?
	if type(tree) ~= "table" or type(tree.panes) ~= "table" or type(tree.sessions) ~= "table"
		or type(tree.clients) ~= "table" then return nil end
	-- An empty window key is valid even when the last client has left.
	local connected, shared = false, false
	for _, c in tree.clients do
		if (c.kind == "window" or c.kind == "remote") and c.window == window then
			if c.conn == client then connected = true else shared = true end
		end
	end
	if not connected then return nil end
	local found: number? = nil
	for _, p in tree.panes do
		if type(p) ~= "table" or type(p.pane) ~= "number" then return nil end
		if type(p.exited) ~= "number" and agents.session_id(str(p.omp_session_file)) == id then
			if found or p.hibernated or p.omp_session_file ~= file then return nil end
			found = p.pane
		end
	end
	if not found then return nil end
	-- The inventory includes detached and parked programs. Only tabs are reachable.
	for _, session in tree.sessions do
		for _, tab in session.tabs do
			for _, block in tab.blocks do
				if block.id == found and block.live and not block.hibernated then
					-- Each client keeps its own active tab, but Tern syncs a
					-- split's focused block even without an explicit reveal.
					if shared and #tab.blocks > 1 then return nil end
					return found
				end
			end
		end
	end
	return nil
end

-- Window pane IDs are opaque, particularly on remote hosts. Map the verified
-- file back to an agent in this window, not a number from the daemon.
function agents.window_target(list: { AgentBlock }, panes: { number }, id: string, file: string, digest: (string) -> string): number?
	local found: number? = nil
	for _, a in list do
		local path = a.omp_session_file
		if a.state ~= "exited" and path and agents.session_id(path) == id and table.find(panes, a.pane) then
			if found or digest(path) ~= file then return nil end
			found = a.pane
		end
	end
	return found
end

-- A custom tab name is what the sidebar shows instead of the agent's title.
function agents.locations(tree: any): ({ [number]: string }, { [number]: string })
	local out: { [number]: string } = {}
	local files: { [number]: string } = {}
	for _, p in tree.panes do
		if type(p) == "table" and type(p.pane) == "number" and type(p.omp_session_file) == "string"
			and type(p.exited) ~= "number" and not p.hibernated then
			files[p.pane] = p.omp_session_file
		end
	end
	if type(tree.sessions) ~= "table" then return out, files end
	for _, session in tree.sessions do
		local name = agents.preview(str(session.name))
		if not name or type(session.tabs) ~= "table" then continue end
		for _, tab in session.tabs do
			if type(tab.number) ~= "number" or type(tab.blocks) ~= "table" then continue end
			local alias = agents.preview(str(tab.name))
			local label = name .. " › " .. tab.number .. (if alias then " · " .. alias else "")
			for _, block in tab.blocks do
				if type(block.id) == "number" then out[block.id] = label end
			end
		end
	end
	return out, files
end

-- The omp panes of a `tern inspect --json` answer, for when no window reports
-- agents: working or idle (the daemon tells no more), and when the pane last
-- printed. Also the omp session id of every pane, false for other panes.
function agents.from_inspect(tree: any, now: number): ({ Raw }, { [number]: number }, { [number]: string | false })
	local list: { Raw } = {}
	local quiet_since: { [number]: number } = {}
	local omp_of: { [number]: string | false } = {}
	if type(tree) ~= "table" or type(tree.panes) ~= "table" then
		return list, quiet_since, omp_of
	end
	for _, p in tree.panes do
		if type(p) == "table" and type(p.pane) == "number" then
			local id = agents.session_id(str(p.omp_session_file))
			omp_of[p.pane] = id or false
			-- `exited` is the exit status, or JSON null (not nil) while the program runs.
			if id and type(p.exited) ~= "number" then
				table.insert(list, {
					pane = p.pane,
					state = if p.working == true then "working" else "idle",
					alert = false,
					cwd = str(p.cwd),
					title = str(p.title),
				})
				if type(p.quiet_ms) == "number" then
					quiet_since[p.pane] = now - p.quiet_ms // 1000
				end
			end
		end
	end
	return list, quiet_since, omp_of
end

return agents
