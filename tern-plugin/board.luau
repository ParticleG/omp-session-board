--!strict
-- The board model: session state files (decoded JSON, docs/contract.md) and
-- the user's board preferences in, ordered cards out. Pure Luau with no
-- `tern` access, so tests run under the plain `luau` CLI.

local board = {}

board.SCHEMA = "omp-session-board/session@1"
-- A live backend refreshes heartbeatAt every 30 s; past this it died without exiting.
board.HEARTBEAT_STALE_S = 120
board.DECIDED_SHOWN = 3
board.DONE_SHOWN = 6

export type Column = { text: string?, status: string, updatedAt: string? }
export type Item = { at: string, text: string }
export type Commit = { sha: string, subject: string }
export type File = { path: string, status: string }

export type Session = {
	id: string,
	title: string,
	cwd: string,
	pane: number?,
	tracking: boolean,
	live: boolean,
	heartbeat: number?,
	ended: number?,
	turn: number,
	resume_argv: { string },
	resume_cwd: string,
	columns: { [string]: Column },
	decided: { Item },
	decided_total: number,
	commits: { Commit },
	files: { File },
	done_error: string?,
	writer_state: string,
	writer_model: string,
	writer_error: string?,
}

-- "live": backend running; "exited": its process is gone; "off": tracking turned off.
export type Status = "live" | "exited" | "off"

export type Card = {
	id: string,
	title: string,
	cwd: string,
	status: Status,
	needs_you: boolean,
	archived: boolean,
	pane: number?,
	turn: number,
	activity: number,
	columns: { { key: string, label: string, text: string, status: string, age: string? } },
	decided: { Item },
	decided_more: number,
	commits: { Commit },
	files: { File },
	done_more: number,
	done_error: string?,
	writer: string,
	writer_error: string?,
	can_resume: boolean,
	can_focus: boolean,
	resume_argv: { string },
	resume_cwd: string,
}

export type Prefs = {
	archived: { [string]: boolean },
	removing: { [string]: boolean },
	keep_exited: boolean,
}

export type Model = {
	active: { Card },
	archived: { Card },
	hidden_exited: number,
	counts: { live: number, exited: number, needs_you: number },
}

board.COLUMNS = {
	{ key = "goal", label = "Goal" },
	{ key = "inProgress", label = "In progress" },
	{ key = "waitingOnMe", label = "Waiting on me" },
	{ key = "next", label = "Next" },
}

local function days_from_civil(y: number, m: number, d: number): number
	-- Howard Hinnant's algorithm: days since 1970-01-01 in the proleptic Gregorian calendar.
	y = if m <= 2 then y - 1 else y
	local era = (if y >= 0 then y else y - 399) // 400
	local yoe = y - era * 400
	local mp = (m + 9) % 12
	local doy = (153 * mp + 2) // 5 + d - 1
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	return era * 146097 + doe - 719468
end

-- Seconds since the epoch of an ISO 8601 UTC time (`2026-11-17T08:00:00.000Z`), or nil.
function board.epoch(iso: string?): number?
	if type(iso) ~= "string" then
		return nil
	end
	local y, mo, d, h, mi, s = string.match(iso, "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not y then
		return nil
	end
	local days = days_from_civil(tonumber(y) :: number, tonumber(mo) :: number, tonumber(d) :: number)
	return days * 86400 + (tonumber(h) :: number) * 3600 + (tonumber(mi) :: number) * 60 + (tonumber(s) :: number)
end

-- "now", "42s", "5m", "3h", "2d" for an age in seconds.
function board.age(seconds: number): string
	if seconds < 5 then
		return "now"
	elseif seconds < 60 then
		return math.floor(seconds) .. "s"
	elseif seconds < 3600 then
		return math.floor(seconds / 60) .. "m"
	elseif seconds < 86400 then
		return math.floor(seconds / 3600) .. "h"
	end
	return math.floor(seconds / 86400) .. "d"
end

local function str(v: any): string?
	return if type(v) == "string" then v else nil
end

local function tbl(v: any): { [any]: any }
	return if type(v) == "table" then v else {}
end

-- A decoded state file as a Session, or nil when it is not one of ours.
function board.parse(raw: any): Session?
	if type(raw) ~= "table" or raw.schema ~= board.SCHEMA or type(raw.sessionId) ~= "string" then
		return nil
	end
	local columns: { [string]: Column } = {}
	for _, c in board.COLUMNS do
		local col = tbl(tbl(raw.columns)[c.key])
		columns[c.key] = {
			text = str(col.text),
			status = str(col.status) or "pending",
			updatedAt = str(col.updatedAt),
		}
	end
	local decided: { Item } = {}
	for _, item in tbl(tbl(raw.decided).items) do
		if type(item) == "table" and type(item.text) == "string" then
			table.insert(decided, { at = str(item.at) or "", text = item.text })
		end
	end
	local done = tbl(raw.done)
	local commits: { Commit } = {}
	for _, c in tbl(done.commits) do
		if type(c) == "table" and type(c.sha) == "string" then
			table.insert(commits, { sha = c.sha, subject = str(c.subject) or "" })
		end
	end
	local files: { File } = {}
	for _, f in tbl(done.files) do
		if type(f) == "table" and type(f.path) == "string" then
			table.insert(files, { path = f.path, status = str(f.status) or "?" })
		end
	end
	local argv: { string } = {}
	for _, a in tbl(tbl(raw.resume).argv) do
		if type(a) == "string" then
			table.insert(argv, a)
		end
	end
	local writer = tbl(raw.writer)
	local pane = tbl(raw.tern).pane
	return {
		id = raw.sessionId,
		title = str(raw.title) or raw.sessionId,
		cwd = str(raw.cwd) or "",
		pane = if type(pane) == "number" then pane else nil,
		tracking = raw.tracking ~= false,
		live = raw.live == true,
		heartbeat = board.epoch(str(raw.heartbeatAt)),
		ended = board.epoch(str(raw.endedAt)),
		turn = if type(raw.turn) == "number" then raw.turn else 0,
		resume_argv = argv,
		resume_cwd = str(tbl(raw.resume).cwd) or str(raw.cwd) or "",
		columns = columns,
		decided = decided,
		decided_total = #decided + (if type(tbl(raw.decided).dropped) == "number" then tbl(raw.decided).dropped else 0),
		commits = commits,
		files = files,
		done_error = str(done.error),
		writer_state = str(writer.state) or "idle",
		writer_model = str(writer.resolved) or str(writer.model) or "",
		writer_error = str(writer.lastError),
	}
end

function board.status(s: Session, now: number): Status
	if not s.tracking then
		return "off"
	elseif s.live and s.heartbeat ~= nil and now - s.heartbeat <= board.HEARTBEAT_STALE_S then
		return "live"
	end
	return "exited"
end

-- Waiting on me says something other than none/nothing.
function board.needs_you(s: Session): boolean
	local text = s.columns.waitingOnMe and s.columns.waitingOnMe.text
	if text == nil then
		return false
	end
	local t = string.lower((string.gsub(text, "^%s*(.-)[%s%.。]*$", "%1")))
	return t ~= "" and t ~= "none" and t ~= "nothing" and t ~= "无" and t ~= "没有"
end

local function card(s: Session, now: number, archived: boolean): Card
	local status: Status = board.status(s, now)
	local columns = {}
	for _, c in board.COLUMNS do
		local col = s.columns[c.key]
		local updated = board.epoch(col.updatedAt)
		table.insert(columns, {
			key = c.key,
			label = c.label,
			text = col.text or "—",
			status = col.status,
			age = if updated then board.age(now - updated) else nil,
		})
	end
	local decided: { Item } = {}
	for i = math.max(1, #s.decided - board.DECIDED_SHOWN + 1), #s.decided do
		table.insert(decided, s.decided[i])
	end
	local commits: { Commit } = {}
	for i = 1, math.min(#s.commits, board.DONE_SHOWN) do
		table.insert(commits, s.commits[i])
	end
	local files: { File } = {}
	for i = 1, math.min(#s.files, math.max(0, board.DONE_SHOWN - #commits)) do
		table.insert(files, s.files[i])
	end
	return {
		id = s.id,
		title = s.title,
		cwd = s.cwd,
		status = status,
		needs_you = status == "live" and board.needs_you(s),
		archived = archived,
		pane = s.pane,
		turn = s.turn,
		activity = s.heartbeat or s.ended or 0,
		columns = columns,
		decided = decided,
		decided_more = s.decided_total - #decided,
		commits = commits,
		files = files,
		done_more = #s.commits + #s.files - #commits - #files,
		done_error = s.done_error,
		writer = s.writer_state,
		writer_error = s.writer_error,
		can_resume = status == "exited" and #s.resume_argv > 0,
		can_focus = status == "live" and s.pane ~= nil,
		resume_argv = s.resume_argv,
		resume_cwd = s.resume_cwd,
	}
end

local RANK: { [Status]: number } = { live = 0, exited = 1, off = 2 }

local function before(a: Card, b: Card): boolean
	if a.needs_you ~= b.needs_you then
		return a.needs_you
	elseif a.status ~= b.status then
		return RANK[a.status] < RANK[b.status]
	elseif a.activity ~= b.activity then
		return a.activity > b.activity
	end
	return a.id < b.id
end

function board.build(sessions: { Session }, prefs: Prefs, now: number): Model
	local model: Model = {
		active = {},
		archived = {},
		hidden_exited = 0,
		counts = { live = 0, exited = 0, needs_you = 0 },
	}
	for _, s in sessions do
		if prefs.removing[s.id] then
			continue
		end
		local archived = prefs.archived[s.id] == true
		local c = card(s, now, archived)
		if c.status == "live" then
			model.counts.live += 1
		elseif c.status == "exited" then
			model.counts.exited += 1
		end
		if c.needs_you then
			model.counts.needs_you += 1
		end
		if archived then
			table.insert(model.archived, c)
		elseif c.status == "exited" and not prefs.keep_exited then
			model.hidden_exited += 1
		else
			table.insert(model.active, c)
		end
	end
	table.sort(model.active, before)
	table.sort(model.archived, before)
	return model
end

-- Single-quotes `argv` for a POSIX shell command line.
function board.shell_join(argv: { string }): string
	local parts = {}
	for _, a in argv do
		if string.match(a, "^[%w@%%+=:,./_-]+$") then
			table.insert(parts, a)
		else
			table.insert(parts, "'" .. string.gsub(a, "'", "'\\''") .. "'")
		end
	end
	return table.concat(parts, " ")
end

return board
