--!strict
-- The Host owns this cache, including for already-running pre-upgrade sessions.
-- Never amend an omp snapshot or persist suggestions, assistant text or recaps.
local board = require("./board")
local i18n = require("./i18n")
local progress = require("./progress")

local followups = {}
type Hint = {
	kind: string, at: string, anchor: string, reason: string, historical: boolean,
	recap: string?, prediction: string?,
}
type Entry = {
	key: string, pane: number?, due: number?, hint: Hint?, recap: boolean?, retry: boolean?, since: number?, started: number?,
	semantic: boolean?, pendingSince: number?, job: string?, dispatched: boolean?, retriedModel: boolean?, localOnly: boolean?,
	resolvedModel: string?, failure: string?, observedAt: string?,
}
type Batch = { [string]: Entry }
export type Cache = {
	entries: Batch, busy: boolean, unavailable: boolean, retry: number, model: string?, running: Batch?, cancel: (() -> ())?,
}
export type Job = {
	id: string, path: string, key: string, sleepingPane: nil,
	pid: number, startedAt: string, since: string, activity: string, turn: number,
} | {
	id: string, path: string, key: string, sleepingPane: number,
	pid: nil, startedAt: nil, since: nil, activity: nil, turn: nil,
}
export type Worker = { model: string, run: ({ Job }, ({ string }?) -> ()) -> (), cancel: () -> () }
type Request = { id: string, path: string, sleepingPane: number?, localOnly: boolean?, probeRole: boolean? }
type Read = ({ Request }, (any) -> ()) -> ()
local KINDS: { [string]: boolean } = { reply = true, choice = true, resume = true, check = true }
local FAILURES: { [string]: boolean } = {
	role = true, cache = true, model = true, response = true, identity = true, stale = true, quota = true,
}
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

-- Only live, untracked stops use this key. Compare the same source fields
-- across sleep without relying on a heartbeat or the feed's display state.
local function stop_key(s: board.Session, file: string): string
	return table.concat({ "live", s.started_at or "", tostring(s.backend_pid), tostring(s.turn),
		s.source_activity or "", s.source_since or "", file }, "\n")
end

local function identity(s: board.Session, file: string, now: number): (string?, number?)
	if s.native_eligible ~= true or s.tracking ~= false or (s.tracking_mode and s.tracking_mode ~= "basic")
		or s.missing or s.omp_id ~= s.id or #s.id > 128 or not string.match(s.id, "^[%w][%w._%-]*$")
		or #file > 4096 or not string.match(file, "%.jsonl$") or string.find(file, "%c")
		or not (string.match(file, "^[/\\]") or string.match(file, "^%a:[/\\]"))
		or (s.activity ~= "done" and s.activity ~= "idle") then return nil, nil end
	if s.lifecycle then
		local pane = s.pane
		if s.lifecycle ~= "sleeping" or (s.kind ~= "agent" and s.kind ~= "board")
			or type(pane) ~= "number" or pane < 0 or pane > 9007199254740991 or pane % 1 ~= 0 then return nil, nil end
		return "sleep\n" .. s.id .. "\n" .. string.format("%.0f", pane) .. "\n" .. file, nil
	end
	if s.kind ~= "board" or board.exited(s, now) or (s.source_activity ~= "done" and s.source_activity ~= "idle")
		or s.source_since ~= s.since or not progress.stamp(s.started_at) or not progress.stamp(s.since) then return nil, nil end
	local started, since = board.epoch(s.started_at), s.since_s
	if not started or not since or since > now + 5 or started > now + 5 then return nil, nil end
	return stop_key(s, file), started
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

local function failed(entry: Entry, now: number, reason: string?)
	entry.semantic, entry.pendingSince, entry.job, entry.dispatched = false, nil, nil, nil
	entry.failure = if type(reason) == "string" and FAILURES[reason] then reason else "model"
	-- The scanner owns provider cooldown. Poll its cache without spending
	-- or replenishing the retry budget for failures of this answer.
	if entry.failure ~= "quota" then entry.localOnly, entry.retriedModel = entry.retriedModel, true end
	entry.due = now + 300
end

local function receive(entry: Entry, row: any, now: number, enabled: boolean)
	entry.hint, entry.recap, entry.semantic, entry.due, entry.job = nil, nil, nil, nil, nil
	local at = if progress.stamp(row.observedAt) then board.epoch(row.observedAt) else nil
	-- A restored idle session can predate this process. A new stop cannot
	-- reuse the old answer if the backend published before its log flushed.
	local stopped, started = entry.since, entry.started
	if not at or at > now + 5 or (stopped and started and stopped > started and at < stopped - 10) then
		entry.due = now + (if entry.retry then 300 else 12)
		entry.retry = true
		return
	end
	entry.retry, entry.recap, entry.observedAt = nil, row.recap == true, row.observedAt
	if not entry.localOnly then entry.failure = nil end
	local semantic = type(row.hint) == "table" and row.hint.semantic == true
	if not semantic or (enabled and not entry.localOnly and not row.semanticFailed and not row.semanticPending) then
		entry.hint = decode(row.hint, row.observedAt, started ~= nil and at < started, semantic)
	end
	if entry.localOnly then
		entry.semantic, entry.due = false, now + 300
	elseif enabled and (row.semanticFailed == true or (semantic and not entry.hint)) then
		failed(entry, now, row.semanticFailure)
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
		if semantic and entry.hint then entry.semantic, entry.retriedModel = true, nil end
		entry.due = if entry.recap or semantic then now + 300 else next_read(at, now)
	end
end

local function apply(s: board.Session, entry: Entry): board.Session
	if entry.recap == nil then return s end
	local copy = table.clone(s)
	copy.has_recap = entry.recap
	copy.semantic = entry.semantic
	copy.semantic_failure = entry.failure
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
	local entry, file = cache.entries[s.id], s.session_file
	if not entry or not file or entry.key ~= identity(s, file, now) then return s end
	return apply(s, entry)
end

-- Dispatch only from a fresh Host snapshot, never from an async completion.
-- Queued work belongs to one stopped turn, not a session id or a window.
function followups.sync(cache: Cache, list: { board.Session }, p: board.Prefs, enabled: boolean, now: number, read: Read, worker: Worker?)
	local model = if enabled and worker then worker.model else nil
	if not enabled or p.unavailable or cache.model ~= model then
		followups.clear(cache)
		if not enabled or p.unavailable then return end
		cache.model = model
	end
	local requests: { Request } = {}
	local batch: Batch = {}
	local jobs: { Job } = {}
	local submitted: Batch = {}
	local active: { [string]: boolean } = {}
	for i, s in list do
		local file = s.session_file
		if not file or p.archived[s.id] then continue end
		local stamp, started = identity(s, file, now)
		if not stamp then continue end
		active[s.id] = true
		local sleepingPane = if s.lifecycle == "sleeping" then s.pane else nil
		local entry = cache.entries[s.id]
		if not entry or entry.key ~= stamp then
			local current: Entry = { key = stamp, due = now, started = started, since = if started then s.since_s else nil }
			-- Always reread on entry to sleep. Keep display data and the retry
			-- budget only for a matching live stop, never its jobs or leases.
			if sleepingPane and entry and entry.started and entry.pane == sleepingPane
				and s.kind == "board" and s.backend_pid and s.since == s.source_since and entry.key == stop_key(s, file) then
				current.hint, current.recap, current.semantic = entry.hint, entry.recap, entry.semantic
				current.failure, current.resolvedModel, current.observedAt = entry.failure, entry.resolvedModel, entry.observedAt
				current.localOnly, current.retriedModel = entry.localOnly, entry.retriedModel
			end
			cache.entries[s.id], entry = current, current
		end
		entry.pane = s.pane
		if entry.job and worker then
			if (not sleepingPane and not s.backend_pid) or (entry.pendingSince and now - entry.pendingSince >= 600) then
				failed(entry, now)
			elseif not cache.running and #jobs < 9 then
				if sleepingPane then
					table.insert(jobs, { id = s.id, path = file, key = entry.job, sleepingPane = sleepingPane })
				else
					table.insert(jobs, { id = s.id, path = file, key = entry.job, pid = s.backend_pid :: number,
						startedAt = s.started_at :: string, since = s.since, activity = s.source_activity :: string, turn = s.turn })
				end
				submitted[s.id], entry.job, entry.dispatched = entry, nil, true
			end
		end
		if entry.due and entry.due <= now and not cache.busy and now >= cache.retry and #requests < 64 then
			table.insert(requests, { id = s.id, path = file, sleepingPane = sleepingPane,
				localOnly = entry.localOnly, probeRole = entry.localOnly })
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
				local changed = (row.resolvedModel ~= nil and row.resolvedModel ~= entry.resolvedModel)
					or (entry.observedAt ~= nil and progress.stamp(row.observedAt) and row.observedAt ~= entry.observedAt)
				if changed then
					entry.retriedModel, entry.localOnly, entry.dispatched, entry.pendingSince, entry.failure = nil, nil, nil, nil, nil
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
