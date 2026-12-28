--!strict
-- The Host owns this cache, including for already-running pre-upgrade sessions.
-- Never amend an omp snapshot or persist suggestions, assistant text or recaps.
local board = require("./board")
local guard = require("./guard")
local i18n = require("./i18n")
local progress = require("./progress")

local followups = {}
type Hint = {
	kind: string, at: string, anchor: string, reason: string, historical: boolean,
	recap: string?, prediction: string?,
}
type Entry = {
	key: string, due: number?, hint: Hint?, recap: boolean?, retry: boolean?, since: number, started: number,
	semantic: boolean?, pendingSince: number?, job: string?, dispatched: boolean?, retriedModel: boolean?, localOnly: boolean?,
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
local OWNERS: { [string]: string } = { act = "me", ["continue"] = "agent", external = "external", completed = "none", unknown = "none" }

-- A native disposition belongs to an answer, not to a transient backend
-- snapshot. Bound retained entries without evicting Writer tasks.
type Marks = { [string]: board.TaskMark }
function followups.marked(marks: Marks, now: number): boolean
	local mark = marks.native
	return type(mark) == "table" and type(mark.revision) == "string" and string.sub(mark.revision, 1, 7) == "native:"
		and (mark.action ~= "later" or (type(mark.untilAt) == "number" and mark.untilAt > now))
end

function followups.remember(all: { [string]: Marks }, id: string, mark: board.TaskMark, now: number)
	local count, oldest, first = 0, nil :: string?, math.huge
	for key, marks in all do
		if key == id or not followups.marked(marks, now) then continue end
		count += 1
		local at = marks.native.savedAt or 0
		if at < first then oldest, first = key, at end
	end
	if count >= 512 and oldest then
		all[oldest]["native"] = nil
		if not next(all[oldest]) then all[oldest] = nil end
	end
	mark.savedAt = now
	all[id] = { native = mark }
end

function followups.new(): Cache
	return { entries = {}, busy = false, unavailable = false, retry = 0 }
end

function followups.clear(cache: Cache)
	if cache.cancel then cache.cancel(); cache.cancel = nil end
	table.clear(cache.entries)
	cache.model, cache.unavailable, cache.retry = nil, false, 0
	-- Keep each process slot until its callback returns, even across an opt-out.
end

local function key(s: board.Session, now: number): string
	return guard.generation(s, now) .. "\n" .. (s.source_activity or "") .. "\n" .. s.since
end

-- The assistant commits before the prediction and the idle recap. Revalidate
-- even quiet, complete turns so later edits and deletions clear stale details.
local function next_read(at: number, now: number): number
	for _, delay in { 12, 60, 255, 330 } do
		if at + delay > now then return math.min(at + delay, now + 300) end
	end
	return now + 300
end

-- Only retain display fields, never scanner input or excerpts. A historical
-- hint may point through a relay, but never past the observed answer.
local function decode(h: any, observed: string, historical: boolean, semantic: boolean): Hint?
	if type(h) ~= "table" or not (if semantic then OWNERS[h.kind] ~= nil else KINDS[h.kind])
		or not progress.stamp(h.at) or (h.at ~= observed and (h.historical ~= true or h.at > observed))
		or type(h.anchor) ~= "string" or #h.anchor > 64 or not string.match(h.anchor, "^[%w_%-]+$")
		or type(h.reason) ~= "string" or #h.reason > 320 or not string.find(h.reason, "%S") then return nil end
	return {
		kind = h.kind, at = h.at, anchor = h.anchor, reason = h.reason, historical = historical or h.historical == true,
		recap = if type(h.recap) == "string" and #h.recap <= 1200 then h.recap else nil,
		prediction = if type(h.prediction) == "string" and #h.prediction <= 720 then h.prediction else nil,
	}
end

local function failed(entry: Entry, now: number)
	entry.semantic, entry.pendingSince, entry.job, entry.dispatched = false, nil, nil, nil
	entry.localOnly, entry.retriedModel = entry.retriedModel, true
	entry.due = now + 300
end

local function receive(entry: Entry, row: any, now: number, enabled: boolean)
	entry.hint, entry.recap, entry.semantic, entry.due, entry.job = nil, nil, nil, nil, nil
	local at = if progress.stamp(row.observedAt) then board.epoch(row.observedAt) else nil
	-- A restored idle session can predate this process. A new stop cannot
	-- reuse the old answer if the backend published before its log flushed.
	if not at or at > now + 5 or (entry.since > entry.started and at < entry.since - 10) then
		entry.due = now + (if entry.retry then 300 else 12)
		entry.retry = true
		return
	end
	entry.retry, entry.recap = nil, row.recap == true
	local semantic = type(row.hint) == "table" and row.hint.semantic == true
	if not semantic or (enabled and not entry.localOnly and not row.semanticFailed and not row.semanticPending) then
		entry.hint = decode(row.hint, row.observedAt, at < entry.started, semantic)
	end
	if entry.localOnly then
		entry.semantic, entry.due = false, now + 300
	elseif enabled and (row.semanticFailed == true or (semantic and not entry.hint)) then
		failed(entry, now)
	elseif enabled and row.semanticPending == true then
		local since = entry.pendingSince or now
		local elapsed = now - since
		if elapsed >= 600 then failed(entry, now); return end
		entry.pendingSince = since
		if type(row.key) == "string" and #row.key == 64 and string.match(row.key, "^%x+$") then
			-- A completed worker must have published a result, not a new job.
			if entry.dispatched then failed(entry, now); return end
			entry.job = row.key
		else
			-- Recap grace period, or a lease held by another Host VM.
			entry.due = now + (if elapsed < 20 then 4 elseif elapsed < 60 then 8 else 30)
		end
	else
		entry.pendingSince, entry.dispatched = nil, nil
		if semantic and entry.hint then entry.semantic = true end
		entry.due = if entry.recap or semantic then now + 300 else next_read(at, now)
	end
end

local function apply(s: board.Session, entry: Entry): board.Session
	if entry.recap == nil then return s end
	if not entry.hint and not entry.recap and entry.semantic == nil and not entry.pendingSince then return s end
	local copy = table.clone(s)
	copy.has_recap = entry.recap
	copy.semantic = entry.semantic
	copy.semantic_pending = entry.pendingSince ~= nil
	local h = entry.hint
	if h then
		copy.tasks = { {
			id = "native", revision = "native:" .. h.anchor, updatedAt = h.at,
			status = if entry.semantic then h.kind else "follow", nativeKind = h.kind, historical = h.historical,
			title = if entry.semantic then s.title else i18n.t("task_ui.follow_" .. h.kind),
			next = h.reason, owner = OWNERS[h.kind] or "none", goal = "", evidence = "", remaining = {}, delivered = {},
			recap = h.recap, prediction = h.prediction,
		} }
	end
	return copy
end

-- Applied to fresh state again when a client marks the task. The revision is
-- the originating assistant entry, not the later recap, a heartbeat or a resume.
function followups.project(cache: Cache, s: board.Session, now: number): board.Session
	if s.lifecycle or not s.native_eligible or s.tracking or (s.activity ~= "done" and s.activity ~= "idle") then return s end
	local entry = cache.entries[s.id]
	if not entry or entry.key ~= key(s, now) then return s end
	return apply(s, entry)
end

-- Dispatch only from a fresh Host snapshot, never from an async completion.
-- Queued work belongs to one stopped turn, not a session id or a window.
function followups.sync(cache: Cache, list: { board.Session }, p: board.Prefs, enabled: boolean, now: number, read: Read, worker: Worker?)
	local model = if enabled and worker then worker.model else nil
	if not enabled or cache.model ~= model then
		followups.clear(cache)
		if not enabled then return end
		cache.model = model
	end
	local requests: { Request } = {}
	local batch: Batch = {}
	local jobs: { Job } = {}
	local submitted: Batch = {}
	local active: { [string]: boolean } = {}
	for i, s in list do
		local file = s.session_file
		if s.lifecycle or s.kind ~= "board" or not s.native_eligible or s.tracking or not file or #file > 4096 or not string.match(file, "%.jsonl$")
			or #s.id > 128 or not string.match(s.id, "^[%w][%w._%-]*$") or p.archived[s.id] or board.exited(s, now)
			or (s.activity ~= "done" and s.activity ~= "idle") or (s.source_activity ~= "done" and s.source_activity ~= "idle")
			or s.source_since ~= s.since or not progress.stamp(s.started_at) or not progress.stamp(s.since) then continue end
		local started, since = board.epoch(s.started_at), s.since_s
		if not started or not since or since > now + 5 or started > now + 5 then continue end
		active[s.id] = true
		local stamp = key(s, now)
		local entry = cache.entries[s.id]
		if not entry or entry.key ~= stamp then
			local current: Entry = { key = stamp, due = now, since = since, started = started }
			cache.entries[s.id], entry = current, current
		end
		if entry.job and worker then
			if not s.backend_pid or (entry.pendingSince and now - entry.pendingSince >= 600) then
				failed(entry, now)
			elseif not cache.running and #jobs < 9 then
				table.insert(jobs, { id = s.id, path = file, key = entry.job, pid = s.backend_pid, startedAt = s.started_at :: string,
					since = s.since, activity = s.source_activity :: string, turn = s.turn })
				submitted[s.id], entry.job, entry.dispatched = entry, nil, true
			end
		end
		if entry.due and entry.due <= now and not cache.busy and now >= cache.retry and #requests < 64 then
			table.insert(requests, { id = s.id, path = file, localOnly = entry.localOnly, probeRole = entry.localOnly })
			batch[s.id] = entry
		end
		list[i] = apply(s, entry)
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
				if changed then
					entry.retriedModel, entry.localOnly, entry.dispatched = nil, nil, nil
					entry.resolvedModel = row.resolvedModel
				end
				receive(entry, row, now, model ~= nil and not request.localOnly)
				if request.probeRole and changed then entry.due = 0 end
			else
				entry.hint, entry.recap, entry.semantic = nil, nil, nil
				cache.unavailable, cache.retry = true, now + 300
			end
		end
	end)
end

return followups
