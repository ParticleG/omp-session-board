--!strict
-- Every coding agent Tern runs on this machine, as Tern reports it. A window
-- lists agents with `cx.agents:list()`: the state (working, waiting_input,
-- idle, exited) and `alert`, the unseen mark of Tern's inbox, which makes an
-- idle agent with an unseen finished turn "done" here as in the inbox. Tern
-- keeps both; the board adds only when each state started, which Tern does not
-- report. Each local window sends its observations to the host independently.
-- Without a fresh window the host uses `tern inspect`: omp panes, working or idle.

local agents = {}

-- A window publishes at least this often; a closed window ages out on its own.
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
	busy: boolean?,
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

-- Updates `memory` from the agents listed now; panes no longer listed are
-- forgotten. A state seen first, or changed, starts at `now` unless `started`
-- says when it began.
function agents.observe(memory: Memory, list: { Raw }, now: number, started: { [number]: number }?)
	local present: { [string]: boolean } = {}
	for _, a in list do
		local key = tostring(a.pane)
		present[key] = true
		local m = memory[key]
		-- Tern includes unacknowledged prompts in "working" and delivery
		-- errors in "waiting_input". Neither is a turn signal.
		local state = a.state
		if (state == "working" and a.busy == false) or (state == "waiting_input" and str(a.delivery_error)) then
			state = "idle"
		end
		-- A short turn may fit between two idle samples. A rising unread mark
		-- starts a new reply; clearing it must keep that reply's original age.
		if m == nil or m.state ~= state or m.file_digest ~= a.file_digest or (state == "idle" and a.alert and not m.alert) then
			local at = if started then started[a.pane] else nil
			m = { pane = a.pane, state = state, alert = a.alert, since = at or now }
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

-- Stable ordering lets a window suppress unchanged reports between heartbeats.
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

export type Feeds = { [string]: { at: number, rows: { Row } } }

-- Every report replaces just its own window's view. Arrival times come from the
-- host: a reconnecting window cannot extend another window's lease.
function agents.receive(feeds: Feeds, key: string, rows: { Row }, now: number)
	feeds[key] = { at = now, rows = rows }
end

function agents.merge(feeds: Feeds, now: number): { Row }?
	local memory: Memory = {}
	local owners: { [string]: string } = {}
	for key, feed in feeds do
		if now < feed.at or now - feed.at > agents.STALE_S then
			feeds[key] = nil
			continue
		end
		for _, r in feed.rows do
			local id = tostring(r.pane)
			local previous, owner = memory[id], owners[id]
			if not previous or r.since > previous.since or (r.since == previous.since
				and (feed.at > feeds[owner].at or (feed.at == feeds[owner].at and key < owner))) then
				memory[id] = r
				owners[id] = key
			end
		end
	end
	return if next(feeds) then agents.rows(memory) else nil
end

-- The activity a row stands for, in the backend's words (docs/contract.md):
-- waiting, working, done (idle with an unseen finished turn) or idle; nil when exited.
-- delivery_error explains a prompt that Tern could not deliver, not a run
-- failure. Only the matching backend can report the latter.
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

-- The same session may be running in two panes in different activities. Only
-- carry a stamp forward while that identity and activity remain visible.
local function stamp_key(r: Row, id: string | boolean): string
	local name = if type(id) == "string" then id else "pane:" .. r.pane
	return name .. ":" .. (agents.activity(r) :: string)
end

-- A new window dates an existing state from its first sample. Keep the host's
-- stamp, but take the current window's text and alert. Neither the merged rows
-- nor the source feeds (which share their Row objects) may be changed.
function agents.stabilize(memory: Memory, rows: { Row }, ids: { [number]: string | false }, now: number): { Row }
	local rebound: { [number]: boolean } = {}
	for key, old in memory do
		local id = ids[old.pane]
		if id ~= nil and key ~= stamp_key(old, id) then
			rebound[old.pane] = true
		end
	end
	local present: { [string]: boolean } = {}
	local out = rows
	for i, r in rows do
		local id = ids[r.pane]
		if id == nil or r.state == "exited" then
			continue
		end
		local key = stamp_key(r, id)
		local old = memory[key]
		-- A window can miss a session switch in a pane that stayed idle.
		local since = if old then old.since elseif rebound[r.pane] then now else math.min(r.since, now)
		if since ~= r.since then
			if out == rows then
				out = table.clone(rows)
			end
			local copy = table.clone(r)
			copy.since = since
			out[i] = copy
		end
		memory[key] = out[i]
		present[key] = true
	end
	for key in memory do
		if not present[key] then
			memory[key] = nil
		end
	end
	return out
end

-- The omp panes of a `tern inspect --json` answer, for when no window reports
-- agents: working or idle (the daemon tells no more), and when the pane last
-- printed. Also the omp session id of every pane, false for other panes. The
-- last result says whether the inventory can be trusted to prove absence.
function agents.from_inspect(tree: any, now: number): ({ Raw }, { [number]: number }, { [number]: string | false }, boolean)
	local list: { Raw } = {}
	local quiet_since: { [number]: number } = {}
	local omp_of: { [number]: string | false } = {}
	if type(tree) ~= "table" or type(tree.panes) ~= "table" then
		return list, quiet_since, omp_of, false
	end
	-- Two entries for one pane are not evidence of which session owns it.
	local valid = true
	local unique: { [number]: boolean } = {}
	for _, p in tree.panes do
		if type(p) ~= "table" or type(p.pane) ~= "number" or p.pane < 0 or p.pane % 1 ~= 0 then
			valid = false
		elseif unique[p.pane] ~= nil then
			unique[p.pane] = false
			valid = false
		else
			unique[p.pane] = true
		end
	end
	for _, p in tree.panes do
		if type(p) ~= "table" or not unique[p.pane] then
			continue
		end
		-- Null object members may be absent or the decoder's null userdata.
		local file = p.omp_session_file
		local id: string? = nil
		if file and file ~= "" and type(file) ~= "userdata" then
			id = if type(file) == "string" then string.match(file, "_(%x[%x%-]*)%.jsonl$") else nil
			if not id or string.find(id, "--", 1, true) or string.sub(id, -1) == "-" then
				valid = false
				continue
			end
		end
		-- `exited` is the exit status, or JSON null while the program runs.
		if type(p.exited) == "number" then
			continue
		end
		omp_of[p.pane] = id or false
		if id then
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
	return list, quiet_since, omp_of, valid
end

-- A sleeping pane still owns its session. Neither a PTY child PID (often
-- the shell) nor a missing PID (normal on remote panes) proves residency.
export type Owners = { [number]: { file: string, sleeping: boolean, waking: boolean?, title: string?, cwd: string? } }
function agents.inventory(tree: any, ids: { [number]: string | false }): ({ [number]: string }, Owners)
	local files: { [number]: string } = {}
	local owners: Owners = {}
	for _, p in tree.panes do
		if ids[p.pane] then
			files[p.pane] = p.omp_session_file
			owners[p.pane] = { file = p.omp_session_file, sleeping = p.hibernated == true,
				title = str(p.title), cwd = str(p.cwd) }
		end
	end
	return files, owners
end

-- Only display names belong in the UI. A custom tab name replaces its
-- focused pane's title in Tern's sidebar, including when filtering tabs.
export type Locations = { [number]: string }
function agents.locations(tree: any): (Locations, { [number]: number })
	local locations: Locations = {}
	local tabs: { [number]: number } = {}
	if type(tree.sessions) ~= "table" then return locations, tabs end
	for _, session in tree.sessions do
		local name = agents.headline(str(session.name))
		if not name or type(session.tabs) ~= "table" then continue end
		for _, tab in session.tabs do
			if type(tab.number) ~= "number" or type(tab.blocks) ~= "table" then continue end
			local alias = agents.headline(str(tab.name))
			local label = name .. " › " .. tab.number .. (if alias then " · " .. alias else "")
			for _, block in tab.blocks do
				if type(block.id) == "number" then
					locations[block.id] = label
					if type(tab.id) == "number" then tabs[block.id] = tab.id end
				end
			end
		end
	end
	return locations, tabs
end

return agents
