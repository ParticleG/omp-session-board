--!strict
-- The board model: decoded session state files (docs/contract.md), the board
-- config and the user's board preferences in; groups of cards out. Pure Luau:
-- its words come through i18n.luau, so tests run under the plain `luau` CLI.

local agents = require("./agents")
local i18n = require("./i18n")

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

export type GroupId = "need" | "decide" | "act" | "follow" | "working" | "failed" | "done" | "idle" | "exited" | "archived"

-- "need" is Tern's own Need you: the agent blocks on the user (a question or
-- approval dialog, or a prompt Tern could not deliver). "decide" and "act" are
-- the board's: the agent's turn ended with nothing blocking, and a tracked
-- session's attention column says what its last reply left for the user,
-- something to choose, answer or approve ("decide") or only a step the user
-- takes themselves ("act"). The writer tells which.
-- Each group's name comes from the catalogs: `groups.<id>.title` heads the
-- group, `groups.<id>.legend` names it in the head's legend and bar.
board.GROUPS = {
	{ id = "need", tone = "error", token = "error", open = true },
	{ id = "decide", tone = "warning", token = "warning", open = true },
	{ id = "act", tone = "info", token = "info", open = true },
	{ id = "follow", tone = "muted", token = "muted", open = true },
	{ id = "working", tone = "accent", token = "accent", open = true },
	{ id = "failed", tone = "error", token = "error", open = true },
	{ id = "done", tone = "success", token = "success", open = true },
	{ id = "idle", tone = "muted", token = "muted", open = false },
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

-- Host-only, never decoded from the writer's columns or session state.
export type Hint = {
	kind: string, at: string, revision: string, reason: string, historical: boolean,
	recap: string?, prediction: string?, semantic: boolean?, passive: boolean?,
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
	tracking: boolean,
	live: boolean,
	heartbeat: number?,
	ended: number?,
	activity: string,
	since: string,
	-- The backend generation and activity before a window agent supplies its own.
	started_at: string?,
	backend_pid: number?,
	source_activity: string?,
	source_since: string?,
	-- The file observed with an extensionless agent's title, not the pane cache.
	file_digest: string?,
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
	native_eligible: boolean?,
	hint: Hint?,
	analysis: ("pending" | "unavailable")?,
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
	-- A missing preferences record is empty. An unreadable archive is not.
	unavailable: boolean?,
	archived: { [string]: boolean },
	-- The activity `since` the user last looked at, per session: a finished run
	-- they have seen is idle rather than done.
	seen: { [string]: string },
	-- Only this answer is dismissed, even if a later relay carries it forward.
	dismissed: { [string]: string }?,
}

function board.preferences(ok: boolean, raw: any, null: any): Prefs
	local p: { [string]: any } = if ok and type(raw) == "table" then raw else {}
	local unavailable = not ok or (raw ~= nil and type(raw) ~= "table")
		or (p.archived ~= nil and p.archived ~= null and type(p.archived) ~= "table")
	local archived: { [string]: boolean } = {}
	local seen: { [string]: string } = {}
	for k, v in (if type(p.archived) == "table" then p.archived else {}) do
		if type(v) ~= "boolean" then unavailable = true end
		if v == true then archived[tostring(k)] = true end
	end
	for k, v in (if type(p.seen) == "table" then p.seen else {}) do
		if type(v) == "string" then seen[tostring(k)] = v end
	end
	local dismissed: { [string]: string } = {}
	for k, v in (if type(p.dismissed) == "table" then p.dismissed else {}) do
		if type(v) == "string" then dismissed[tostring(k)] = v end
	end
	return { archived = archived, seen = seen, dismissed = dismissed, unavailable = unavailable }
end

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
	-- Why the card is in "need you": the agent's question, or the attention column's value.
	attention: string?,
	-- What the attention column asks: "decide" or "act"; nil without one.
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

-- A decoded state file as a Session, or nil when it is not one of ours.
function board.parse(raw: any): Session?
	if type(raw) ~= "table" or raw.schema ~= board.SCHEMA or type(raw.sessionId) ~= "string" then
		return nil
	end
	local columns: { Column } = {}
	for _, c in tbl(raw.columns) do
		if type(c) == "table" and type(c.id) == "string" then
			table.insert(columns, {
				id = c.id,
				label = str(c.label) or c.id,
				icon = str(c.icon) or "note",
				method = str(c.method) or "prompt",
				source = str(c.source) or "transcript",
				height = math.clamp(num(c.height, 3), 1, 40),
				attention = c.attention == true,
				text = str(c.text),
				kind = if c.attentionKind == "decide" or c.attentionKind == "act" or c.attentionKind == "none"
					then c.attentionKind :: string
					else nil,
				items = items_of(c.items),
				status = str(c.status) or "pending",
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
	local state = str(activity.state) or "idle"
	local backend = tbl(raw.backend)
	local writer = tbl(raw.writer)
	local pane = tbl(raw.tern).pane
	local since = str(activity.since) or ""
	return {
		id = raw.sessionId,
		kind = "board",
		omp_id = raw.sessionId,
		title = str(raw.title) or raw.sessionId,
		cwd = str(raw.cwd) or "",
		pane = if type(pane) == "number" then pane else nil,
		tracking = raw.tracking == true,
		live = raw.live == true,
		heartbeat = board.epoch(str(raw.heartbeatAt)),
		ended = board.epoch(str(raw.endedAt)),
		started_at = str(raw.startedAt),
		backend_pid = if type(backend.pid) == "number" then backend.pid else nil,
		activity = state,
		since = since,
		source_activity = state,
		source_since = since,
		since_s = board.epoch(since),
		message = str(activity.message),
		question = str(activity.question),
		turn = num(raw.turn, 0),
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
		native_eligible = raw.tracking == false and (raw.trackingMode == nil or raw.trackingMode == "basic")
			and backend.kind == "omp" and (activity.state == "idle" or activity.state == "done"),
		missing = false,
		backend_version = str(backend.version),
		backend_commit = str(backend.commit),
	}
end

function board.exited(s: Session, now: number): boolean
	return not s.live or s.heartbeat == nil or now - s.heartbeat > board.HEARTBEAT_STALE_S
end

-- The control-file rename is asynchronous. A session may have resumed
-- (and even exited again) by the time it completes.
function board.same_exit(before: Session, current: Session?, now: number): boolean
	return current ~= nil and before.id == current.id and before.tracking and current.tracking
		and board.exited(before, now) and board.exited(current, now)
		and before.session_file == current.session_file and before.turn == current.turn
		and before.live == current.live and before.ended == current.ended and before.heartbeat == current.heartbeat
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
	if s.kind ~= "board" or board.exited(s, now) then
		return false
	end
	return s.backend_version ~= board.VERSION or (board.COMMIT ~= nil and s.backend_commit ~= board.COMMIT)
end

-- Words a writer uses to say nothing waits on the user, as the whole answer or
-- its lead ("none", "None — the agent asked nothing", "无。", "无待决问题").
local NONE_WORDS = { "none", "nothing", "n/a" }
local NONE_ZH = { "无", "没有", "暂无" }
-- What may follow a Chinese "none" word: punctuation, or 待/需 ("无待决问题", "无需…"); not "无法…".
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

-- What the first attention column leaves for the user in the latest run, and
-- whether to decide or act. A stale or failed column still holds an earlier
-- run's text, maybe a question the user has answered since, so it says
-- nothing. One the writer did not classify (older backends, raw and command
-- columns) counts as a decision unless its text says "none".
function board.attention(s: Session): (string?, string?)
	for _, c in s.columns do
		if c.attention and c.status == "fresh" and c.text then
			if c.kind == "decide" or c.kind == "act" then
				return c.text, c.kind
			elseif c.kind == nil and not says_none(c.text) then
				return c.text, "decide"
			end
		end
	end
	return nil, nil
end

-- Which group a session's card belongs in, or nil when it is not shown; what
-- the card says waits on the user; and whether that is to decide or act. The
-- agent's state decides first, as Tern's Agents panel does; a turn that ended
-- with something left for the user goes to Decide or To do instead of Done or Idle.
function board.group(s: Session, prefs: Prefs, settings: Settings, now: number): (GroupId?, string?, string?)
	local exited = board.exited(s, now)
	if exited and not s.tracking then
		return nil, nil, nil
	end
	local attention: string?, ask: string? = nil, nil
	if s.activity == "waiting" then
		attention = s.question or i18n.t("session.waiting_for_you")
	elseif s.tracking and s.activity ~= "failed" then
		attention, ask = board.attention(s)
	end
	if prefs.archived[s.id] then
		return "archived", attention, ask
	end
	if exited then
		return if settings.keep_exited then "exited" else nil, attention, ask
	end
	if s.activity == "waiting" then
		return "need", attention, nil
	elseif s.activity == "working" then
		return "working", attention, ask
	elseif s.activity == "failed" then
		return "failed", nil, nil
	elseif ask == "act" then
		return "act", attention, ask
	elseif ask then
		return "decide", attention, ask
	elseif s.hint and not s.hint.passive and not s.tracking and (not prefs.dismissed or prefs.dismissed[s.id] ~= s.hint.revision) then
		return "follow", nil, nil
	end
	if s.activity == "done" and prefs.seen[s.id] ~= s.since and (s.since_s == nil or now - s.since_s < settings.idle_after_s) then
		return "done", nil
	end
	return "idle", nil
end

local function before(a: Card, b: Card): boolean
	local ta = a.session.since_s or 0
	local tb = b.session.since_s or 0
	if ta ~= tb then
		return ta > tb
	end
	return a.session.id < b.session.id
end

function board.build(sessions: { Session }, prefs: Prefs, settings: Settings, now: number): Model
	local by: { [string]: { Card } } = {}
	local counts: { [string]: number } = {}
	for _, g in board.GROUPS do
		by[g.id] = {}
		counts[g.id] = 0
	end
	local remove: { string } = {}
	local total = 0
	for _, s in sessions do
		local id, attention, ask = board.group(s, prefs, settings, now)
		local exited = board.exited(s, now)
		-- When it exited: the clean exit's time, else the last heartbeat of a crashed process.
		local gone = s.ended or s.heartbeat
		local keep = settings.exited_keep_s
		-- Exited past the retention, or nothing left to resume.
		local expired = keep ~= nil and gone ~= nil and now - gone > keep
		if s.tracking and exited and (s.missing or expired) then
			table.insert(remove, s.id)
		elseif id then
			local card: Card = { session = s, group = id :: GroupId, exited = exited, attention = attention, ask = ask }
			table.insert(by[id], card)
			counts[id] += 1
			total += 1
		elseif not s.tracking and s.heartbeat and now - s.heartbeat > board.UNTRACKED_GONE_S then
			table.insert(remove, s.id)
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

-- Keep title as a plain-text fallback for windows without interactive cards.
function board.summary(m: { counts: { [string]: number } }, machine: string?): { text: string, tone: string?, title: string }
	local parts: { string } = {}
	local lines: { string } = {}
	if machine then
		table.insert(lines, i18n.t("widget.machine", { name = machine }))
	end
	for _, g in board.GROUPS do
		local n = m.counts[g.id] or 0
		local shown = g.id == "need" or g.id == "decide" or g.id == "act" or g.id == "working" or ((g.id == "failed" or g.id == "follow") and n > 0)
		if shown and n > 0 then
			table.insert(parts, i18n.t("widget.count", { count = n, group = i18n.t("groups." .. g.id .. ".legend") }))
		end
		if shown or (n > 0 and g.id ~= "archived") then
			table.insert(lines, i18n.t("widget.line", { count = n, group = i18n.t("groups." .. g.id .. ".title") }))
		end
	end
	return {
		text = table.concat(parts, " · "),
		tone = if m.counts.need > 0 or (m.counts.failed or 0) > 0 then "error" elseif m.counts.decide + m.counts.act > 0 then "warn" else nil,
		title = table.concat(lines, "\n"),
	}
end

local WIDGET_TONES = { failed = "error", need = "error", decide = "warn", act = "accent", working = "accent", done = "ok" }

local function hint_source_key(h: Hint): string
	return if h.semantic then (if h.historical then "model_earlier" else "model_source")
		else (if h.historical then "earlier" else "source")
end

function board.hint_source(h: Hint, now: number): string
	return i18n.t("follow." .. hint_source_key(h), { age = i18n.ago(board.epoch(h.at) :: number, now) })
end

board.PREVIEWS = 6
export type Preview = {
	group: string, title: string, age: string?, reason: string?, location: string?, id: string?, key: string?,
	hint_kind: string?, hint_source: string?,
}
export type WidgetData = { source: string?, counts: { [string]: number }, rows: { Preview } }

local function reason(c: Card): string?
	if c.group == "working" or c.group == "failed" then return nil end
	-- Neither an agent's last reply nor a raw/command column is a question.
	if c.group == "need" and c.session.kind == "agent" then return i18n.t("session.waiting_for_you") end
	if c.ask then
		for _, column in c.session.columns do
			if column.attention and column.text == c.attention and column.method ~= "prompt" then return nil end
		end
	end
	local text = agents.preview(c.attention)
	if not text then return nil end
	local plain = board.plain(text)
	return if plain ~= "" then plain else nil
end

-- The only session data sent to a Window. Keep group counts independent of
-- how many previews this Host or the combined card can fit.
function board.widget_data(m: Model, machine: string?, locations: { [number]: string }, files: { [number]: string },
	action: (Session, string) -> string?, now: number, hideFollow: boolean?): WidgetData
	local data: WidgetData = { source = agents.preview(machine), counts = {}, rows = {} }
	local reserved = (if m.counts.decide > 0 then 1 else 0) + (if m.counts.act > 0 then 1 else 0)
	for _, g in m.groups do
		if g.id == "archived" then continue end
		-- Older classic/2 clients cannot decode follow-up rows.
		local follow = g.id == "follow"
		if hideFollow and follow then continue end
		data.counts[g.id] = #g.cards
		if #g.cards == 0 or g.id == "idle" or g.id == "exited" then continue end
		if g.id == "decide" or g.id == "act" then reserved -= 1 end
		for i = 1, math.min(#g.cards, board.PREVIEWS - #data.rows - reserved) do
			local c = g.cards[i]
			local s = c.session
			local hint = if follow then s.hint else nil
			local since = if hint then board.epoch(hint.at) elseif g.id == "working" or g.id == "done" then s.since_s or s.heartbeat else nil
			local pane = s.pane
			local file = if not pane or not s.omp_id then nil elseif s.kind == "agent" then files[pane] else s.session_file
			local key = if file then action(s, file) else nil
			local row: Preview = {
				group = g.id, title = agents.preview(s.title) or g.title,
				age = if since then i18n.ago(since, now) else nil,
				hint_kind = if hint then hint.kind else nil,
				hint_source = if hint then hint_source_key(hint) else nil,
				reason = if hint then agents.preview(board.plain(hint.reason)) else reason(c),
				key = key, id = if key then s.omp_id else nil,
				location = if key and pane and file and files[pane] == file then agents.preview(locations[pane]) else nil,
			}
			table.insert(data.rows, row)
		end
	end
	return data
end

-- A combined card has one overflow button per Host. With one Host, show
-- every non-empty group and its overflow, even groups with no previews.
function board.widget_rows(rows: { WidgetCardRow }, data: WidgetData, limit: number, combined: boolean,
	generation: number?, epoch: string?)
	local index, left = 1, limit
	local reserved = (if data.counts.decide > 0 then 1 else 0) + (if data.counts.act > 0 then 1 else 0)
	local suffix = if epoch then ":" .. epoch else ""
	for _, g in board.GROUPS do
		local n = data.counts[g.id]
		if not n or n == 0 then continue end
		local start = index
		while data.rows[index] and data.rows[index].group == g.id do index += 1 end
		if g.id == "decide" or g.id == "act" then reserved -= 1 end
		local count = math.min(index - start, left, math.max(1, left - reserved))
		if combined and count == 0 then continue end
		local title = i18n.t("groups." .. g.id .. ".title")
		local heading: WidgetCardRow = {
			id = "group-" .. g.id .. suffix, heading = true,
			text = if g.id == "done" then i18n.t("widget.replies") else title, label = i18n.t("widget.total", { count = n }),
		}
		local hidden = n - count
		if hidden > 0 and not combined then
			if generation or epoch then
				if generation then heading.id = "group-" .. g.id .. ":" .. generation end
				heading.actions = { { id = "open", label = i18n.t("widget.more", { count = hidden }) } }
			else
				heading.label = i18n.t("widget.preview", { total = n, hidden = hidden })
			end
		end
		table.insert(rows, heading)
		for i = start, start + count - 1 do
			local item = data.rows[i]
			local label = if item.hint_kind then i18n.t("follow." .. item.hint_kind) else item.age or title
			local row: WidgetCardRow = { text = item.title, tone = WIDGET_TONES[g.id], label = label }
			if item.key then
				row.id = if epoch then epoch .. ":" .. i else item.id
				row.actions = { { id = item.key, label = i18n.t("widget.go") } }
			end
			table.insert(rows, row)
			if item.location then table.insert(rows, { id = "place-" .. #rows, text = item.location, tone = "muted" }) end
			if item.reason then
				table.insert(rows, {
					id = "reason-" .. #rows, text = item.reason, tone = "muted",
					label = if item.hint_source then i18n.t("follow." .. item.hint_source, { age = item.age }) else nil,
				})
			end
		end
		left -= count
	end
end

-- Older interactive Windows ask for an already rendered, single-Host card.
function board.widget_card(m: Model, machine: string?, locations: { [number]: string }, files: { [number]: string },
	action: (Session, string) -> string?, now: number, generation: number?): { WidgetCardRow }
	local data = board.widget_data(m, machine, locations, files, action, now)
	local rows: { WidgetCardRow } = {}
	if data.source then table.insert(rows, { text = data.source, tone = "muted" }) end
	board.widget_rows(rows, data, board.PREVIEWS, false, generation, nil)
	if m.total == m.counts.archived then table.insert(rows, { text = i18n.t("widget.empty"), tone = "muted" }) end
	return rows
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

-- Whether every pane the feed lists is known in `omp_of`: until then a card's id
-- (an omp session id, or `pane:N`) is not settled, so prefs must not be pruned.
function board.resolved(rows: { agents.Row }, omp_of: OmpOf): boolean
	for _, r in rows do
		if omp_of[r.pane] == nil then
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

-- An untracked session loses its state file on exit, but its conversation
-- can be resumed. Only preferences tied to the transient card expire here.
function board.prune(p: Prefs, known: { [string]: boolean }): boolean
	local changed = false
	for _, map in { p.archived :: { [string]: any }, p.seen :: { [string]: any } } do
		for id in map do
			if not known[id] then
				map[id] = nil
				changed = true
			end
		end
	end
	return changed
end

-- The activities of an agent whose turn ended.
local ENDED: { [string]: boolean } = { done = true, idle = true }

-- `sessions` plus a card for every live agent the rows list that has no
-- state file. A state file's session is matched to a row by its omp session id
-- (`omp_of`, from `tern inspect`), never by the pane it saved alone: after a
-- restart that pane id may belong to another program. A matched session takes
-- the row's pane (Go's target) and, with `from_tern` (the rows are a window's,
-- not the daemon fallback's), its activity from Tern too, so every card counts
-- as Tern's Agents panel does; the backend's question still shows. A pane not
-- in `omp_of` yet waits: its card's id would change once it is known.
function board.with_agents(sessions: { Session }, rows: { agents.Row }, omp_of: OmpOf, now: number, from_tern: boolean, windows: boolean?): { Session }
	local row_of: { [string]: agents.Row } = {}
	for _, r in rows do
		local id = omp_of[r.pane]
		if type(id) == "string" then
			row_of[id] = r
		end
	end
	local ids: { [string]: boolean } = {}
	local out: { Session } = {}
	for _, s in sessions do
		ids[s.id] = true
		local live = not board.exited(s, now)
		local r = if live then row_of[s.id] else nil
		local pane = if r then r.pane else s.pane
		if live and pane and omp_of[pane] ~= s.id then
			-- An in-memory backend never announces a file. The shell
			-- classification is settled, but neither a second card nor proof
			-- that the saved pane is still safe to focus.
			if not s.session_file and omp_of[pane] == false then ids["pane:" .. pane] = true end
			pane = nil
		end
		local activity = if r and from_tern then agents.activity(r) else nil
		-- Tern can report an ended turn as idle or done, but only the backend
		-- knows it failed. A new run or a blocking question still takes over.
		if s.activity == "failed" and activity and ENDED[activity] then
			activity = nil
		end
				if pane ~= s.pane or (activity and activity ~= s.activity) then
			local t = table.clone(s)
			t.pane = pane
			if r and activity and activity ~= s.activity then
				t.activity = activity
				-- Done and idle differ only in whether you looked: the turn still ended
				-- when the backend says, which Tern does not report.
				if not (ENDED[activity] and ENDED[s.activity] and s.since_s) then
					t.since = tostring(r.since)
					t.since_s = r.since
				end
				if activity ~= "waiting" then
					t.question = nil
				end
			end
			table.insert(out, t)
		else
			table.insert(out, s)
		end
	end
	for _, r in rows do
		local activity = agents.activity(r)
		local known = omp_of[r.pane]
		local omp: string? = if type(known) == "string" then known else nil
		if activity and known ~= nil then
			local id = omp or ("pane:" .. r.pane)
			if ids[id] then continue end
			local base = if r.cwd then string.match(r.cwd, if windows then "([^/\\]+)[/\\]*$" else "([^/]+)/*$") else nil
			local message = r.error or r.message
			table.insert(out, {
				id = id,
				kind = "agent",
				omp_id = omp,
				file_digest = r.file_digest,
				title = r.title or base or i18n.t("session.agent_title", { pane = tostring(r.pane) }),
				cwd = r.cwd or "",
				pane = r.pane,
				tracking = false,
				live = true,
				heartbeat = now,
				ended = nil,
				activity = activity,
				since = tostring(r.since),
				since_s = r.since,
				message = message,
				question = if activity == "waiting" then message else nil,
				turn = 0,
				preset = nil,
				preset_id = nil,
				columns = {},
				writer_state = "idle",
				writer_model = "",
				writer_resolved = nil,
				writer_error = nil,
				writer_retry_at = nil,
				resume_argv = {},
				resume_cwd = r.cwd or "",
				session_file = nil,
				missing = false,
			})
		end
	end
	return out
end

-- "~/coding/x" for a path under `home`.
function board.short_path(path: string, home: string?): string
	if home and home ~= "" and string.sub(path, 1, #home) == home then
		local separator = string.sub(path, #home + 1, #home + 1)
		if separator == "" or separator == "/" or (separator == "\\" and string.sub(home, 1, 1) ~= "/") then
			return "~" .. string.sub(path, #home + 1)
		end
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
