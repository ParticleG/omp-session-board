--!strict
-- Session@2's optional task snapshot and the host's per-task overrides. Never
-- edit a cached snapshot: the compact and expanded models share its lifetime.
local progress = {}

export type Task = {
	id: string, title: string, goal: string, status: string, owner: string, next: string,
	delivered: { string }, remaining: { string }, evidence: string, updatedAt: string,
	revision: string, manual: boolean?,
	-- Host-only hints are not Writer output and never enter session@2.
	nativeKind: string?, historical: boolean?, recap: string?, prediction: string?,
}
export type Mark = { revision: string, action: string, untilAt: number?, generation: number?, savedAt: number? }
export type Marks = { [string]: Mark }

local PRIORITY: { [string]: number } = {
	decide = 1, act = 2, review = 3, ["continue"] = 4, blocked = 5, external = 6,
	active = 7, follow = 8, paused = 9, unknown = 10, completed = 11, abandoned = 12,
}
local OWNERS: { [string]: boolean } = { me = true, agent = true, external = true, none = true }

function progress.before(a: Task, b: Task): boolean
	if a.status ~= b.status then return PRIORITY[a.status] < PRIORITY[b.status] end
	if a.updatedAt ~= b.updatedAt then return a.updatedAt > b.updatedAt end
	return a.id < b.id
end

-- The item stamp, not the time of the latest Writer refresh, travels in a
-- newline-delimited event. Never truncate credentials into other valid ones.
function progress.stamp(value: any): boolean
	return type(value) == "string" and #value <= 40
		and string.match(value, "^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.?%d*Z$") ~= nil
end

local function strings(list: any): boolean
	if type(list) ~= "table" then return false end
	local n = 0
	for key, value in list do
		n += 1
		if key ~= n or type(value) ~= "string" then return false end
	end
	return true
end

-- Only project the declared fields. Reject a malformed snapshot as a unit:
-- dropping one open item or accepting duplicate action targets is unsafe.
function progress.decode(snapshot: any): { Task }?
	if type(snapshot) ~= "table" or snapshot.version ~= 1 or not progress.stamp(snapshot.updatedAt)
		or type(snapshot.items) ~= "table" or #snapshot.items > 24 then return nil end
	local tasks: { Task } = {}
	local seen: { [string]: boolean } = {}
	for index, item in snapshot.items do
		if index ~= #tasks + 1 or type(item) ~= "table" or type(item.id) ~= "string" or #item.id > 48
			or not string.match(item.id, "^[A-Za-z0-9_%-]+$") or seen[item.id]
			or item.status == "follow" or not PRIORITY[item.status] or not OWNERS[item.owner] or not progress.stamp(item.updatedAt)
			or type(item.title) ~= "string" or type(item.goal) ~= "string" or type(item.next) ~= "string"
			or type(item.evidence) ~= "string" or not strings(item.delivered) or not strings(item.remaining) then
			return nil
		end
		seen[item.id] = true
		table.insert(tasks, {
			id = item.id, title = item.title, goal = item.goal, status = item.status, owner = item.owner,
			next = item.next, delivered = item.delivered, remaining = item.remaining, evidence = item.evidence,
			updatedAt = item.updatedAt, revision = item.updatedAt,
		})
	end
	if #tasks > 1 then table.sort(tasks, progress.before) end
	return tasks
end

local function closed(status: string): boolean
	return status == "completed" or status == "abandoned"
end

function progress.mark(tasks: { Task }, id: string, revision: string, action: string, now: number): Mark?
	for _, task in tasks do
		if task.id ~= id or task.revision ~= revision then continue end
		local untilAt: number? = nil
		if action == "reopen" then
			if not closed(task.status) and task.status ~= "paused" then return nil end
		elseif closed(task.status) then
			return nil
		elseif action == "later" then
			if task.status == "paused" then return nil end
			untilAt = now + 3600
		elseif action ~= "resolve" and action ~= "abandon" then
			return nil
		end
		-- A client compares the effective revision, but host storage always
		-- refers to the Writer's original stamp, never another override.
		local source = string.match(task.revision, "^[^/]+") :: string
		local generation = tonumber(string.match(task.revision, "/(%d+)$") or "0") :: number
		return { revision = source, action = action, untilAt = untilAt, generation = generation + 1 }
	end
	return nil
end

local function overlay(source: Task, mark: Mark, now: number): Task?
	if type(mark) ~= "table" or mark.revision ~= source.revision then return nil end
	local action = mark.action
	local status: string
	if action == "reopen" then
		status = if closed(source.status) or source.status == "paused" then "continue" else source.status
	elseif action == "resolve" then
		status = "completed"
	elseif action == "abandon" then
		status = "abandoned"
	elseif action == "later" and type(mark.untilAt) == "number" and mark.untilAt > now then
		status = "paused"
	else
		return nil
	end
	local task = table.clone(source)
	-- A click on another client must be conditional on the state it saw.
	-- Repeating a resolution after a reopen is a different disposition.
	task.revision = source.revision .. "/" .. action .. "/" .. tostring(mark.generation or 1)
	task.status = status
	task.manual = true
	if action ~= "reopen" then
		task.owner = "none"
	elseif status == "continue" then
		task.owner = "agent"
	end
	-- A completion explanation isn't a next step after a manual reopen.
	if closed(status) or (source.nativeKind and closed(source.status)) then task.next = "" end
	return task
end

function progress.effective(tasks: { Task }, marks: Marks?, now: number): { Task }
	if type(marks) ~= "table" then return tasks end
	local result = tasks
	for i, task in tasks do
		local mark = marks[task.id]
		if not mark then continue end
		local changed = overlay(task, mark, now)
		if changed then
			if result == tasks then result = table.clone(tasks) end
			result[i] = changed
		end
	end
	if result ~= tasks and #result > 1 then table.sort(result, progress.before) end
	return result
end

return progress
