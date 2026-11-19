--!strict
-- Every coding agent Tern runs on this machine, as the window reports it
-- (`cx.agents:list()`: working, waiting_input, idle, exited), plus the memory
-- Tern's own agent panel keeps on top: a turn that ended counts as done until
-- the agent works again or its pane gets the focus. Agent state exists only in
-- windows, so window.luau keeps this memory and writes it to a file in the
-- plugin's data folder, where the board block (host.luau) reads it. Pure Luau
-- with no `tern` access, so tests run under the plain `luau` CLI.

local agents = {}

agents.SCHEMA = "omp-session-board/agents@1"
agents.FILE = "agents.json"
-- A window rewrites the file at least this often; the board trusts it this long.
agents.HEARTBEAT_S = 5
agents.STALE_S = 15
-- The feed keeps an agent's last reply as one line, the way its card shows it:
-- untracked sessions' message bodies stay out of files (docs/contract.md).
agents.HEADLINE_CHARS = 160

-- One row of `cx.agents:list()`, as plain data.
export type Raw = {
	pane: number,
	state: string,
	cwd: string?,
	title: string?,
	command: string?,
	last_message: string?,
	delivery_error: string?,
}

-- What the board knows about one agent pane. Times are os.time().
export type Row = {
	pane: number,
	-- Tern's state seen last: working, waiting_input, idle or exited.
	state: string,
	-- When that state started.
	since: number,
	-- How the last turn ended ("done" or "failed"), until it is seen.
	turn: string?,
	-- agent_finished's result, held until the turn's end shows as idle.
	result: string?,
	-- Whether the pane had the focus since its turn ended.
	seen: boolean,
	title: string?,
	cwd: string?,
	command: string?,
	message: string?,
	error: string?,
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

-- Updates `memory` from the agents listed now; panes no longer listed are forgotten.
function agents.observe(memory: Memory, list: { Raw }, focused: number?, now: number)
	local present: { [string]: boolean } = {}
	for _, a in list do
		local key = tostring(a.pane)
		present[key] = true
		local m = memory[key]
		if m == nil then
			-- First sight: no turn to report.
			m = { pane = a.pane, state = a.state, since = now, seen = true }
			memory[key] = m
		elseif m.state ~= a.state then
			local busy = m.state == "working" or m.state == "waiting_input"
			if a.state == "working" then
				m.turn = nil
				m.result = nil
			elseif a.state == "idle" and busy then
				m.turn = m.result or "done"
				m.result = nil
				m.seen = a.pane == focused
			end
			m.state = a.state
			m.since = now
		end
		m.title = str(a.title)
		m.cwd = str(a.cwd)
		m.command = str(a.command)
		m.message = agents.headline(a.last_message)
		m.error = agents.headline(a.delivery_error)
	end
	for key in memory do
		if not present[key] then
			memory[key] = nil
		end
	end
end

-- Records `agent_finished`: a failed turn shows as failed; a result that
-- arrives after the idle state was seen updates the ended turn.
function agents.finished(memory: Memory, pane: number, result: string, focused: number?, now: number)
	if result ~= "done" and result ~= "failed" then
		return
	end
	local m = memory[tostring(pane)]
	if m == nil then
		memory[tostring(pane)] = { pane = pane, state = "idle", since = now, turn = result, seen = pane == focused }
	elseif m.state == "idle" then
		if m.turn ~= nil or result == "failed" then
			m.turn = result
			m.seen = m.seen and pane == focused
		end
	else
		m.result = result
	end
end

-- Marks `pane` seen (it got the focus). Returns true when that changed.
function agents.see(memory: Memory, pane: number): boolean
	local m = memory[tostring(pane)]
	if m and not m.seen then
		m.seen = true
		return true
	end
	return false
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
				since = r.since,
				turn = str(r.turn),
				result = str(r.result),
				seen = r.seen == true,
				title = str(r.title),
				cwd = str(r.cwd),
				command = str(r.command),
				message = agents.headline(str(r.message)),
				error = agents.headline(str(r.error)),
			}
		end
	end
	return memory
end

-- The activity a row stands for, in the backend's words (docs/contract.md):
-- waiting, working, done (an ended turn not seen yet) or idle; nil when exited.
function agents.activity(r: Row): string?
	if r.state == "exited" then
		return nil
	elseif r.state == "waiting_input" then
		return "waiting"
	elseif r.state == "working" then
		return "working"
	elseif r.turn and not r.seen then
		return "done"
	end
	return "idle"
end

-- Whether the row's agent is omp, the only kind the board can track.
function agents.is_omp(r: Row): boolean
	local c = r.command
	if not c then
		return false
	end
	local prog = string.match(c, "^%s*(%S+)") or ""
	return (string.match(prog, "([^/]+)$") or prog) == "omp"
end

return agents
