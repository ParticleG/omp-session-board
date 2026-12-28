--!strict
-- The board model: decoded session state files (docs/contract.md), the board
-- config and the user's board preferences in; groups of cards out. Pure Luau:
-- its words come through i18n.luau, so tests run under the plain `luau` CLI.

local agents = require("./agents")
local i18n = require("./i18n")
local progress = require("./progress")

local board = {}

board.SCHEMA = "omp-session-board/session@2"
board.CONFIG_SCHEMA = "omp-session-board/config@1"
-- The plugin's version, as its plugin.toml says, and the commit its updater
-- installed it from (installed.json; nil for other copies); host.luau sets them at load.
board.VERSION = "?"
board.COMMIT = nil :: string?
-- A live backend refreshes heartbeatAt every 30 s; past this it died without exiting.
board.HEARTBEAT_STALE_S = 120
-- An untracked session's file left by a crash is not shown and is cleaned up after this.
board.UNTRACKED_GONE_S = 600

export type GroupId = "failed" | "need" | "decide" | "act" | "continue" | "follow" | "working" | "done" | "idle" | "exited" | "archived"
export type Run = "waiting" | "working" | "done" | "idle" | "failed" | "exited"
export type Lifecycle = "sleeping" | "waking" | "unknown"
export type Analysis = "untracked" | "pending" | "running" | "analyzed" | "failed" | "stale"
export type Task = progress.Task
export type TaskMark = progress.Mark

-- Session groups are exclusive. A working session may also have an open
-- decision, and a new reply is not evidence that a task was completed.
-- Each group's name comes from the catalogs: `groups.<id>.title` heads the
-- group, `groups.<id>.legend` names it in the head's legend and bar.
board.GROUPS = {
	{ id = "failed", tone = "error", token = "error", open = true },
	{ id = "need", tone = "warning", token = "warning", open = true },
	{ id = "decide", tone = "warning", token = "warning", open = true },
	{ id = "act", tone = "info", token = "info", open = true },
	{ id = "continue", tone = "info", token = "info", open = true },
	{ id = "follow", tone = "info", token = "info", open = true },
	{ id = "working", tone = "accent", token = "accent", open = true },
	{ id = "done", tone = "success", token = "success", open = true },
	{ id = "idle", tone = "muted", token = "muted", open = true },
	{ id = "exited", tone = "muted", token = "dim", open = false },
	{ id = "archived", tone = "muted", token = "dim", open = false },
}

export type Item = { text: string, detail: string?, icon: string?, at: string? }

export type Column = {
	id: string,
	label: string,
	icon: string,
	method: string,
	source: string,
	height: number,
	attention: boolean,
	text: string?,
	items: { Item }?,
	status: string,
	-- The writer's reading of an attention column: "decide", "act" or "none"; nil when unclassified.
	kind: string?,
	updatedAt: string?,
	error: string?,
}

export type Session = {
	id: string,
	-- "board": from an omp extension's state file; "agent": an agent Tern reports
	-- that has no state file (another agent program, or an omp without the extension).
	kind: string,
	-- The omp session id, when the agent is omp.
	omp_id: string?,
	title: string,
	cwd: string,
	pane: number?,
	file_digest: string?,
	-- Present only for a unique verified pane in this Tern inventory, never saved.
	location: string?,
	lifecycle: Lifecycle?,
	tracking: boolean,
	-- Absent on older backends, which cannot honor an actions-only request.
	tracking_mode: string?,
	analysis: Analysis,
	tasks: { Task },
	first_analysis: boolean,
	has_recap: boolean?,
	-- Host-only coverage, independent of the Writer's analysis state.
	semantic: boolean?, -- true: classified; false: fallback; nil: not yet classified
	semantic_pending: boolean?,
	semantic_failure: string?,
	message_count: number?,
	live: boolean,
	heartbeat: number?,
	ended: number?,
	-- The backend instance that wrote this state, when known.
	started_at: string?,
	backend_pid: number?,
	activity: string,
	source_activity: string?,
	native_eligible: boolean?,
	source_since: string?,
	since: string,
	since_s: number?,
	message: string?,
	question: string?,
	turn: number,
	-- The preset's own name ("" or nil for a built-in one) and its id: config.preset_name names it.
	preset: string?,
	preset_id: string?,
	columns: { Column },
	writer_state: string,
	writer_model: string,
	writer_resolved: string?,
	writer_error: string?,
	-- When the writer retries a failed update by itself (epoch seconds); nil when it waits for the next run.
	writer_retry_at: number?,
	resume_argv: { string },
	resume_cwd: string,
	-- The omp session file `omp --resume` reopens; nil for an in-memory session.
	session_file: string?,
	-- Set by the host for an exited session whose omp session file is gone:
	-- deleted (`/delete`, or by hand), never written (no reply yet), or none.
	missing: boolean,
	-- The board extension's version the session's omp runs (`backend.version`); nil
	-- for an extension before 0.4.0 and for agents without a state file.
	backend_version: string?,
	-- The commit that extension's plugin was installed from (`backend.commit`), when the updater installed it.
	backend_commit: string?,
}

export type Prefs = {
	archived: { [string]: boolean },
	-- The activity `since` the user last looked at, per session: a finished run
	-- they have seen is idle rather than done.
	seen: { [string]: string },
	taskMarks: { [string]: progress.Marks }?,
	unavailable: boolean?,
}

export type Settings = {
	keep_exited: boolean,
	idle_after_s: number,
	-- How long an exited tracked session stays before its files are deleted; nil keeps it.
	exited_keep_s: number?,
}

export type Card = {
	session: Session,
	group: GroupId,
	exited: boolean,
	run: Run,
	analysis: Analysis,
	tasks: { Task },
	-- The blocking question, execution error, or highest priority user step.
	attention: string?,
	ask: string?,
}

export type Group = { id: GroupId, title: string, label: string, tone: string, token: string, cards: { Card } }

export type Model = {
	groups: { Group },
	counts: { [string]: number },
	total: number,
	-- Sessions whose files may be deleted (see board.due): untracked ones whose
	-- backend died long ago (a crash), and tracked ones exited longer than `exited_keep_s`.
	remove: { string },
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

local function str(v: any): string?
	return if type(v) == "string" then v else nil
end

local function tbl(v: any): { [any]: any }
	return if type(v) == "table" then v else {}
end

local function num(v: any, fallback: number): number
	return if type(v) == "number" then v else fallback
end

local function items_of(raw: any): { Item }?
	if type(raw) ~= "table" then
		return nil
	end
	local out: { Item } = {}
	for _, it in raw do
		if type(it) == "table" and type(it.text) == "string" then
			table.insert(out, { text = it.text, detail = str(it.detail), icon = str(it.icon), at = str(it.at) })
		end
	end
	return out
end

-- Old backends may have no attentionKind. Match a leading "none" without
-- mistaking "nobody" or "无法…" for a negative answer.
local NONE_WORDS = { "none", "nothing", "n/a" }
local NONE_ZH = { "无", "没有", "暂无" }
local NONE_ZH_NEXT: { [string]: boolean } = { ["。"] = true, ["，"] = true, ["；"] = true, ["（"] = true, ["："] = true, ["、"] = true, ["待"] = true, ["需"] = true }

local function says_none(text: string): boolean
	local t = string.lower(string.match(text, "^[%s%-%*]*(.-)%s*$") or "")
	if t == "" then
		return true
	end
	for _, w in NONE_WORDS do
		if string.sub(t, 1, #w) == w and not string.match(string.sub(t, #w + 1, #w + 1), "%a") then
			return true
		end
	end
	for _, w in NONE_ZH do
		if string.sub(t, 1, #w) == w then
			local rest = string.sub(t, #w + 1)
			if rest == "" or string.match(rest, "^[%p%s]") or NONE_ZH_NEXT[string.sub(rest, 1, 3)] then
				return true
			end
		end
	end
	return false
end

-- No structured result yet. A legacy column is evidence only for its own
-- turn, not a persistent backlog. "None" confirms coverage, not completion.
local function legacy(columns: { Column }, title: string): ({ Task }, Analysis)
	local state: Analysis = "pending"
	for _, c in columns do
		if not c.attention or #c.id > 40 or not string.match(c.id, "^[A-Za-z0-9_%-]+$") then continue end
		if c.status ~= "fresh" or not c.updatedAt or not c.text then
			if state == "pending" and c.updatedAt then state = "stale" end
			continue
		end
		state = "analyzed"
		if c.kind == "none" or (not c.kind and says_none(c.text)) or not string.find(c.text, "%S") then continue end
		local goal, source = "", ""
		for _, col in columns do
			if col.method ~= "prompt" or col.status ~= "fresh" or not col.text then continue end
			if col.id == "goal" then goal = board.plain(col.text)
			elseif col.id == "inProgress" then source = board.plain(col.text) end
		end
		local task: Task = {
			id = "legacy-" .. c.id, title = title, goal = goal, status = c.kind or "decide", owner = "me",
			-- Only Writer summaries may leave the detail lease. Custom raw
			-- and command columns can contain entire transcripts or secrets.
			next = if c.method == "prompt" then c.text else i18n.t("card.check_attention"),
			delivered = {}, remaining = {}, evidence = source,
			updatedAt = c.updatedAt, revision = "legacy:" .. c.updatedAt,
		}
		return { task }, state
	end
	return {}, state
end

local function projection(raw: any, columns: { Column }, writer: any, current: boolean): ({ Task }, Analysis)
	local tasks: { Task }
	local analysis: Analysis
	if raw.tasks ~= nil then
		local decoded = progress.decode(raw.tasks)
		if not decoded then return {}, "failed" end
		tasks = decoded
		analysis = if current then "analyzed" else "stale"
	else
		tasks, analysis = legacy(columns, str(raw.title) or raw.sessionId)
	end
	if writer.state == "running" then return tasks, "running" end
	if writer.state == "failed" then return tasks, if raw.tasks ~= nil then "stale" else "failed" end
	return tasks, analysis
end

-- A decoded state file as a Session, or nil when it is not one of ours.
function board.parse(raw: any, compact: boolean?): Session?
	if type(raw) ~= "table" or raw.schema ~= board.SCHEMA or type(raw.sessionId) ~= "string"
		or not string.match(raw.sessionId, "^[%w_%-][%w_.%-]*$") then
		return nil
	end
	local writer = tbl(raw.writer)
	local turn = num(raw.turn, 0)
	local current = writer.state == "idle" and writer.coveredTurn == turn and num(writer.invalidatedThrough, -1) < turn
	local mode = if raw.trackingMode == "basic" or raw.trackingMode == "actions" or raw.trackingMode == "full"
		then raw.trackingMode :: string else nil
	local tracking = raw.tracking == true and mode ~= "basic"
	local columns: { Column } = {}
	for _, c in tbl(if mode == "basic" or mode == "actions" then nil else raw.columns) do
		if type(c) == "table" and type(c.id) == "string" and (not compact or (c.attention == true and raw.tasks == nil)) then
			-- Stale text remains readable, but neither a previous turn nor a writer still
			-- computing this turn can ask the user for a new decision.
			local method = str(c.method) or "prompt"
			local status = str(c.status) or "pending"
			if status == "fresh" and c.attention == true and (c.coversTurn ~= turn or not progress.stamp(c.updatedAt)
				or (method == "prompt" and not current)) then
				status = "stale"
			end
			table.insert(columns, {
				id = c.id,
				label = str(c.label) or c.id,
				icon = str(c.icon) or "note",
				method = method,
				source = str(c.source) or "transcript",
				height = math.clamp(num(c.height, 3), 1, 40),
				attention = c.attention == true,
				text = str(c.text),
				kind = if c.attentionKind == "decide" or c.attentionKind == "act" or c.attentionKind == "none"
					then c.attentionKind :: string
					else nil,
				items = if compact then nil else items_of(c.items),
				status = status,
				updatedAt = str(c.updatedAt),
				error = str(c.error),
			})
		end
	end
	local argv: { string } = {}
	for _, a in tbl(tbl(raw.resume).argv) do
		if type(a) == "string" then
			table.insert(argv, a)
		end
	end
	local activity = tbl(raw.activity)
	local backend = tbl(raw.backend)
	local pane = tbl(raw.tern).pane
	local since = str(activity.since) or ""
	local tasks: { Task }, analysis: Analysis
	if tracking then
		tasks, analysis = projection(raw, columns, writer, current)
	else
		tasks, analysis = {}, "untracked"
	end
	local messages = raw.messages
	local delta = writer.lastDelta
	return {
		id = raw.sessionId,
		kind = "board",
		omp_id = raw.sessionId,
		title = str(raw.title) or raw.sessionId,
		cwd = str(raw.cwd) or "",
		pane = if type(pane) == "number" then pane else nil,
		tracking = tracking,
		tracking_mode = mode,
		tasks = tasks,
		analysis = analysis,
		first_analysis = tracking and type(delta) == "table" and type(delta.fromEntry) ~= "string",
		message_count = if tracking and mode ~= "actions" and type(messages) == "table" and type(messages.items) == "table"
			then #messages.items + num(messages.dropped, 0) else nil,
		live = raw.live == true,
		heartbeat = board.epoch(str(raw.heartbeatAt)),
		ended = board.epoch(str(raw.endedAt)),
		started_at = str(raw.startedAt),
		backend_pid = if type(backend.pid) == "number" then backend.pid else nil,
		activity = str(activity.state) or "idle",
		source_activity = str(activity.state) or "idle",
		native_eligible = raw.tracking == false and (raw.trackingMode == nil or raw.trackingMode == "basic")
			and backend.kind == "omp" and (activity.state == "idle" or activity.state == "done"),
		source_since = since,
		since = since,
		since_s = board.epoch(since),
		message = str(activity.message),
		question = str(activity.question),
		turn = turn,
		preset = str(tbl(raw.preset).name),
		preset_id = str(tbl(raw.preset).id),
		columns = columns,
		writer_state = str(writer.state) or "idle",
		writer_model = str(writer.model) or "",
		writer_resolved = str(writer.resolved),
		writer_error = str(writer.lastError),
		writer_retry_at = board.epoch(str(writer.retryAt)),
		resume_argv = argv,
		resume_cwd = str(tbl(raw.resume).cwd) or str(raw.cwd) or "",
		session_file = str(raw.sessionFile),
		missing = false,
		backend_version = str(backend.version),
		backend_commit = str(backend.commit),
	}
end

-- Inventory owns lifecycle, not the cached backend snapshot. Retain the
-- snapshot's generation and tasks for local marks, never its run feedback.
function board.unavailable(s: Session, lifecycle: Lifecycle, pane: number?, location: string?): Session
	local t = table.clone(s)
	t.lifecycle, t.pane, t.location = lifecycle, pane, location
	t.activity, t.question, t.message = "idle", nil, nil
	t.native_eligible = lifecycle == "sleeping" and pane ~= nil and s.native_eligible == true
	t.missing = false
	if t.analysis == "running" then t.analysis = "stale" end
	if t.writer_state == "running" then t.writer_state = "idle" end
	t.writer_retry_at = nil
	return t
end

function board.exited(s: Session, now: number): boolean
	return not s.lifecycle and (not s.live or s.heartbeat == nil or now - s.heartbeat > board.HEARTBEAT_STALE_S)
end

-- A build of the board as people read it: "v0.4.0", with its commit when known.
function board.build_label(version: string?, commit: string?): string
	local label = if version then "v" .. version else i18n.t("build.older")
	return if version and commit then label .. " (" .. string.sub(commit, 1, 7) .. ")" else label
end

-- Whether a running omp session runs another build of the board extension than
-- this plugin ships: it loads the new one only when it restarts. Commits count
-- when this copy knows its own (an update from main keeps the version).
function board.outdated(s: Session, now: number): boolean
	if s.kind ~= "board" or s.lifecycle or board.exited(s, now) then
		return false
	end
	return s.backend_version ~= board.VERSION or (board.COMMIT ~= nil and s.backend_commit ~= board.COMMIT)
end

-- Tasks are ordered with decisions, operations and reviews first.
function board.attention(s: Session, effective: { Task }?): (string?, string?)
	local task = (effective or s.tasks)[1]
	if not s.tracking or not task then return nil, nil end
	local status = task.status
	if status == "act" or status == "decide" or status == "review" then
		return if task.next ~= "" then task.next else task.title, if status == "decide" then "decide" else "act"
	end
	return nil, nil
end

local function activity(s: Session, prefs: Prefs, settings: Settings, now: number): Run
	if s.lifecycle then return "idle" end
	if s.activity == "waiting" or s.activity == "working" or s.activity == "failed" then
		return s.activity :: Run
	end
	if s.activity == "done" and prefs.seen[s.id] ~= s.since and (s.since_s == nil or now - s.since_s < settings.idle_after_s) then
		return "done"
	end
	return "idle"
end

local function card_for(s: Session, prefs: Prefs, settings: Settings, now: number, exited: boolean): Card?
	local archived = prefs.archived[s.id]
	if exited and (not s.tracking or (not archived and not settings.keep_exited)) then return nil end
	local run: Run = if exited then "exited" else activity(s, prefs, settings, now)
	local tasks = progress.effective(s.tasks, if prefs.taskMarks then prefs.taskMarks[s.id] else nil, now)
	local attention, ask = board.attention(s, tasks)
	local id: GroupId
	if run == "waiting" then
		id, attention, ask = "need", s.question or i18n.t("session.waiting_for_you"), nil
	elseif run == "failed" then
		id, attention = "failed", s.message
	elseif run == "working" or run == "exited" then
		id = run
	elseif ask then
		id = if ask == "act" then "act" else "decide"
	elseif tasks[1] and tasks[1].status == "continue" and (s.tracking or tasks[1].nativeKind) then
		id = "continue"
	elseif not s.tracking and tasks[1] and tasks[1].nativeKind then
		-- A suggestion can organize the queue without becoming a Writer
		-- request, an exported attention string or a notification.
		local status = tasks[1].status
		if status == "follow" then id, attention = "follow", tasks[1].next
		elseif status == "act" then id = "act"
		else id = run end
	else
		id = run
	end
	local card: Card = {
		session = s, group = if archived then "archived" else id, exited = exited,
		run = run, analysis = s.analysis, tasks = tasks, attention = attention, ask = ask,
	}
	return card
end

function board.group(s: Session, prefs: Prefs, settings: Settings, now: number): (GroupId?, string?, string?)
	local card = card_for(s, prefs, settings, now, board.exited(s, now))
	if not card then return nil, nil, nil end
	return card.group, card.attention, card.ask
end

function board.task_mark(card: Card, taskId: string, revision: string, action: string, now: number): TaskMark?
	if card.exited or card.group == "archived" then return nil end
	if not card.session.tracking and not (card.tasks[1] and card.tasks[1].nativeKind) then return nil end
	return progress.mark(card.tasks, taskId, revision, action, now)
end

local function cardTime(card: Card): number
	local first = card.tasks[1]
	return (if first and first.nativeKind then board.epoch(first.updatedAt) else card.session.since_s) or 0
end

local function before(a: Card, b: Card): boolean
	local ta, tb = cardTime(a), cardTime(b)
	if ta ~= tb then
		return ta > tb
	end
	return a.session.id < b.session.id
end

function board.build(sessions: { Session }, prefs: Prefs, settings: Settings, now: number): Model
	local by: { [string]: { Card } } = {}
	local counts: { [string]: number } = {
		action = 0, analyzed = 0, eligible = 0, recaps = 0, semantic = 0, semanticFailed = 0, semanticPending = 0, quota = 0,
	}
	for _, g in board.GROUPS do
		by[g.id] = {}
		counts[g.id] = 0
	end
	local remove: { string } = {}
	local total = 0
	for _, s in sessions do
		local exited = board.exited(s, now)
		-- When it exited: the clean exit's time, else the last heartbeat of a crashed process.
		local gone = s.ended or s.heartbeat
		local keep = settings.exited_keep_s
		-- Exited past the retention, or nothing left to resume.
		local expired = keep ~= nil and gone ~= nil and now - gone > keep
		if s.tracking and exited and (s.missing or expired) then
			table.insert(remove, s.id)
			continue
		end
		local card = card_for(s, prefs, settings, now, exited)
		if not card then
			if not s.tracking and s.heartbeat and now - s.heartbeat > board.UNTRACKED_GONE_S then
				table.insert(remove, s.id)
			end
			continue
		end
		table.insert(by[card.group], card)
		counts[card.group] += 1
		total += 1
		if not exited and card.group ~= "archived" then
			if card.run == "waiting" or card.ask or card.group == "act" then counts.action += 1 end
			if card.analysis == "analyzed" then counts.analyzed += 1 end
			if (not s.lifecycle or (s.lifecycle == "sleeping" and s.native_eligible)) and not s.tracking
				and s.session_file and (card.run == "idle" or card.run == "done") then
				counts.eligible += 1
				if s.has_recap then counts.recaps += 1 end
				if s.semantic then counts.semantic += 1
				elseif s.semantic == false then
					counts.semanticFailed += 1
					if s.semantic_failure == "quota" then counts.quota += 1 end
				elseif s.semantic_pending then counts.semanticPending += 1 end
			end
		end
	end
	local groups: { Group } = {}
	for _, g in board.GROUPS do
		local cards = by[g.id]
		table.sort(cards, before)
		local group: Group = {
			id = g.id :: GroupId,
			title = i18n.t("groups." .. g.id .. ".title"),
			label = i18n.t("groups." .. g.id .. ".legend"),
			tone = g.tone,
			token = g.token,
			cards = cards,
		}
		table.insert(groups, group)
	end
	return { groups = groups, counts = counts, total = total, remove = remove }
end

-- How long the board watches a session qualify for deletion before it deletes
-- it, and the longest pause between two checks it still counts as watching.
-- A machine waking from sleep shows every heartbeat as old until the backends
-- write again (every 30 s), and a backend outside Tern shows in no pane.
board.DELETE_AFTER_S = 120
board.WATCH_GAP_S = 30

-- Which of `candidates` (Model.remove) to delete now. `watching` maps each
-- candidate to when the board first saw it qualify, and is updated; `last` is
-- the previous check's time, nil at the first. A pause longer than WATCH_GAP_S
-- (sleep, or no board open) starts the watch over. A session Tern shows
-- running in a pane (`running`, by omp session id) is never deleted.
function board.due(watching: { [string]: number }, candidates: { string }, running: { [string]: boolean }, now: number, last: number?): { string }
	if last == nil or now - last > board.WATCH_GAP_S then
		table.clear(watching)
	end
	local still: { [string]: boolean } = {}
	local out: { string } = {}
	for _, id in candidates do
		if not running[id] then
			still[id] = true
			local since = watching[id] or now
			watching[id] = since
			if now - since >= board.DELETE_AFTER_S then
				table.insert(out, id)
			end
		end
	end
	for id in watching do
		if not still[id] then
			watching[id] = nil
		end
	end
	return out
end

-- What `tern inspect` says a pane runs: its omp session id, or false when it
-- is another agent. A pane missing from the map is not known yet.
export type OmpOf = { [number]: string | false }

-- Whether every live pane in the feed is known in `omp_of`: until then a card's id
-- (an omp session id, or `pane:N`) is not settled, so prefs must not be pruned.
function board.resolved(rows: { agents.Row }, omp_of: OmpOf): boolean
	for _, r in rows do
		if r.state ~= "exited" and omp_of[r.pane] == nil then
			return false
		end
	end
	return true
end

-- Whether the board may forget prefs of cards it no longer shows. Only a
-- window's feed lists every agent: the daemon fallback lists omp panes only,
-- so a hidden agent of another kind would lose its Hide. `window_rows` is the
-- fresh window feed, nil when the board shows the fallback or nothing.
function board.can_prune(window_rows: { agents.Row }?, omp_of: OmpOf): boolean
	return window_rows ~= nil and board.resolved(window_rows, omp_of)
end

-- The activities of an agent whose turn ended.
local ENDED: { [string]: boolean } = { done = true, idle = true }

-- Concurrent resumes share one card. Never hide a question behind a busy
-- pane, or show a finished turn while another pane is still running.
local PRIORITY: { [string]: number } = { waiting = 4, working = 3, done = 2, idle = 1 }

local function prefer(a: agents.Row, b: agents.Row): boolean
	local pa, pb = PRIORITY[agents.activity(a) :: string], PRIORITY[agents.activity(b) :: string]
	if pa ~= pb then
		return pa > pb
	end
	return a.since > b.since or (a.since == b.since and a.pane < b.pane)
end

-- `sessions` plus a card for every live agent the rows list that has no
-- state file. A state file's session is matched to a row by its omp session id
-- (`omp_of`, from `tern inspect`), never by the pane it saved alone: after a
-- restart that pane id may belong to another program. A matched session takes
-- the row's pane (Go's target) and, with `from_tern` (the rows are a window's,
-- not the daemon fallback's), its activity from Tern too, so every card counts
-- as Tern's Agents panel does; the backend's question still shows. A pane not
-- in `omp_of` yet waits: its card's id would change once it is known.
function board.with_agents(sessions: { Session }, rows: { agents.Row }, omp_of: OmpOf, now: number, from_tern: boolean,
	locations: agents.Locations?, windows: boolean?, owners: agents.Owners?): { Session }
	-- Inspect sees every pane, even when only one of two concurrent resumes
	-- appears in the window feed. In that case neither is a safe Go target.
	local pane_of: { [string]: number | false } = {}
	local sleepers: { [string]: number } = {}
	for pane, id in omp_of do
		if type(id) == "string" then
			pane_of[id] = if pane_of[id] == nil then pane else false
			local owner = if owners then owners[pane] else nil
			if owner and (owner.sleeping or owner.waking) and (not sleepers[id] or pane < sleepers[id]) then
				sleepers[id] = pane
			end
		end
	end
	local row_of: { [string]: agents.Row } = {}
	for _, r in rows do
		local id = omp_of[r.pane]
		if type(id) == "string" and r.state ~= "exited" and (not row_of[id] or prefer(r, row_of[id])) then
			row_of[id] = r
		end
	end
	local out: { Session } = {}
	local inMemory: { [number]: boolean } = {}
	for _, s in sessions do
		local live = not board.exited(s, now)
		local match = pane_of[s.id]
		local candidate = if type(match) == "number" then match else nil
		local owner = if owners and candidate then owners[candidate] else nil
		local r = if live then row_of[s.id] else nil
		row_of[s.id] = nil
		-- A sleeping pane can outlive both its heartbeat and its feed row.
		-- Neither an id collision nor a stale snapshot in an awake pane is
		-- evidence of an exit, a running backend or a safe wake destination.
		if sleepers[s.id] then
			sleepers[s.id] = nil
			if owner and owner.file == s.session_file and candidate then
				local sleeper = board.unavailable(s, if owner.waking then "waking" else "sleeping",
					candidate, if locations then locations[candidate] else nil)
				if live then sleeper.native_eligible = false end
				table.insert(out, sleeper)
			else
				table.insert(out, board.unavailable(s, "unknown"))
			end
			continue
		elseif owners and match ~= nil and (not live or (owner and owner.file ~= s.session_file)) then
			table.insert(out, board.unavailable(s, "unknown"))
			continue
		end
		if live and not s.session_file and match == nil and s.pane and omp_of[s.pane] == false then
			inMemory[s.pane] = true
		end
		local pane = if live then candidate else nil
		local location = if pane and locations then locations[pane] else nil
		local activity = if r and from_tern then agents.activity(r) else nil
		-- Tern can go quiet while omp waits for a tool, a child or another approval.
		-- Its inbox still owns the seen bit once the backend has settled.
		-- An unread alert or an idle pane cannot clear a verified run error.
		if s.activity == "waiting" or (s.activity == "working" and activity ~= "waiting")
			or (s.activity == "failed" and activity ~= "waiting" and activity ~= "working") then
			activity = nil
		end
		if pane ~= s.pane or location ~= s.location or (activity and activity ~= s.activity) then
			local t = table.clone(s)
			t.pane, t.location = pane, location
			if r and activity and activity ~= s.activity then
				t.activity = activity
				-- Done and idle differ only in whether you looked: the turn still ended
				-- when the backend says, which Tern does not report.
				if not (ENDED[activity] and ENDED[s.activity] and s.since_s) then
					t.since = tostring(r.since)
					t.since_s = r.since
					t.message = nil
				end
				t.question = if activity == "waiting" then i18n.t("session.waiting_for_you") else nil
			end
			table.insert(out, t)
		else
			table.insert(out, s)
		end
	end
	local function add_agent(source: number, omp: string?, r: agents.Row?, activity: string, lifecycle: Lifecycle?)
		local pane = if omp and pane_of[omp] == false then nil else source
		local owner = if lifecycle and pane and owners then owners[pane] else nil
		local cwd = if owner then owner.cwd elseif r and not lifecycle then r.cwd else nil
		local title = if owner then owner.title elseif r and not lifecycle then r.title else nil
		local base = if not title and cwd then string.match(cwd, if windows then "([^/\\]+)[/\\]*$" else "([^/]+)/*$") else nil
		table.insert(out, {
			id = omp or ("pane:" .. source),
			kind = "agent",
			file_digest = if r and not lifecycle then r.file_digest else nil,
			omp_id = omp,
			title = title or base or (if not pane and omp then omp else i18n.t("session.agent_title", { pane = tostring(source) })),
			cwd = cwd or "",
			pane = pane,
			location = if pane and locations then locations[pane] else nil,
			lifecycle = lifecycle,
			native_eligible = lifecycle == "sleeping" and owner ~= nil,
			tracking = false,
			analysis = "untracked",
			tasks = {},
			first_analysis = false,
			live = not lifecycle,
			heartbeat = if not lifecycle then now else nil,
			activity = activity,
			since = if r then tostring(r.since) else "sleep:" .. tostring(source),
			since_s = if r then r.since else nil,
			message = if r and not lifecycle and ENDED[activity] then r.error or r.message else nil,
			question = if activity == "waiting" then i18n.t("session.waiting_for_you") else nil,
			turn = 0,
			columns = {},
			writer_state = "idle",
			writer_model = "",
			resume_argv = {},
			resume_cwd = cwd or "",
			session_file = if owner then owner.file else nil,
			missing = false,
		})
	end
	-- Anything left has no state file. Consume its feed row as well, even
	-- when another pane claims the same id and neither may be targeted.
	for id, source in sleepers do
		local owner = (owners :: agents.Owners)[source]
		local lifecycle: Lifecycle = if not pane_of[id] then "unknown" elseif owner.waking then "waking" else "sleeping"
		add_agent(source, id, row_of[id], "idle", lifecycle)
		row_of[id] = nil
	end
	for _, r in rows do
		local activity = agents.activity(r)
		local known = omp_of[r.pane]
		local omp: string? = if type(known) == "string" then known else nil
		if activity and known ~= nil and not inMemory[r.pane] and (not omp or row_of[omp] == r) then
			add_agent(r.pane, omp, r, activity, nil)
		end
	end
	return out
end

-- "~/coding/x" for a path under `home`.
function board.short_path(path: string, home: string?): string
	if home and home ~= "" and string.sub(path, 1, #home) == home then
		return "~" .. string.sub(path, #home + 1)
	end
	return path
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

-- ---- Markdown ----

-- Line ends and these count as whitespace for CommonMark's emphasis rules.
local function is_space(cp: number?): boolean
	return cp == nil or cp == 32 or cp == 9 or cp == 0xA0 or cp == 0x3000
end

-- ASCII punctuation, and the Latin-1, general, CJK and fullwidth punctuation blocks.
local function is_punct(cp: number?): boolean
	if cp == nil then
		return false
	elseif cp < 128 then
		return string.match(string.char(cp), "%p") ~= nil
	end
	return (cp >= 0xA1 and cp <= 0xBF)
		or (cp >= 0x2010 and cp <= 0x205E)
		or (cp >= 0x3001 and cp <= 0x303F)
		or (cp >= 0xFE10 and cp <= 0xFE4F)
		or (cp >= 0xFF01 and cp <= 0xFF0F)
		or (cp >= 0xFF1A and cp <= 0xFF20)
		or (cp >= 0xFF3B and cp <= 0xFF40)
		or (cp >= 0xFF5B and cp <= 0xFF65)
end

local function bold_line(line: string): string
	local ok, decoded = pcall(function(): { number }
		local t = {}
		for _, cp in utf8.codes(line) do
			table.insert(t, cp)
		end
		return t
	end)
	if not ok then
		return line
	end
	local cps: { number } = decoded
	local n = #cps
	-- Where each `**` outside code spans starts.
	local marks: { number } = {}
	local code = 0 -- length of the backtick run that opened a code span; 0 outside one
	local i = 1
	while i <= n do
		local cp = cps[i]
		local j = i
		while (cp == 96 or cp == 42) and j < n and cps[j + 1] == cp do
			j += 1
		end
		if cp == 96 then
			local run = j - i + 1
			code = if code == 0 then run elseif code == run then 0 else code
		elseif cp == 42 and code == 0 and j - i == 1 then
			table.insert(marks, i)
		end
		i = j + 1
	end
	local moved = false
	for k = 1, #marks - 1, 2 do
		local o, c = marks[k], marks[k + 1]
		local inner = c - o - 2
		-- An opening `**` between a letter and punctuation cannot open: the punctuation goes before it.
		if inner >= 2 and is_punct(cps[o + 2]) and not is_space(cps[o - 1]) and not is_punct(cps[o - 1]) then
			cps[o], cps[o + 1], cps[o + 2] = cps[o + 2], 42, 42
			inner -= 1
			moved = true
		end
		-- A closing `**` between punctuation and a letter cannot close: the punctuation goes after it.
		if inner >= 2 and is_punct(cps[c - 1]) and not is_space(cps[c + 2]) and not is_punct(cps[c + 2]) then
			cps[c - 1], cps[c], cps[c + 1] = 42, 42, cps[c - 1]
			moved = true
		end
	end
	if not moved then
		return line
	end
	local parts = table.create(n)
	for _, cp in cps do
		table.insert(parts, utf8.char(cp))
	end
	return table.concat(parts)
end

-- `text` as Markdown a CommonMark renderer reads as meant. Its emphasis rules
-- do not close `**a。**例` or open `例**「a」**`: one punctuation mark moves
-- outside the `**` (`**a**。例`), which lets the bold render. Code is untouched.
function board.markdown(text: string): string
	local out = {}
	local fence = false
	for line in string.gmatch(text .. "\n", "([^\n]*)\n") do
		if string.match(line, "^%s*```") or string.match(line, "^%s*~~~") then
			fence = not fence
			table.insert(out, line)
		else
			table.insert(out, if fence then line else bold_line(line))
		end
	end
	return table.concat(out, "\n")
end

-- `text` without Markdown's bold and code marks, for one-line previews.
function board.plain(text: string): string
	return (string.gsub(string.gsub(text, "%*%*", ""), "`", ""))
end

return board
