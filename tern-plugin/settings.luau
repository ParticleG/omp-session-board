--!strict
-- The settings page: Tern's own Preferences look (a `prefs` node) over the
-- board config. Text rows are edited with the keyboard through `editing`
-- (draft and caret), as the prefs kind expects; everything else answers
-- clicks. Changes go through config.apply.

local width = require("./cardwidth")
local config = require("./config")
local i18n = require("./i18n")
local release = require("./release")

local settings = {}

export type Editing = { row: string, option: string?, draft: string?, cursor: number? }
export type State = { page: string, focus: string?, editing: Editing?, query: string }
export type Models = { roles: { { id: string, model: string } }, models: { string } }
-- How the board and its settings open, kept in tern.kv by the host: `settings_view` "page" or
-- "window", `open_how` "beside" (a split) or "glimpse" (a floating window over the tab). `open_keys`: the
-- chords that open the board now, as the window half reads them from Tern's keymap; nil until it has.
export type Ui = {
	settings_view: string, open_how: string, open_keys: { string }?,
	card_mode: string?, card_px: number?, machine: string?, native: boolean?, semantic: boolean?,
}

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

-- The language row: follow Tern (named by the language the board shows then), or one the board ships.
local function language_row(): any
	local follow = i18n.t("settings.language.follow", { language = i18n.t("language.native", { locale = i18n.tern_locale() }) })
	local options: { any } = { { value = "tern", label = follow } }
	for _, tag in i18n.languages() do
		table.insert(options, {
			value = tag,
			label = i18n.t("language.native", { locale = tag }),
			detail = i18n.t("language.english", { locale = tag }) .. " · " .. tag,
		})
	end
	local picked = i18n.language()
	return {
		id = "language",
		label = i18n.t("settings.language.label"),
		hint = i18n.t("settings.language.hint"),
		changed = picked ~= nil,
		defaultLabel = follow,
		control = choice(picked or "tern", options),
	}
end

-- A keymap chord ("ctrl+alt+shift+z", a sequence "ctrl+a>c") as keycap names; a sequence's steps are joined by ›.
local function keycaps(chord: string): { string }
	local caps: { string } = {}
	for step in string.gmatch(chord, "[^>]+") do
		if #caps > 0 then
			table.insert(caps, "›")
		end
		for key in string.gmatch(step, "[^+]+") do
			table.insert(caps, key)
		end
	end
	return caps
end

-- The board's shortcut, shown only: Tern's Settings › Keyboard changes it (plugin settings cannot).
local function shortcut_row(keys: { string }?): any
	local groups: { { string } } = {}
	if keys then
		for _, chord in keys do
			table.insert(groups, keycaps(chord))
		end
	end
	local hint = i18n.t("settings.shortcut.hint")
	if keys and #keys == 0 then
		hint = i18n.t("settings.shortcut.none", { hint = hint })
	end
	return { id = "shortcut", label = i18n.t("settings.shortcut.label"), hint = hint, control = { k = "keys", keys = groups } }
end

-- The Interface section: the board's language, and how the board and its settings open.
local function interface_section(ux: Ui): any
	local mode = ux.card_mode or "standard"
	local choices = {}
	for _, id in { "compact", "standard", "wide", "custom" } do
		local px = width.presets[id]
		local label = i18n.t("settings.card_width." .. id)
		table.insert(choices, { value = id, label = if px then label .. " · " .. px .. " px" else label })
	end
	local section: any = {
		id = "interface",
		title = i18n.t("settings.interface.title"),
		page = "general",
		rows = {
			language_row(),
			{
				id = "settingsView",
				label = i18n.t("settings.view_mode.label"),
				hint = i18n.t("settings.view_mode.hint"),
				changed = ux.settings_view ~= "page",
				defaultLabel = i18n.t("settings.view_mode.page"),
				control = choice(ux.settings_view, {
					{ value = "page", label = i18n.t("settings.view_mode.page") },
					{ value = "window", label = i18n.t("settings.view_mode.window") },
				}, "segmented"),
			},
			{
				id = "openHow",
				label = i18n.t("settings.open_how.label"),
				hint = i18n.t("settings.open_how.hint"),
				changed = ux.open_how ~= "beside",
				defaultLabel = i18n.t("settings.open_how.beside"),
				control = choice(ux.open_how, {
					{ value = "beside", label = i18n.t("settings.open_how.beside") },
					{ value = "glimpse", label = i18n.t("settings.open_how.glimpse") },
				}, "segmented"),
			},
			shortcut_row(ux.open_keys),
			{
				id = "native",
				label = i18n.t("settings.native.label"),
				hint = i18n.t("settings.native.hint"),
				changed = ux.native == true,
				defaultLabel = i18n.t("settings.default.off"),
				control = { k = "switch", on = ux.native == true },
			},
			{
				id = "semantic",
				label = i18n.t("settings.semantic.label"),
				hint = i18n.t("settings.semantic.hint"),
				changed = ux.semantic == true,
				defaultLabel = i18n.t("settings.default.off"),
				control = { k = "switch", on = ux.semantic == true, disabled = ux.native ~= true },
			},
			{
				id = "cardWidth",
				label = i18n.t("settings.card_width.label"),
				hint = i18n.t("settings.card_width.hint", { machine = ux.machine or i18n.t("widget.local_host") }),
				changed = mode ~= "standard", defaultLabel = choices[2].label,
				control = choice(mode, choices),
			},
		},
	}
	if mode == "custom" then
		local px = ux.card_px or width.presets.standard
		table.insert(section.rows, {
			id = "cardCustom", label = i18n.t("settings.card_width.pixels"),
			hint = i18n.t("settings.card_width.range", { min = width.min, max = width.max }),
			changed = px ~= width.presets.standard, defaultLabel = width.presets.standard .. " px",
			control = { k = "number", value = px, min = width.min, max = width.max, step = 10, unit = "px" },
		})
	end
	return section
end

local function general(cfg: config.Config, ux: Ui): { any }
	return {
		interface_section(ux),
		{
			id = "tracking",
			title = i18n.t("settings.tracking.title"),
			page = "general",
			rows = {
				{
					id = "autoTrack",
					label = i18n.t("settings.tracking.auto.label"),
					hint = i18n.t("settings.tracking.auto.hint"),
					changed = cfg.autoTrack,
					defaultLabel = i18n.t("settings.default.off"),
					control = { k = "switch", on = cfg.autoTrack },
				},
			},
		},
		{
			id = "groups",
			title = i18n.t("settings.groups.title"),
			page = "general",
			rows = {
				{
					id = "idle",
					label = i18n.t("settings.tracking.idle.label"),
					hint = i18n.t("settings.tracking.idle.hint"),
					changed = cfg.idleAfterMinutes ~= 30,
					defaultLabel = i18n.t("settings.duration.minutes", { count = 30 }),
					control = { k = "number", value = cfg.idleAfterMinutes, min = 5, max = 240, step = 5, unit = i18n.t("settings.units.minutes") },
				},
			},
		},
		{
			id = "exited",
			title = i18n.t("settings.exited.title"),
			page = "general",
			rows = ({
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
			} :: { any }),
		},
	}
end

local function writer(cfg: config.Config, models: Models): { any }
	return {
		{
			id = "writer",
			title = i18n.t("settings.writer.model_title"),
			page = "writer",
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
			id = "fallback",
			title = i18n.t("settings.writer.fallback_title"),
			page = "writer",
			rows = ({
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
			} :: { any }),
		},
		{
			id = "retry",
			title = i18n.t("settings.retry.title"),
			page = "writer",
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

-- A column's page id: by its id, so the page stays on the column when it moves.
function settings.column_page(col: config.Column): string
	return "col:" .. col.id
end

-- Column `i` of `n` on its own page: what it reads and how, then how it shows on the card.
local function column_sections(cfg: config.Config, i: number, col: config.Column, n: number): { any }
	local prefix = "c:" .. i .. ":"
	local page = settings.column_page(col)
	local icons: { any } = {}
	for _, name in config.ICONS do
		table.insert(icons, { value = name, label = i18n.t("settings.icons." .. name) })
	end
	local content: { any } = {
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
		table.insert(content, {
			id = prefix .. "command",
			label = i18n.t("settings.column.command.label"),
			hint = i18n.t("settings.column.command.hint"),
			control = { k = "text", value = col.command, mono = true, placeholder = "git diff --stat" },
		})
		table.insert(content, { id = prefix .. "commandTemplate", label = i18n.t("settings.column.command_template"), control = choice("", opts) })
	elseif col.method == "prompt" then
		local opts = {}
		for _, t in cfg.prompts do
			table.insert(opts, { value = t.id, label = config.template_name("prompts", t.id, t.label), detail = t.prompt })
		end
		table.insert(content, {
			id = prefix .. "prompt",
			label = i18n.t("settings.column.prompt.label"),
			hint = i18n.t("settings.column.prompt.hint"),
			control = { k = "text", value = col.prompt, placeholder = i18n.t("settings.column.prompt.placeholder") },
		})
		table.insert(content, { id = prefix .. "promptTemplate", label = i18n.t("settings.column.prompt_template"), control = choice("", opts) })
	end
	if col.method ~= "prompt" then
		table.insert(content, {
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
	local card: { any } = {
		{
			id = prefix .. "height",
			label = i18n.t("settings.column.height.label"),
			hint = i18n.t("settings.column.height.hint"),
			control = { k = "number", value = col.height, min = 1, max = 20, unit = i18n.t("settings.units.lines", { count = col.height }) },
		},
		{
			id = prefix .. "attention",
			label = i18n.t("settings.column.attention.label"),
			hint = i18n.t("settings.column.attention.hint"),
			control = { k = "switch", on = col.attention },
		},
		{
			id = prefix .. "position",
			label = i18n.t("settings.column.position.label"),
			hint = i18n.t("settings.column.position.hint"),
			control = { k = "number", value = i, min = 1, max = n, step = 1, unit = "/ " .. n },
		},
		{
			id = prefix .. "remove",
			label = i18n.t("settings.column.remove"),
			control = { k = "action", act = "row", label = i18n.t("settings.actions.remove") },
		},
	}
	return {
		{ id = "col-" .. col.id .. "-content", title = i18n.t("settings.column.content"), page = page, rows = content },
		{ id = "col-" .. col.id .. "-card", title = i18n.t("settings.column.board"), page = page, rows = card },
	}
end

-- The preset page: which preset tracked sessions follow, its name and copies, and adding a column.
local function preset_sections(cfg: config.Config): { any }
	local preset = config.active(cfg)
	local presets = {}
	for _, p in cfg.presets do
		table.insert(presets, {
			value = p.id,
			label = config.preset_name(p.id, p.name),
			detail = i18n.t("settings.preset.column_count", { count = #p.columns }),
		})
	end
	local rows: { any } = {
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
		table.insert(rows, {
			id = "presetDelete",
			label = i18n.t("settings.preset.delete"),
			control = { k = "action", act = "row", label = i18n.t("settings.actions.delete") },
		})
	end
	return {
		{ id = "preset", title = i18n.t("settings.preset.title"), page = "preset", rows = rows },
		{
			id = "add",
			page = "preset",
			rows = {
				{
					id = "colAdd",
					label = i18n.t("settings.column.add"),
					hint = i18n.t("settings.column.add_row.hint"),
					control = { k = "action", act = "row", label = i18n.t("settings.actions.add") },
				},
			},
		},
	}
end

-- Every column page of the active preset, in order.
local function columns_sections(cfg: config.Config): { any }
	local out: { any } = {}
	local preset = config.active(cfg)
	if preset then
		for i, col in preset.columns do
			for _, s in column_sections(cfg, i, col, #preset.columns) do
				table.insert(out, s)
			end
		end
	end
	return out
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
					control = if release.omp_can_link(info.omp)
						then { k = "action", act = "row", label = i18n.t("settings.actions.link") }
						else { k = "keys", keys = {} },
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
	writer = "settings.lead.writer",
	preset = "settings.lead.preset",
	about = "settings.lead.about",
	updates = "settings.lead.updates",
}

local function empty_section(page: string): any
	return {
		id = "none",
		title = i18n.t("settings.empty.title"),
		page = page,
		rows = {
			{
				id = "wait",
				label = i18n.t("settings.empty.start.label"),
				hint = i18n.t("settings.empty.start.hint"),
				control = { k = "keys", keys = {} },
			},
		},
	}
end

-- The page to show: `page` when it exists, else the preset page for a column that is gone, else General.
local function resolve(cfg: config.Config?, page: string): string
	if page == "general" or page == "writer" or page == "updates" or page == "about" then
		return page
	end
	local preset = if cfg then config.active(cfg) else nil
	if not preset then
		return "general"
	elseif page == "preset" then
		return page
	end
	for _, col in preset.columns do
		if settings.column_page(col) == page then
			return page
		end
	end
	return if string.sub(page, 1, 4) == "col:" then "preset" else "general"
end

-- Every section of every page, in nav order.
local function all_sections(cfg: config.Config?, models: Models, dir: string, upd: release.Info, now: number, ux: Ui): { any }
	local all: { any } = {}
	local function add(list: { any })
		for _, s in list do
			table.insert(all, s)
		end
	end
	if cfg then
		add(general(cfg, ux))
		add(writer(cfg, models))
		add(preset_sections(cfg))
		add(columns_sections(cfg))
	else
		add({ interface_section(ux) })
	end
	add(updates(upd, now))
	add(about(dir))
	return all
end

function settings.view(cfg: config.Config?, models: Models, st: State, dir: string, upd: release.Info, now: number, ux: Ui): Node
	st.page = resolve(cfg, st.page)
	local page = st.page
	local sections: { any } = {}
	if st.query ~= "" then
		-- Search spans every page: the prefs kind groups the hits by each section's page.
		local q = string.lower(st.query)
		for _, s in all_sections(cfg, models, dir, upd, now, ux) do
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
	else
		for _, s in all_sections(cfg, models, dir, upd, now, ux) do
			if s.page == page then
				table.insert(sections, s)
			end
		end
		if cfg == nil and page ~= "updates" and page ~= "about" then
			table.insert(sections, empty_section(page))
		end
	end
	local editing: any = st.editing
	if editing and editing.draft ~= nil then
		-- The prefs caret is a UTF-16 offset; drafts here hold BMP text, one unit per code point.
		editing = { row = editing.row, draft = editing.draft, cursor = editing.cursor }
	end
	local board_group = i18n.t("settings.nav.board")
	local plugin_group = i18n.t("settings.nav.plugin")
	local pages: { any } = {
		{ id = "general", label = i18n.t("settings.nav.general"), icon = "sliders", group = board_group },
		{ id = "writer", label = i18n.t("settings.nav.writer"), icon = "sparkle", group = board_group },
	}
	local preset = if cfg then config.active(cfg) else nil
	if preset then
		-- The active preset's columns, each a page of its own, under the preset's name.
		local group = i18n.t("settings.nav.columns_group", { preset = config.preset_name(preset.id, preset.name) })
		table.insert(pages, { id = "preset", label = i18n.t("settings.nav.preset"), icon = "columns", group = group })
		for _, col in preset.columns do
			table.insert(pages, { id = settings.column_page(col), label = config.column_name(col.id, col.label), icon = col.icon, group = group })
		end
	end
	table.insert(pages, { id = "updates", label = i18n.t("settings.nav.updates"), icon = "download", group = plugin_group })
	table.insert(pages, { id = "about", label = i18n.t("settings.nav.about"), icon = "info", group = plugin_group })
	local lead = LEADS[page]
	return tern.ui.node("prefs", {
		key = "prefs",
		title = i18n.t("settings.title"),
		pages = pages,
		page = page,
		lead = if lead then i18n.t(lead) elseif string.sub(page, 1, 4) == "col:" then i18n.t("settings.lead.column") else nil,
		focus = st.focus,
		query = st.query,
		cursor = if st.query ~= "" and editing == nil then utf8.len(st.query) or #st.query else nil,
		editing = editing,
		sections = sections,
	})
end

-- ---- events ----

local function apply(row: string, value: any): Outcome
	-- Reset sends nil. A malformed selection is not a request to reset.
	if value ~= nil and ((row == "cardWidth" and width.mode(value) ~= value)
		or (row == "cardCustom" and not width.valid(value))) then
		return { kind = "none" }
	end
	return { kind = "apply", row = row :: string, value = value }
end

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
		if ev.value == "semantic" or ev.value == "native" then return { kind = "none" } end
		st.editing = nil
		return apply(ev.value, true)
	elseif ev.ev == "change" and type(ev.item) == "string" then
		if (ev.item == "native" or ev.item == "semantic") and ev.value ~= nil and type(ev.value) ~= "boolean" then
			return { kind = "none" }
		end
		st.editing = nil
		st.focus = ev.item
		return apply(ev.item, ev.value)
	elseif ev.ev == "activate" and type(ev.item) == "string" then
		local row: string = ev.item
		if cfg or row == "cardWidth" or row == "cardCustom" then
			local editing: Editing = { row = row }
			if cfg and is_text_row(row) then
				local text = settings.current(cfg, row)
				editing.draft, editing.cursor = text, utf8.len(text) or #text
			end
			st.focus, st.editing = row, editing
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
