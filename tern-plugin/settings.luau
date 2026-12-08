--!strict
-- The settings page: Tern's own Preferences look (a `prefs` node) over the
-- board config. Text rows are edited with the keyboard through `editing`
-- (draft and caret), as the prefs kind expects; everything else answers
-- clicks. Changes go through config.apply.

local board = require("./board")
local config = require("./config")
local release = require("./release")

local ui = tern.ui

local settings = {}

export type Editing = { row: string, option: string?, draft: string?, cursor: number? }
export type State = { page: string, focus: string?, editing: Editing?, query: string }
export type Models = { roles: { { id: string, model: string } }, models: { string } }

-- What the host does after an event: apply a row change, leave the page, or ask first.
export type Outcome = { kind: "apply", row: string, value: any } | { kind: "close" } | { kind: "none" }

function settings.new(): State
	return { page = "general", focus = nil, editing = nil, query = "" }
end

local TEXT_ROWS: { [string]: boolean } = { modelCustom = true, fallbackCustom = true, presetName = true }
-- A text row that edits another row's value.
local TEXT_TARGET: { [string]: string } = { modelCustom = "model", fallbackCustom = "fallback" }

local function is_text_row(row: string): boolean
	return TEXT_ROWS[row] == true or string.match(row, "^c:%d+:(%a+)$") == "label"
		or string.match(row, "^c:%d+:(%a+)$") == "command"
		or string.match(row, "^c:%d+:(%a+)$") == "prompt"
end

-- The current text of a text row.
function settings.current(cfg: config.Config, row: string): string
	if row == "modelCustom" then
		return cfg.writerModel
	elseif row == "fallbackCustom" then
		return cfg.writerFallbackModel
	elseif row == "presetName" then
		local p = config.active(cfg)
		return if p then p.name else ""
	end
	local i, field = string.match(row, "^c:(%d+):(%a+)$")
	local p = config.active(cfg)
	local col = if p and i then p.columns[tonumber(i) :: number] else nil
	if col and field then
		local v = (col :: any)[field]
		return if type(v) == "string" then v else ""
	end
	return ""
end

local function choice(value: string, options: { any }, style: string?): { [string]: any }
	return { k = "choice", value = value, options = options, style = style or "menu" }
end

local function model_options(current: string, models: Models): { any }
	local opts: { any } = {}
	local seen: { [string]: boolean } = {}
	for _, r in models.roles do
		table.insert(opts, { value = r.id, label = r.id, detail = r.model })
		seen[r.id] = true
	end
	for _, m in models.models do
		if not seen[m] then
			table.insert(opts, { value = m, label = m })
			seen[m] = true
		end
	end
	if current ~= "" and not seen[current] then
		table.insert(opts, 1, { value = current, label = current, detail = "current" })
	end
	return opts
end

local function general(cfg: config.Config, models: Models): { any }
	return {
		{
			id = "tracking",
			title = "Tracking",
			page = "general",
			rows = ({
				{
					id = "autoTrack",
					label = "Track every session",
					hint = "New omp sessions are tracked without /board on, except in-memory ones (omp --no-session: no session file to resume). /board off still opts one out.",
					changed = cfg.autoTrack,
					defaultLabel = "Off",
					control = { k = "switch", on = cfg.autoTrack },
				},
				{
					id = "keepExited",
					label = "Keep exited sessions",
					hint = "Tracked sessions stay in the Exited group after omp exits, with Resume. Off deletes them.",
					changed = not cfg.keepExited,
					defaultLabel = "On",
					control = { k = "switch", on = cfg.keepExited },
				},
				{
					id = "exitedDays",
					label = "Delete exited sessions after",
					hint = "An exited tracked session older than this loses its card and tracking data; the omp session stays and can still be resumed. 0 keeps them.",
					changed = cfg.exitedRetentionDays ~= 7,
					defaultLabel = "7 days",
					control = { k = "number", value = cfg.exitedRetentionDays, min = 0, max = 365, step = 1, unit = "days" },
				},
				{
					id = "idle",
					label = "Done turns idle after",
					hint = "A finished run you have not looked at stays in Done this long. Go marks it seen at once.",
					changed = cfg.idleAfterMinutes ~= 30,
					defaultLabel = "30 min",
					control = { k = "number", value = cfg.idleAfterMinutes, min = 5, max = 240, step = 5, unit = "min" },
				},
			} :: { any }),
		},
		{
			id = "writer",
			title = "Writer model",
			page = "general",
			rows = ({
				{
					id = "model",
					label = "Model",
					hint = "Writes the prompt columns of every tracked session that has no model of its own (/board model).",
					changed = cfg.writerModel ~= "@smol",
					defaultLabel = "@smol",
					control = choice(cfg.writerModel, model_options(cfg.writerModel, models)),
				},
				{
					id = "modelCustom",
					label = "Selector",
					hint = "Any omp model selector or role, with an optional thinking level: @smol:high, provider/model.",
					control = { k = "text", value = cfg.writerModel, mono = true },
				},
				{
					id = "fallback",
					label = "Fallback model",
					hint = "omp moves the writer to this model when the writer model fails a request (an exhausted quota, an outage), and back once it recovers.",
					changed = cfg.writerFallbackModel ~= "",
					defaultLabel = "None",
					control = choice(if cfg.writerFallbackModel == "" then "none" else cfg.writerFallbackModel, (function()
						local opts = model_options(cfg.writerFallbackModel, models)
						table.insert(opts, 1, { value = "none", label = "None", detail = "Fail and retry later" })
						return opts
					end)()),
				},
				{
					id = "fallbackCustom",
					label = "Fallback selector",
					hint = "Any omp model selector or role for the fallback; empty for none.",
					control = { k = "text", value = cfg.writerFallbackModel, mono = true },
				},
				{
					id = "historyK",
					label = "History limit",
					hint = "The writer keeps this much of its own conversation before omp compacts it; every update sends it again. 0 leaves omp's default, close to the model's whole window.",
					changed = cfg.writerHistoryTokens ~= config.HISTORY_TOKENS,
					defaultLabel = "64K tokens",
					control = { k = "number", value = cfg.writerHistoryTokens // 1000, min = 0, max = 1000, step = 8, unit = "K tokens" },
				},
			} :: { any }),
		},
		{
			id = "retry",
			title = "Writer retries",
			page = "general",
			rows = ({
				{
					id = "retries",
					label = "Automatic retries",
					hint = "A failed update is tried again this many times by itself; 0 waits for the session's next run. A success starts the count over.",
					changed = cfg.writerRetries ~= 4,
					defaultLabel = "4",
					control = { k = "number", value = cfg.writerRetries, min = 0, max = 20, step = 1, unit = "times" },
				},
				{
					id = "retryMinutes",
					label = "First retry after",
					hint = "When the provider names a time (an exhausted quota), the writer waits for that instead.",
					changed = cfg.writerRetryMinutes ~= 5,
					defaultLabel = "5 min",
					control = { k = "number", value = cfg.writerRetryMinutes, min = 1, max = 240, step = 1, unit = "min" },
				},
				{
					id = "retryExp",
					label = "Exponential backoff",
					hint = "Doubles the wait for each further retry, up to an hour. Off waits the same each time.",
					changed = not cfg.writerRetryExponential,
					defaultLabel = "On",
					control = { k = "switch", on = cfg.writerRetryExponential },
				},
			} :: { any }),
		},
	}
end

local function column_rows(cfg: config.Config, i: number, col: config.Column, n: number): { any }
	local prefix = "c:" .. i .. ":"
	local icons: { any } = {}
	for _, name in config.ICONS do
		table.insert(icons, { value = name, label = name })
	end
	local rows: { any } = {
		{ id = prefix .. "label", label = "Label", control = { k = "text", value = col.label } },
		{ id = prefix .. "icon", label = "Icon", control = choice(col.icon, icons) },
		{
			id = prefix .. "source",
			label = "Reads",
			hint = "Which part of the session the column works from.",
			control = choice(col.source, config.SOURCES),
		},
		{ id = prefix .. "method", label = "Extract with", control = choice(col.method, config.METHODS, "segmented") },
	}
	if col.method == "command" then
		local opts = {}
		for _, t in cfg.commands do
			table.insert(opts, { value = t.id, label = t.label, detail = t.command })
		end
		table.insert(rows, {
			id = prefix .. "command",
			label = "Command",
			hint = "Runs with sh -c in the session's folder; the source arrives on stdin.",
			control = { k = "text", value = col.command, mono = true, placeholder = "git diff --stat" },
		})
		table.insert(rows, { id = prefix .. "commandTemplate", label = "Use a preset command", control = choice("", opts) })
	elseif col.method == "prompt" then
		local opts = {}
		for _, t in cfg.prompts do
			table.insert(opts, { value = t.id, label = t.label, detail = t.prompt })
		end
		table.insert(rows, {
			id = prefix .. "prompt",
			label = "Prompt",
			hint = "What the writer model puts in this column.",
			control = { k = "text", value = col.prompt, placeholder = "What should this column say?" },
		})
		table.insert(rows, { id = prefix .. "promptTemplate", label = "Use a preset prompt", control = choice("", opts) })
	end
	table.insert(rows, {
		id = prefix .. "height",
		label = "Height",
		hint = "Lines shown before the column scrolls, so every card keeps its size.",
		control = { k = "number", value = col.height, min = 1, max = 20, unit = "lines" },
	})
	if col.method ~= "prompt" then
		table.insert(rows, {
			id = prefix .. "limit",
			label = "Keep",
			hint = "Most recent items (or transcript lines) the source keeps.",
			control = { k = "number", value = col.limit, min = 1, max = 200, step = if col.limit >= 20 then 10 else 1, unit = "items" },
		})
	end
	table.insert(rows, {
		id = prefix .. "attention",
		label = "Marks what waits on you",
		hint = "After a turn ends, what this column names for you moves the session to Decide (a choice, answer or approval) or To do (a step only you can take); a prompt column's writer tells which, any other column counts as Decide. Need you stays Tern's: a dialog waits on you.",
		control = { k = "switch", on = col.attention },
	})
	if i > 1 then
		table.insert(rows, { id = prefix .. "up", label = "Move up", control = { k = "action", act = "row", label = "Move up" } })
	end
	if i < n then
		table.insert(rows, { id = prefix .. "down", label = "Move down", control = { k = "action", act = "row", label = "Move down" } })
	end
	table.insert(rows, { id = prefix .. "remove", label = "Remove column", control = { k = "action", act = "row", label = "Remove" } })
	return rows
end

local function columns(cfg: config.Config): { any }
	local preset = config.active(cfg)
	local presets = {}
	for _, p in cfg.presets do
		table.insert(presets, { value = p.id, label = p.name, detail = #p.columns .. " columns" })
	end
	local preset_rows: { any } = {
		{
			id = "preset",
			label = "Active preset",
			hint = "Tracked sessions switch to it at their next heartbeat (30 s) or run.",
			control = choice(cfg.activePreset, presets),
		},
		{ id = "presetName", label = "Name", control = { k = "text", value = if preset then preset.name else "" } },
		{ id = "presetNew", label = "New preset", hint = "A copy of this one, made active.", control = { k = "action", act = "row", label = "Duplicate" } },
	}
	if #cfg.presets > 1 then
		table.insert(preset_rows, {
			id = "presetDelete",
			label = "Delete preset",
			control = { k = "action", act = "row", label = "Delete" },
		})
	end
	local sections: { any } = { { id = "preset", title = "Preset", page = "columns", rows = preset_rows } }
	if preset then
		for i, col in preset.columns do
			table.insert(sections, {
				id = "col-" .. i,
				title = string.format("%d · %s", i, col.label),
				page = "columns",
				rows = column_rows(cfg, i, col, #preset.columns),
			})
		end
	end
	table.insert(sections, {
		id = "add",
		page = "columns",
		rows = { { id = "colAdd", label = "Add a column", control = { k = "action", act = "row", label = "Add" } } },
	})
	return sections
end

local function updates(info: release.Info, now: number): { any }
	local intervals: { any } = {}
	for _, i in release.INTERVALS do
		table.insert(intervals, { value = i.id, label = i.label })
	end
	local rows: { any } = {
		{
			id = "u:check",
			label = "Session Board " .. release.installed(info),
			hint = release.status(info, now),
			control = { k = "action", act = "row", label = "Check now" },
		},
	}
	local p = info.pending
	if p and not info.checkout and not info.installing then
		table.insert(rows, {
			id = "u:install",
			label = "Install " .. p.label,
			hint = "Replaces this copy and reloads the board. Running omp sessions keep the old extension until you run /restart in them.",
			control = { k = "action", act = "row", label = "Install" },
		})
	end
	for _, r in {
		{
			id = "u:every",
			label = "Check for updates",
			hint = "How often the board asks GitHub for a newer version.",
			changed = info.prefs.every ~= release.DEFAULT_INTERVAL,
			defaultLabel = release.interval(release.DEFAULT_INTERVAL).label,
			control = choice(info.prefs.every, intervals),
		},
		{
			id = "u:channel",
			label = "Update to",
			hint = "Releases: only published versions. Latest commit: whatever is newest on main, released or not.",
			changed = info.prefs.channel ~= "release",
			defaultLabel = "Releases",
			control = choice(info.prefs.channel, release.CHANNELS, "segmented"),
		},
		{
			id = "u:auto",
			label = "Install updates automatically",
			hint = "Off: the board's head offers each update and installs it when you click. A copy linked from a git checkout is never replaced.",
			changed = info.prefs.auto,
			defaultLabel = "Off",
			control = { k = "switch", on = info.prefs.auto },
		},
	} :: { any } do
		table.insert(rows, r)
	end
	return {
		{ id = "updates", title = "Updates", page = "updates", rows = rows },
		{
			id = "omp",
			title = "omp extension",
			page = "updates",
			rows = {
				{
					id = "u:link",
					label = "omp loads the extension",
					hint = release.omp_status(info.omp),
					control = if info.omp.state == "ours" or info.omp.state == "missing" or info.omp.state == "unknown"
						then { k = "keys", keys = {} }
						else { k = "action", act = "row", label = "Link" },
				},
			},
		},
	}
end

local function about(dir: string): { any }
	return {
		{
			id = "about",
			title = "Session Board",
			page = "about",
			rows = {
				{ id = "version", label = "Version", hint = "v" .. board.VERSION, control = { k = "keys", keys = {} } },
				{ id = "data", label = "Board folder", hint = dir, control = { k = "keys", keys = {} } },
				{
					id = "how",
					label = "Tracking a session",
					hint = "Run /board in an omp session, press Track on its card, or turn on Track every session.",
					control = { k = "keys", keys = {} },
				},
			},
		},
	}
end

local LEADS: { [string]: string } = {
	general = "How sessions get on the board and which model summarises them.",
	columns = "The columns a tracked session's card shows: where each reads from and how it is extracted.",
	about = "The board reads the state files the omp extension writes.",
	updates = "New versions of the board and of the omp extension it ships.",
}

function settings.view(cfg: config.Config?, models: Models, st: State, dir: string, upd: release.Info, now: number): Node
	local sections: { any }
	if st.page == "updates" and st.query == "" then
		-- Updates do not need the board config.
		sections = updates(upd, now)
	elseif cfg == nil then
		sections = {
			{
				id = "none",
				title = "No config yet",
				page = st.page,
				rows = {
					{
						id = "wait",
						label = "Start an omp session",
						hint = "The omp extension writes the board config when it first runs.",
						control = { k = "keys", keys = {} },
					},
				},
			},
		}
	elseif st.query ~= "" then
		-- Search spans every page: the prefs kind groups the hits by each section's page.
		local q = string.lower(st.query)
		sections = {}
		local all = table.clone(general(cfg, models))
		for _, s in columns(cfg) do
			table.insert(all, s)
		end
		for _, s in about(dir) do
			table.insert(all, s)
		end
		for _, s in updates(upd, now) do
			table.insert(all, s)
		end
		for _, s in all do
			local rows = {}
			for _, r in s.rows do
				local hay = string.lower((r.label or "") .. " " .. (r.hint or "") .. " " .. (s.title or ""))
				if string.find(hay, q, 1, true) then
					table.insert(rows, r)
				end
			end
			if #rows > 0 then
				table.insert(sections, { id = s.id, title = s.title, page = s.page, rows = rows })
			end
		end
	elseif st.page == "columns" then
		sections = columns(cfg)
	elseif st.page == "about" then
		sections = about(dir)
	else
		sections = general(cfg, models)
	end
	local editing: any = st.editing
	if editing and editing.draft ~= nil then
		-- The prefs caret is a UTF-16 offset; drafts here hold BMP text, one unit per code point.
		editing = { row = editing.row, draft = editing.draft, cursor = editing.cursor }
	end
	return ui.node("prefs", {
		key = "prefs",
		title = "Session Board",
		pages = {
			{ id = "general", label = "General", icon = "sliders", group = "Board" },
			{ id = "columns", label = "Columns", icon = "columns", group = "Board" },
			{ id = "about", label = "About", icon = "info", group = "Board" },
			{ id = "updates", label = "Updates", icon = "download", group = "Board" },
		},
		page = st.page,
		lead = LEADS[st.page],
		focus = st.focus,
		query = st.query,
		cursor = if st.query ~= "" and editing == nil then utf8.len(st.query) or #st.query else nil,
		editing = editing,
		sections = sections,
	})
end

-- ---- events ----

function settings.event(st: State, cfg: config.Config?, ev: any): Outcome
	if ev.ev == "action" and ev.act == "page" and type(ev.value) == "string" then
		st.query = ""
		st.page = ev.value
		st.editing = nil
		st.focus = nil
	elseif ev.ev == "action" and ev.act == "close" then
		if ev.value ~= nil then
			st.editing = nil
		else
			return { kind = "close" }
		end
	elseif ev.ev == "action" and ev.act == "row" and type(ev.value) == "string" then
		st.editing = nil
		return { kind = "apply", row = ev.value, value = true }
	elseif ev.ev == "change" and type(ev.item) == "string" then
		st.editing = nil
		st.focus = ev.item
		return { kind = "apply", row = ev.item, value = ev.value }
	elseif ev.ev == "activate" and type(ev.item) == "string" and cfg then
		st.focus = ev.item
		if is_text_row(ev.item) then
			local text = settings.current(cfg, ev.item)
			st.editing = { row = ev.item, draft = text, cursor = utf8.len(text) or #text }
		else
			st.editing = { row = ev.item }
		end
	elseif ev.ev == "select" and type(ev.item) == "string" then
		st.focus = string.match(ev.item, "^([^=]+)") or ev.item
	end
	return { kind = "none" }
end

local function split(s: string, at: number): (string, string)
	local byte = utf8.offset(s, at + 1) or (#s + 1)
	return string.sub(s, 1, byte - 1), string.sub(s, byte)
end

local function printable(key: any): string?
	if key.ctrl or key.meta then
		return nil
	elseif key.name == "space" then
		return " "
	elseif key.name == "paste" or key.text then
		return key.text
	end
	return nil
end

-- A key: edits the text row being edited (Enter applies it), else types into the search.
function settings.key(st: State, key: any): Outcome
	local e = st.editing
	if not e or e.draft == nil then
		local q = st.query
		if key.name == "escape" then
			if q ~= "" then
				st.query = ""
				return { kind = "none" }
			end
			return { kind = "close" }
		elseif key.name == "backspace" and q ~= "" then
			st.query = split(q, (utf8.len(q) or #q) - 1)
		else
			local t = printable(key)
			if t and t ~= "\n" then
				st.query = q .. t
			end
		end
		return { kind = "none" }
	end
	local draft: string = e.draft
	local cursor: number = math.clamp(e.cursor or 0, 0, utf8.len(draft) or #draft)
	local before, after = split(draft, cursor)
	if key.name == "escape" then
		st.editing = nil
		return { kind = "none" }
	elseif key.name == "enter" and not key.shift then
		st.editing = nil
		local value = string.gsub(draft, "^%s+", "")
		value = string.gsub(value, "%s+$", "")
		local row = TEXT_TARGET[e.row] or e.row
		return { kind = "apply", row = row, value = value }
	elseif key.name == "enter" then
		draft, cursor = before .. "\n" .. after, cursor + 1
	elseif key.name == "backspace" and cursor > 0 then
		local head = split(before, cursor - 1)
		draft, cursor = head .. after, cursor - 1
	elseif key.name == "delete" then
		local _, tail = split(after, 1)
		draft = before .. tail
	elseif key.name == "left" then
		cursor = math.max(0, cursor - 1)
	elseif key.name == "right" then
		cursor = math.min(utf8.len(draft) or #draft, cursor + 1)
	elseif key.name == "home" then
		cursor = 0
	elseif key.name == "end" then
		cursor = utf8.len(draft) or #draft
	else
		local t = printable(key)
		if t then
			draft, cursor = before .. t .. after, cursor + (utf8.len(t) or #t)
		end
	end
	e.draft = draft
	e.cursor = cursor
	return { kind = "none" }
end

return settings
