--!strict
-- Destructive actions authorize a generation, not all future uses of an id.
-- The heartbeat changes every 30s on a live session; for a crash it identifies
-- the last record, and must not change during an exited-session confirmation.
local board = require("./board")
local agents = require("./agents")
local guard = {}

export type Targets = { [string]: string }

function guard.generation(s: board.Session, now: number): string
	local exit = if board.exited(s, now) then tostring(s.ended or s.heartbeat) else "live"
	return table.concat({ s.started_at or "", tostring(s.backend_pid), exit, tostring(s.turn),
		tostring(s.tracking), s.session_file or "" }, "\n")
end

function guard.exited(sessions: { board.Session }, now: number): (Targets, number)
	local targets: Targets = {}
	local n = 0
	for _, s in sessions do
		if s.tracking and board.exited(s, now) then
			targets[s.id] = guard.generation(s, now)
			n += 1
		end
	end
	return targets, n
end

function guard.same(expected: Targets, actual: Targets): boolean
	for id, stamp in expected do
		if actual[id] ~= stamp then return false end
	end
	for id in actual do
		if not expected[id] then return false end
	end
	return true
end

function guard.running(ids: board.OmpOf): { [string]: boolean }
	local running: { [string]: boolean } = {}
	for _, id in ids do
		if type(id) == "string" then running[id] = true end
	end
	return running
end

export type Evidence = { [number]: { session: string?, file: string?, observed: boolean?, file_digest: string? } }

function guard.evidence(list: { board.Session }, rows: { agents.Row }?, now: number): Evidence
	local out: Evidence = {}
	for _, s in list do
		local pane = s.pane
		if pane and not board.exited(s, now) then
			out[pane] = { session = if out[pane] then "" else s.id, file = s.session_file }
		end
	end
	if rows then
		for _, row in rows do
			local saved = out[row.pane]
			if saved then
				saved.observed = true
				saved.file_digest = row.file_digest
			else
				out[row.pane] = { observed = true, file_digest = row.file_digest }
			end
		end
	end
	return out
end

-- Don't publish a second pane:N card or prune its preferences while the
-- daemon still sees a shell. Keep the raw inventory for retention checks.
function guard.align(ids: board.OmpOf, files: { [number]: string }, before: Evidence, current: Evidence,
	digest: ((string) -> string)?, owners: agents.Owners?): (board.OmpOf, boolean)
	local aligned = ids
	local changed = false
	local function forget(pane: number)
		if ids[pane] == nil then return end
		if aligned == ids then aligned = table.clone(ids) end
		aligned[pane] = nil
	end
	for pane in before do
		if not current[pane] then
			changed = true
			forget(pane)
		end
	end
	local claimed_shell = false
	for pane, b in current do
		local a, file = before[pane], files[pane]
		local different = not a or a.session ~= b.session or a.file ~= b.file
			or a.observed ~= b.observed or a.file_digest ~= b.file_digest
		-- A late first observation can confirm an existing mapping. Losing
		-- that mapping would send the board back to the backend's saved pane.
		local confirmed = ids[pane] and file and b.file_digest and digest and digest(file) == b.file_digest
		if different then changed = true end
		if not confirmed and (different or b.file_digest) then
			forget(pane)
		elseif ids[pane] == false and b.observed and b.file then
			claimed_shell = true
		end
	end
	-- A second inspection can still see the shell. Only publish a
	-- separate pane:N if the saved session actually runs elsewhere.
	if claimed_shell then
		-- Ownership while asleep is not evidence that this file runs elsewhere.
		local located: { [string]: string } = {}
		for pane, file in files do
			local id = aligned[pane]
			if type(id) == "string" and not (owners and owners[pane] and owners[pane].sleeping) then located[file] = id end
		end
		for pane, b in current do
			if aligned[pane] == false and b.observed and b.file and located[b.file] ~= b.session then forget(pane) end
		end
	end
	return aligned, changed
end

return guard
