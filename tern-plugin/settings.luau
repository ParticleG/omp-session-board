--!strict
-- The settings page: Tern's own Preferences look (a `prefs` node) over the
-- board config. Text rows are edited with the keyboard through `editing`
-- (draft and caret), as the prefs kind expects; everything else answers
-- clicks. Changes go through config.apply.

local board = require("./board")
local config = require("./config")
local i18n = require("./i18n")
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
		return if p then config.preset_name(p.id, p.name) else ""
	end
	local i, field = string.match(row, "^c:(%d+):(%a+)$")
	local p = config.active(cfg)
	local col = if p and i then p.columns[tonumber(i) :: number] else nil
	if col and field == "label" then
		return config.column_name(col.id, col.label)
	elseif col and field then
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
		table.insert(opts, 1, { value = current, label = current, detail = i18n.t("settings.models.current") })
	end
	return opts
end

local function general(cfg: config.Config, models: Models): { any }
	return {
		{
			id = "tracking",
			title = i18n.t("settings.tracking.title"),
			page = "general",
			rows = ({
				{
					id = "autoTrack",
					label = i18n.t("settings.tracking.auto.label"),
					hint = i18n.t("settings.tracking.auto.hint"),
					changed = cfg.autoTrack,
					defaultLabel = i18n.t("settings.default.off"),
					control = { k = "switch", on = cfg.autoTrack },
				},
				{
					id = "keepExited",
					label = i18n.t("settings.tracking.keep_exited.label"),
					hint = i18n.t("settings.tracking.keep_exited.hint"),
					changed = not cfg.keepExited,
					defaultLabel = i18n.t("settings.default.on"),
					control = { k = "switch", on = cfg.keepExited },
				},
				{
					id = "exitedDays",
					label = i18n.t("settings.tracking.retention.label"),
					hint = i18n.t("settings.tracking.retention.hint"),
					changed = cfg.exitedRetentionDays ~= 7,
					defaultLabel = i18n.t("settings.duration.days", { count = 7 }),
					control = {
						k = "number",
						value = cfg.exitedRetentionDays,
						min = 0,
						max = 365,
						step = 1,
						unit = i18n.t("settings.units.days", { count = cfg.exitedRetentionDays }),
					},
				},
				{
					id = "idle",
					label = i18n.t("settings.tracking.idle.label"),
					hint = i18n.t("settings.tracking.idle.hint"),
					changed = cfg.idleAfterMinutes ~= 30,
					defaultLabel = i18n.t("settings.duration.minutes", { count = 30 }),
					control = { k = "number", value = cfg.idleAfterMinutes, min = 5, max = 240, step = 5, unit = i18n.t("settings.units.minutes") },
				},
			} :: { any }),
		},
		{
			id = "writer",
			title = i18n.t("settings.writer.title"),
			page = "general",
			rows = ({
				{
					id = "model",
					label = i18n.t("settings.writer.model.label"),
					hint = i18n.t("settings.writer.model.hint"),
					changed = cfg.writerModel ~= "@smol",
					defaultLabel = "@smol",
					control = choice(cfg.writerModel, model_options(cfg.writerModel, models)),
				},
				{
					id = "modelCustom",
					label = i18n.t("settings.writer.selector.label"),
					hint = i18n.t("settings.writer.selector.hint"),
					control = { k = "text", value = cfg.writerModel, mono = true },
				},
				{
					id = "fallback",
					label = i18n.t("settings.writer.fallback.label"),
					hint = i18n.t("settings.writer.fallback.hint"),
					changed = cfg.writerFallbackModel ~= "",
					defaultLabel = i18n.t("settings.default.none"),
					control = choice(if cfg.writerFallbackModel == "" then "none" else cfg.writerFallbackModel, (function()
						local opts = model_options(cfg.writerFallbackModel, models)
						table.insert(opts, 1, { value = "none", label = i18n.t("settings.default.none"), detail = i18n.t("settings.writer.no_fallback_detail") })
						return opts
					end)()),
				},
				{
					id = "fallbackCustom",
					label = i18n.t("settings.writer.fallback_selector.label"),
					hint = i18n.t("settings.writer.fallback_selector.hint"),
					control = { k = "text", value = cfg.writerFallbackModel, mono = true },
				},
				{
					id = "historyK",
					label = i18n.t("settings.writer.history.label"),
					hint = i18n.t("settings.writer.history.hint"),
					changed = cfg.writerHistoryTokens ~= config.HISTORY_TOKENS,
					defaultLabel = i18n.t("settings.default.history"),
					control = { k = "number", value = cfg.writerHistoryTokens // 1000, min = 0, max = 1000, step = 8, unit = i18n.t("settings.units.tokens") },
				},
			} :: { any }),
		},
		{
			id = "retry",
			title = i18n.t("settings.retry.title"),
			page = "general",
			rows = ({
				{
					id = "retries",
					label = i18n.t("settings.retry.count.label"),
					hint = i18n.t("settings.retry.count.hint"),
					changed = cfg.writerRetries ~= 4,
					defaultLabel = i18n.number(4),
					control = {
						k = "number",
						value = cfg.writerRetries,
						min = 0,
						max = 20,
						step = 1,
						unit = i18n.t("settings.units.times", { count = cfg.writerRetries }),
					},
				},
				{
					id = "retryMinutes",
					label = i18n.t("settings.retry.delay.label"),
					hint = i18n.t("settings.retry.delay.hint"),
					changed = cfg.writerRetryMinutes ~= 5,
					defaultLabel = i18n.t("settings.duration.minutes", { count = 5 }),
					control = { k = "number", value = cfg.writerRetryMinutes, min = 1, max = 240, step = 1, unit = i18n.t("settings.units.minutes") },
				},
				{
					id = "retryExp",
					label = i18n.t("settings.retry.backoff.label"),
					hint = i18n.t("settings.retry.backoff.hint"),
					changed = not cfg.writerRetryExponential,
					defaultLabel = i18n.t("settings.default.on"),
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
		table.insert(icons, { value = name, label = i18n.t("settings.icons." .. name) })
	end
	local rows: { any } = {
		{ id = prefix .. "label", label = i18n.t("settings.column.label"), control = { k = "text", value = config.column_name(col.id, col.label) } },
		{ id = prefix .. "icon", label = i18n.t("settings.column.icon"), control = choice(col.icon, icons) },
		{
			id = prefix .. "source",
			label = i18n.t("settings.column.source.label"),
			hint = i18n.t("settings.column.source.hint"),
			control = choice(col.source, config.sources()),
		},
		{ id = prefix .. "method", label = i18n.t("settings.column.method"), control = choice(col.method, config.methods(), "segmented") },
	}
	if col.method == "command" then
		local opts = {}
		for _, t in cfg.commands do
			table.insert(opts, { value = t.id, label = config.template_name("commands", t.id, t.label), detail = t.command })
		end
		table.insert(rows, {
			id = prefix .. "command",
			label = i18n.t("settings.column.command.label"),
			hint = i18n.t("settings.column.command.hint"),
			control = { k = "text", value = col.command, mono = true, placeholder = "git diff --stat" },
		})
		table.insert(rows, { id = prefix .. "commandTemplate", label = i18n.t("settings.column.command_template"), control = choice("", opts) })
	elseif col.method == "prompt" then
		local opts = {}
		for _, t in cfg.prompts do
			table.insert(opts, { value = t.id, label = config.template_name("prompts", t.id, t.label), detail = t.prompt })
		end
		table.insert(rows, {
			id = prefix .. "prompt",
			label = i18n.t("settings.column.prompt.label"),
			hint = i18n.t("settings.column.prompt.hint"),
			control = { k = "text", value = col.prompt, placeholder = i18n.t("settings.column.prompt.placeholder") },
		})
		table.insert(rows, { id = prefix .. "promptTemplate", label = i18n.t("settings.column.prompt_template"), control = choice("", opts) })
	end
	table.insert(rows, {
		id = prefix .. "height",
		label = i18n.t("settings.column.height.label"),
		hint = i18n.t("settings.column.height.hint"),
		control = { k = "number", value = col.height, min = 1, max = 20, unit = i18n.t("settings.units.lines", { count = col.height }) },
	})
	if col.method ~= "prompt" then
		table.insert(rows, {
			id = prefix .. "limit",
			label = i18n.t("settings.column.limit.label"),
			hint = i18n.t("settings.column.limit.hint"),
			control = {
				k = "number",
				value = col.limit,
				min = 1,
				max = 200,
				step = if col.limit >= 20 then 10 else 1,
				unit = i18n.t("settings.units.items", { count = col.limit }),
			},
		})
	end
	table.insert(rows, {
		id = prefix .. "attention",
		label = i18n.t("settings.column.attention.label"),
		hint = i18n.t("settings.column.attention.hint"),
		control = { k = "switch", on = col.attention },
	})
	if i > 1 then
		local label = i18n.t("settings.column.move_up")
		table.insert(rows, {
			id = prefix .. "up",
			label = label,
			control = { k = "action", act = "row", label = label },
		})
	end
	if i < n then
		local label = i18n.t("settings.column.move_down")
		table.insert(rows, {
			id = prefix .. "down",
			label = label,
			control = { k = "action", act = "row", label = label },
		})
	end
	table.insert(rows, {
		id = prefix .. "remove",
		label = i18n.t("settings.column.remove"),
		control = { k = "action", act = "row", label = i18n.t("settings.actions.remove") },
	})
	return rows
end

local function columns(cfg: config.Config): { any }
	local preset = config.active(cfg)
	local presets = {}
	for _, p in cfg.presets do
		table.insert(presets, {
			value = p.id,
			label = config.preset_name(p.id, p.name),
			detail = i18n.t("settings.preset.column_count", { count = #p.columns }),
		})
	end
	local preset_rows: { any } = {
		{
			id = "preset",
			label = i18n.t("settings.preset.active.label"),
			hint = i18n.t("settings.preset.active.hint"),
			control = choice(cfg.activePreset, presets),
		},
		{
			id = "presetName",
			label = i18n.t("settings.preset.name"),
			control = { k = "text", value = if preset then config.preset_name(preset.id, preset.name) else "" },
		},
		{
			id = "presetNew",
			label = i18n.t("settings.preset.new.label"),
			hint = i18n.t("settings.preset.new.hint"),
			control = { k = "action", act = "row", label = i18n.t("settings.actions.duplicate") },
		},
	}
	if #cfg.presets > 1 then
		table.insert(preset_rows, {
			id = "presetDelete",
			label = i18n.t("settings.preset.delete"),
			control = { k = "action", act = "row", label = i18n.t("settings.actions.delete") },
		})
	end
	local sections: { any } = { { id = "preset", title = i18n.t("settings.preset.title"), page = "columns", rows = preset_rows } }
	if preset then
		for i, col in preset.columns do
			table.insert(sections, {
				id = "col-" .. i,
				title = i18n.t("settings.column.title", { index = i, name = config.column_name(col.id, col.label) }),
				page = "columns",
				rows = column_rows(cfg, i, col, #preset.columns),
			})
		end
	end
	table.insert(sections, {
		id = "add",
		page = "columns",
		rows = { { id = "colAdd", label = i18n.t("settings.column.add"), control = { k = "action", act = "row", label = i18n.t("settings.actions.add") } } },
	})
	return sections
end

local function updates(info: release.Info, now: number): { any }
	local intervals: { any } = {}
	for _, i in release.intervals() do
		table.insert(intervals, { value = i.id, label = i.label })
	end
	local rows: { any } = {
		{
			id = "u:check",
			label = i18n.t("settings.updates.installed", { version = release.installed(info) }),
			hint = release.status(info, now),
			control = { k = "action", act = "row", label = i18n.t("settings.actions.check_now") },
		},
	}
	local p = info.pending
	if p and not info.checkout and not info.installing then
		table.insert(rows, {
			id = "u:install",
			label = i18n.t("settings.updates.install.label", { version = p.label }),
			hint = i18n.t("settings.updates.install.hint"),
			control = { k = "action", act = "row", label = i18n.t("settings.actions.install") },
		})
	end
	for _, r in {
		{
			id = "u:every",
			label = i18n.t("settings.updates.every.label"),
			hint = i18n.t("settings.updates.every.hint"),
			changed = info.prefs.every ~= release.DEFAULT_INTERVAL,
			defaultLabel = release.interval(release.DEFAULT_INTERVAL).label,
			control = choice(info.prefs.every, intervals),
		},
		{
			id = "u:channel",
			label = i18n.t("settings.updates.channel.label"),
			hint = i18n.t("settings.updates.channel.hint"),
			changed = info.prefs.channel ~= "release",
			defaultLabel = i18n.t("settings.updates.releases"),
			control = choice(info.prefs.channel, release.channels(), "segmented"),
		},
		{
			id = "u:auto",
			label = i18n.t("settings.updates.auto.label"),
			hint = i18n.t("settings.updates.auto.hint"),
			changed = info.prefs.auto,
			defaultLabel = i18n.t("settings.default.off"),
			control = { k = "switch", on = info.prefs.auto },
		},
	} :: { any } do
		table.insert(rows, r)
	end
	return {
		{ id = "updates", title = i18n.t("settings.nav.updates"), page = "updates", rows = rows },
		{
			id = "omp",
			title = i18n.t("settings.updates.extension"),
			page = "updates",
			rows = {
				{
					id = "u:link",
					label = i18n.t("settings.updates.link"),
					hint = release.omp_status(info.omp),
					control = if info.omp.state == "ours" or info.omp.state == "missing" or info.omp.state == "unknown"
						then { k = "keys", keys = {} }
						else { k = "action", act = "row", label = i18n.t("settings.actions.link") },
				},
			},
		},
	}
end

local function about(dir: string): { any }
	return {
		{
			id = "about",
			title = i18n.t("settings.title"),
			page = "about",
			rows = {
				{ id = "version", label = i18n.t("settings.about.version"), hint = "v" .. board.VERSION, control = { k = "keys", keys = {} } },
				{ id = "data", label = i18n.t("settings.about.folder"), hint = dir, control = { k = "keys", keys = {} } },
				{
					id = "how",
					label = i18n.t("settings.about.tracking.label"),
					hint = i18n.t("settings.about.tracking.hint"),
					control = { k = "keys", keys = {} },
				},
			},
		},
	}
end

local LEADS: { [string]: string } = {
	general = "settings.lead.general",
	columns = "settings.lead.columns",
	about = "settings.lead.about",
	updates = "settings.lead.updates",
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
				title = i18n.t("settings.empty.title"),
				page = st.page,
				rows = {
					{
						id = "wait",
						label = i18n.t("settings.empty.start.label"),
						hint = i18n.t("settings.empty.start.hint"),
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
	local group = i18n.t("settings.nav.group")
	return ui.node("prefs", {
		key = "prefs",
		title = i18n.t("settings.title"),
		pages = {
			{ id = "general", label = i18n.t("settings.nav.general"), icon = "sliders", group = group },
			{ id = "columns", label = i18n.t("settings.nav.columns"), icon = "columns", group = group },
			{ id = "about", label = i18n.t("settings.nav.about"), icon = "info", group = group },
			{ id = "updates", label = i18n.t("settings.nav.updates"), icon = "download", group = group },
		},
		page = st.page,
		lead = if LEADS[st.page] then i18n.t(LEADS[st.page]) else nil,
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
