--!strict
-- One cache per Host, shared by every board and widget. Only the worker's
-- opaque decisions and the user's per-answer dismissals survive a reload.
local board = require("./board")
local followups = {}

type Entry = {
	key: string, due: number?, since: number, started: number, retry: boolean?, hint: board.Hint?,
	analysis: ("pending" | "unavailable")?, pendingSince: number?, job: string?, modelRetry: number?,
	resolvedModel: string?,
}
type Batch = { [string]: Entry }
export type Cache = {
	entries: Batch, busy: boolean, unavailable: boolean, retry: number, model: string?, running: Batch?, cancel: (() -> ())?,
}
export type Job = {
	id: string, path: string, key: string, pid: number, startedAt: string, since: string, activity: string, turn: number,
}
export type Worker = { model: string, run: ({ Job }, ({ string }?) -> ()) -> (), cancel: () -> () }
type Request = { id: string, path: string, localOnly: boolean?, probeRole: boolean? }
type Read = ({ Request }, (any) -> ()) -> ()
local KINDS: { [string]: boolean } = { reply = true, choice = true, resume = true, check = true }
local DECISIONS: { [string]: string } = {
	reply = "reply", choice = "choice", review = "check", unfinished = "resume", next = "next",
	waiting = "waiting", done = "done", handoff = "handoff", unclear = "unclear",
}

-- One revision per conversation. Evict by answer time only on a new
-- dismissal, never during scans or just because a backend disappeared.
function followups.dismiss(marks: { [string]: string }, id: string, revision: string)
	if not marks[id] then
		local count = 0
		local oldest: string?, earliest: string? = nil, nil
		for other, mark in marks do
			count += 1
			local at = string.match(mark, "^[^:]+:(.*)$") or ""
			if not earliest or at < earliest then oldest, earliest = other, at end
		end
		if count >= 512 and oldest then marks[oldest] = nil end
	end
	marks[id] = revision
end

function followups.new(): Cache
	return { entries = {}, busy = false, unavailable = false, retry = 0 }
end

local function stamp(value: any): number?
	if type(value) ~= "string" or #value > 32 or not string.match(value, "^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.?%d*Z$") then return nil end
	return board.epoch(value)
end

-- A new activity or backend invalidates even an in-flight scan. A heartbeat
-- or a window clearing its own unseen flag does not change the answer.
local function key(s: board.Session): string
	return table.concat({ s.session_file or "", s.started_at or "", tostring(s.backend_pid),
		tostring(s.turn), s.source_activity or "", s.source_since or "", s.since }, "\0")
end

local function decode(h: any, observed: string, historical: boolean, semantic: boolean): board.Hint?
	if type(h) ~= "table" or not stamp(h.at)
		or (h.at ~= observed and (h.historical ~= true or h.at > observed))
		or type(h.anchor) ~= "string" or #h.anchor > 64 or not string.match(h.anchor, "^[%w_%-]+$")
		or type(h.reason) ~= "string" or #h.reason > 320 or not string.find(h.reason, "%S") then return nil end
	local kind = if semantic then DECISIONS[h.code] else h.kind
	if not kind or (not semantic and not KINDS[kind]) then return nil end
	return {
		kind = kind, at = h.at, revision = h.anchor .. ":" .. h.at, reason = h.reason,
		semantic = semantic :: boolean, passive = semantic and not KINDS[kind] and kind ~= "next",
		historical = historical or h.historical == true,
		recap = if type(h.recap) == "string" and #h.recap <= 1200 then h.recap else nil,
		prediction = if type(h.prediction) == "string" and #h.prediction <= 720 then h.prediction else nil,
	}
end

local function failed(entry: Entry, now: number)
	entry.analysis, entry.pendingSince, entry.job = "unavailable", nil, nil
	-- This budget belongs only to model dispatch. Keep checking the local
	-- answer for replacement, deletion and late metadata even after exhaustion.
	entry.modelRetry = if entry.modelRetry then math.huge else now + 300
	entry.due = now + 300
end

local function receive(entry: Entry, row: any, now: number, enabled: boolean)
	entry.hint, entry.due, entry.analysis, entry.job = nil, nil, nil, nil
	local at = stamp(row.observedAt)
	-- Idle on activation may legitimately point to an earlier conversation.
	-- A new stop must match the backend's current run, not an old log tail.
	if not at or at > now + 5 or (entry.since > entry.started and at < entry.since - 10) then
		-- A deleted or temporarily unreadable log can return without a new turn.
		entry.due = now + (if entry.retry then 300 else 12)
		entry.retry = true
		return
	end
	entry.retry = nil
	local semantic = type(row.hint) == "table" and row.hint.semantic == true
	if not semantic or (enabled and not row.semanticFailed and not row.semanticPending) then
		entry.hint = decode(row.hint, row.observedAt, at < entry.started, semantic)
	end
	if enabled and (row.semanticFailed == true or (semantic and not entry.hint)) then
		failed(entry, now)
	elseif enabled and row.semanticPending == true then
		local since = entry.pendingSince or now
		local elapsed = now - since
		if elapsed >= 600 then failed(entry, now); return end
		entry.pendingSince, entry.analysis = since, "pending"
		if type(row.key) == "string" and #row.key == 64 and string.match(row.key, "^%x+$") then
			entry.job = row.key
		else
			-- Recap grace period, or a lease held by another Host VM.
			entry.due = now + (if elapsed < 20 then 4 elseif elapsed < 60 then 8 else 30)
		end
		return
	else
		entry.pendingSince = nil
		if enabled then entry.modelRetry = nil end
		if entry.modelRetry then entry.analysis = "unavailable" end
	end
	entry.due = math.min(now + 300, entry.modelRetry or math.huge)
	-- omp can add the offered draft and idle recap well after the stop.
	if row.recap ~= true and not semantic then
		for _, delay in { 12, 60, 255, 330 } do
			if at + delay > now then entry.due = math.min(at + delay, entry.due :: number); break end
		end
	end
end

-- Dispatch only from a fresh Host snapshot, never from an async completion.
-- A queued key lives on its exact entry and cannot survive a generation change.
function followups.sync(cache: Cache, list: { board.Session }, p: board.Prefs, enabled: boolean, now: number, read: Read, worker: Worker?)
	if p.unavailable then enabled = false end
	local model = if enabled and worker then worker.model else nil
	if not enabled or cache.model ~= model then
		if cache.cancel then cache.cancel(); cache.cancel = nil end
		table.clear(cache.entries)
		cache.model, cache.unavailable, cache.retry = model, false, 0
		if not enabled then return end
	end
	local requests: { Request } = {}
	local batch: Batch = {}
	local jobs: { Job } = {}
	local submitted: Batch = {}
	local active: { [string]: boolean } = {}
	for i, s in list do
		local file = s.session_file
		if s.kind ~= "board" or not s.native_eligible or s.tracking or not file or #file > 4096 or not string.match(file, "%.jsonl$")
			or #s.id > 128 or not string.match(s.id, "^[%w][%w._%-]*$") or p.archived[s.id] or board.exited(s, now)
			or (s.activity ~= "done" and s.activity ~= "idle") or (s.source_activity ~= "done" and s.source_activity ~= "idle") then continue end
		local started, since = stamp(s.started_at), stamp(s.since)
		if not started or not since or since ~= s.since_s or since > now + 5 or started > now + 5 then continue end
		active[s.id] = true
		local k = key(s)
		local entry = cache.entries[s.id]
		if not entry or entry.key ~= k then
			local current: Entry = { key = k, due = now, since = since, started = started }
			cache.entries[s.id], entry = current, current
		end
		if entry.job and worker then
			if not s.backend_pid or not s.source_since or (entry.pendingSince and now - entry.pendingSince >= 600) then
				failed(entry, now)
			elseif not cache.running and #jobs < 9 then
				table.insert(jobs, { id = s.id, path = file, key = entry.job, pid = s.backend_pid, startedAt = s.started_at :: string,
					since = s.source_since, activity = s.source_activity :: string, turn = s.turn })
				submitted[s.id], entry.job = entry, nil
			end
		end
		if entry.due and entry.due <= now and not cache.busy and now >= cache.retry and #requests < 64 then
			table.insert(requests, { id = s.id, path = file, localOnly = if entry.modelRetry and now < entry.modelRetry then true else nil,
				probeRole = if entry.modelRetry == math.huge then true else nil })
			batch[s.id] = entry
		end
		if entry.hint or entry.analysis then
			local copy = table.clone(s)
			copy.hint, copy.analysis = entry.hint, entry.analysis
			list[i] = copy
		end
	end
	for id in cache.entries do if not active[id] then cache.entries[id] = nil end end
	if not next(active) then cache.unavailable = false end
	if cache.running and cache.cancel then
		for id, entry in cache.running do
			if cache.entries[id] ~= entry then cache.cancel(); cache.cancel = nil; break end
		end
	elseif worker and #jobs > 0 then
		cache.running, cache.cancel = submitted, worker.cancel
		worker.run(jobs, function(ids)
			cache.running, cache.cancel = nil, nil
			for id, entry in submitted do
				if cache.entries[id] ~= entry then continue end
				if ids and table.find(ids, id) then entry.due = 0 else failed(entry, now) end
			end
		end)
	end
	if #requests == 0 then return end
	cache.busy = true
	read(requests, function(rows)
		cache.busy, cache.unavailable = false, false
		for i, request in requests do
			local entry = batch[request.id]
			if cache.entries[request.id] ~= entry then continue end
			local row = if type(rows) == "table" and #rows == #requests then rows[i] else nil
			if type(row) == "table" and row.id == request.id then
				local changed = row.resolvedModel ~= nil and row.resolvedModel ~= entry.resolvedModel
				if changed then entry.modelRetry, entry.resolvedModel = nil, row.resolvedModel end
				receive(entry, row, now, model ~= nil and not request.localOnly)
				if request.probeRole and changed then entry.due = 0 end
			else
				entry.hint, entry.analysis = nil, nil
				cache.unavailable, cache.retry = true, now + 300
			end
		end
	end)
end

return followups
