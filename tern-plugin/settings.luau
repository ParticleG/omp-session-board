--!strict
-- Localized settings data for the pane. Only committed edits cross back to
-- the service. Search, focus, IME composition and drafts belong to the UI.

local width = require("./cardwidth")
local config = require("./config")
local i18n = require("./i18n")
local release = require("./release")

local settings = {}

export type State = { page: string, revisions: { [string]: number } }
export type Models = { roles: { { id: string, model: string } }, models: { string } }
-- How the board and its settings open, kept in tern.kv by the host: `settings_view` "page" or
-- "window", `open_how` "beside" (a split) or "glimpse" (a floating window over the tab). `open_keys`: the
-- chords that open the board now, as the window half reads them from Tern's keymap; nil until it has.
export type Ui = {
	settings_view: string, open_how: string, open_keys: { string }?, native: boolean?, native_unavailable: boolean?,
	semantic: boolean?, semantic_default: boolean?,
	card_mode: string?, card_px: number?, machine: string?,
}

-- What the host does after an event: apply a row change, leave the page, or ask first.
export type Outcome = { kind: "apply", row: string, value: any } | { kind: "close" } | { kind: "none" }

function settings.new(): State
	return { page = "general", revisions = {} }
end

-- Named catalogs are sent once, not once per column or model picker.
local function choice(value: string, options: { any } | string, style: string?): { [string]: any }
	return { k = "choice", value = value, options = options, style = style }
end

local function model_options(cfg: config.Config, models: Models): { any }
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
	for _, current in { cfg.writerModel, cfg.writerFallbackModel } do
		if current ~= "" and not seen[current] then
			table.insert(opts, 1, { value = current, label = current, detail = i18n.t("settings.models.current") })
			seen[current] = true
		end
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
local function keycaps(chord: string): string
	local steps = string.gsub(chord, ">", " › ")
	return (string.gsub(steps, "%+", " + "))
end

-- The board's shortcut, shown only: Tern's Settings › Keyboard changes it (plugin settings cannot).
local function shortcut_row(keys: { string }?): any
	local groups: { string } = {}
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
			{
				id = "cardWidth",
				label = i18n.t("settings.card_width.label"),
				hint = i18n.t("settings.card_width.hint", { machine = if ux.machine and ux.machine ~= "" then ux.machine else i18n.t("widget.local_host") }),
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
			id = "groups",
			title = i18n.t("settings.groups.title"),
			rows = {
				{
					id = "idle",
					label = i18n.t("settings.tracking.idle.label"),
					hint = i18n.t("settings.tracking.idle.hint"),
					changed = cfg.idleAfterMinutes ~= 30,
					defaultLabel = i18n.t("settings.duration.minutes", { count = 30 }),
					control = { k = "number", value = cfg.idleAfterMinutes, min = 1, max = 1440, step = 5, unit = i18n.t("settings.units.minutes") },
				},
			},
		},
		{
			id = "exited",
			title = i18n.t("settings.exited.title"),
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

local function native_section(ux: Ui): any
	return {
		id = "native-follow",
		rows = { {
			id = "native", label = i18n.t("tracking.native"),
			hint = i18n.t(if ux.native_unavailable then "tracking.native_unavailable" else "tracking.native_hint"),
			changed = ux.native == false, defaultLabel = i18n.t("settings.default.on"),
			control = { k = "switch", on = ux.native ~= false },
		}, {
			id = "semantic", label = i18n.t("tracking.semantic"),
			hint = i18n.t("tracking.semantic_hint"),
			changed = (ux.semantic == true) ~= (ux.semantic_default == true),
			defaultLabel = i18n.t(if ux.semantic_default then "settings.default.on" else "settings.default.off"),
			control = { k = "switch", on = ux.semantic == true, disabled = ux.native == false },
		} },
	}
end

local function tracking(cfg: config.Config, ux: Ui): { any }
	local basic = cfg.trackingMode == "basic"
	local off = i18n.t("settings.default.off")
	local full = i18n.t("tracking.full")
	return {
		native_section(ux),
		{
			id = "tracking",
			rows = ({
				{
					id = "trackingMode",
					label = i18n.t("tracking.mode"),
					changed = cfg.trackingMode ~= "full",
					defaultLabel = full,
					control = choice(cfg.trackingMode, {
						{ value = "basic", label = i18n.t("tracking.basic"), detail = i18n.t("tracking.basic_detail"), cost = i18n.t("tracking.basic_cost") },
						{ value = "actions", label = i18n.t("tracking.actions"), detail = i18n.t("tracking.actions_detail"), cost = i18n.t("tracking.actions_cost") },
						{ value = "full", label = full, detail = i18n.t("tracking.full_detail"), cost = i18n.t("tracking.full_cost") },
					}, "radio"),
				},
				{
					id = "autoTrack",
					label = i18n.t("tracking.auto"),
					hint = if basic then i18n.t("tracking.auto_disabled") elseif cfg.autoTrack then i18n.t("tracking.auto_on") else i18n.t("tracking.auto_off"),
					changed = cfg.autoTrack,
					defaultLabel = off,
					control = { k = "switch", on = cfg.autoTrack, disabled = basic, onValue = cfg.trackingMode },
				},
				{
					id = "analysisModel",
					label = i18n.t("tracking.model"),
					hint = i18n.t("tracking.model_hint"),
					changed = cfg.writerModel ~= "@smol",
					defaultLabel = "@smol",
					control = choice(cfg.writerModel, "models"),
				},
			} :: { any }),
		},
		{
			id = "reminders",
			title = i18n.t("tracking.reminders"),
			hint = i18n.t("tracking.reminders_hint"),
			rows = {
				{
					id = "notifyForeground",
					label = i18n.t("tracking.foreground"),
					hint = i18n.t("tracking.foreground_hint"),
					changed = cfg.notifyForeground,
					defaultLabel = off,
					control = { k = "switch", on = cfg.notifyForeground },
				},
				{
					id = "notifyBackground",
					label = i18n.t("tracking.background"),
					hint = i18n.t("tracking.background_hint"),
					changed = cfg.notifyBackground,
					defaultLabel = off,
					control = { k = "switch", on = cfg.notifyBackground },
				},
			},
			example = {
				label = i18n.t("tracking.example"), title = i18n.t("tracking.example_title"),
				status = i18n.t("tracking.example_status"), text = i18n.t("tracking.example_text"),
			},
		},
	}
end

local function shortcuts(ux: Ui): { any }
	return {
		{
			id = "shortcuts",
			rows = {
				shortcut_row(ux.open_keys),
				{ id = "findKeys", label = i18n.t("settings.pane.search"), control = { k = "keys", keys = { "⌘ + F", "Ctrl + F" } } },
				{ id = "closeKeys", label = i18n.t("tracking.escape"), control = { k = "keys", keys = { "Esc" } } },
			},
		},
	}
end

local function writer(cfg: config.Config): { any }
	return {
		{
			id = "writer",
			title = i18n.t("settings.writer.model_title"),
			rows = ({
				{
					id = "model",
					label = i18n.t("settings.writer.model.label"),
					hint = i18n.t("tracking.writer_hint"),
					changed = cfg.writerModel ~= "@smol",
					defaultLabel = "@smol",
					control = choice(cfg.writerModel, "models"),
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
					control = { k = "number", value = cfg.writerHistoryTokens // 1000, min = 0, max = 2000, step = 8, unit = i18n.t("settings.units.tokens") },
				},
			} :: { any }),
		},
		{
			id = "fallback",
			title = i18n.t("settings.writer.fallback_title"),
			rows = ({
				{
					id = "fallback",
					label = i18n.t("settings.writer.fallback.label"),
					hint = i18n.t("settings.writer.fallback.hint"),
					changed = cfg.writerFallbackModel ~= "",
					defaultLabel = i18n.t("settings.default.none"),
					control = {
						k = "choice", options = "models",
						value = if cfg.writerFallbackModel == "" then "none" else cfg.writerFallbackModel,
						first = { value = "none", label = i18n.t("settings.default.none"), detail = i18n.t("settings.writer.no_fallback_detail") },
					},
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

local function catalogs(cfg: config.Config, models: Models): any
	local icons, commands, prompts = {}, {}, {}
	for _, name in config.ICONS do
		table.insert(icons, { value = name, label = i18n.t("settings.icons." .. name) })
	end
	for _, t in cfg.commands do
		table.insert(commands, { value = t.id, label = config.template_name("commands", t.id, t.label), detail = t.command })
	end
	for _, t in cfg.prompts do
		table.insert(prompts, { value = t.id, label = config.template_name("prompts", t.id, t.label), detail = t.prompt })
	end
	return {
		models = model_options(cfg, models), icons = icons, commands = commands, prompts = prompts,
		sources = config.sources(), methods = config.methods(),
	}
end

-- Config ids survive reloads and moves, but Add can reuse them immediately
-- after removal. Give each live object a short, host-local editing identity.
-- Retire it at deletion, even if clients see only the post-Add snapshot.
type Scope = { id: string, columns: { [string]: string } }
local scopes: { [string]: Scope } = {}
local serial = 0
local function identity(): string
	serial += 1
	return tostring(serial)
end

local function reconcile(cfg: config.Config): { [string]: boolean }
	local live: { [string]: boolean } = {}
	for _, preset in cfg.presets do
		local scope = scopes[preset.id]
		if not scope then
			scope = { id = identity(), columns = {} }
			scopes[preset.id] = scope
		end
		live[scope.id] = true
		for _, col in preset.columns do
			local id = scope.columns[col.id] or identity()
			scope.columns[col.id] = id
			live[id] = true
		end
		for key, id in scope.columns do
			if not live[id] then
				scope.columns[key] = nil
			end
		end
	end
	for key, scope in scopes do
		if not live[scope.id] then
			scopes[key] = nil
		end
	end
	return live
end

local function column_sections(preset: config.Preset, i: number, col: config.Column): { any }
	local prefix = "c:" .. scopes[preset.id].columns[col.id] .. ":"
	local n = #preset.columns
	local content: { any } = {
		{ id = prefix .. "label", label = i18n.t("settings.column.label"), control = { k = "text", value = config.column_name(col.id, col.label) } },
		{ id = prefix .. "icon", label = i18n.t("settings.column.icon"), control = choice(col.icon, "icons") },
		{
			id = prefix .. "source",
			label = i18n.t("settings.column.source.label"),
			hint = i18n.t("settings.column.source.hint"),
			control = choice(col.source, "sources"),
		},
		{ id = prefix .. "method", label = i18n.t("settings.column.method"), control = choice(col.method, "methods", "segmented") },
	}
	if col.method == "command" then
		table.insert(content, {
			id = prefix .. "command",
			label = i18n.t("settings.column.command.label"),
			hint = i18n.t("settings.column.command.hint"),
			control = { k = "text", value = col.command, mono = true, placeholder = "git diff --stat" },
		})
		table.insert(content, { id = prefix .. "commandTemplate", label = i18n.t("settings.column.command_template"), control = choice("", "commands") })
	elseif col.method == "prompt" then
		table.insert(content, {
			id = prefix .. "prompt",
			label = i18n.t("settings.column.prompt.label"),
			hint = i18n.t("settings.column.prompt.hint"),
			control = { k = "text", value = col.prompt, placeholder = i18n.t("settings.column.prompt.placeholder") },
		})
		table.insert(content, { id = prefix .. "promptTemplate", label = i18n.t("settings.column.prompt_template"), control = choice("", "prompts") })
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
				max = 500,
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
			control = { k = "number", value = col.height, min = 1, max = 40, unit = i18n.t("settings.units.lines", { count = col.height }) },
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
			control = {
				k = "action", label = i18n.t("settings.actions.remove"),
				confirm = i18n.t("settings.pane.remove", { name = config.column_name(col.id, col.label) }),
			},
		},
	}
	return {
		{ id = "col-" .. col.id .. "-content", title = i18n.t("settings.column.content"), rows = content },
		{ id = "col-" .. col.id .. "-card", title = i18n.t("settings.column.board"), rows = card },
	}
end

-- The preset page: which preset tracked sessions follow, its name and copies, and adding a column.
local function preset_sections(cfg: config.Config, preset: config.Preset): { any }
	local suffix = ":" .. scopes[preset.id].id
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
			control = choice(preset.id, presets),
		},
		{
			id = "presetName" .. suffix,
			label = i18n.t("settings.preset.name"),
			control = { k = "text", value = config.preset_name(preset.id, preset.name) },
		},
		{
			id = "presetNew" .. suffix,
			label = i18n.t("settings.preset.new.label"),
			hint = i18n.t("settings.preset.new.hint"),
			control = { k = "action", label = i18n.t("settings.actions.duplicate") },
		},
	}
	if #cfg.presets > 1 then
		table.insert(rows, {
			id = "presetDelete" .. suffix,
			label = i18n.t("settings.preset.delete"),
			control = {
				k = "action", label = i18n.t("settings.actions.delete"),
				confirm = i18n.t("settings.pane.delete", { name = config.preset_name(preset.id, preset.name) }),
			},
		})
	end
	return {
		{ id = "preset", title = i18n.t("settings.preset.title"), rows = rows },
		{
			id = "add",
			rows = {
				{
					id = "colAdd" .. suffix,
					label = i18n.t("settings.column.add"),
					hint = i18n.t("settings.column.add_row.hint"),
					control = { k = "action", label = i18n.t("settings.actions.add") },
				},
			},
		},
	}
end

local function update_rows(info: release.Info, now: number): { any }
	local rows: { any } = {
		{
			id = if info.paired then "u:version" else "u:check",
			label = i18n.t("settings.updates.installed", { version = release.installed(info) }),
			hint = release.status(info, now),
			control = if info.paired then { k = "keys", keys = {} }
				else { k = "action", label = i18n.t("settings.actions.check_now") },
		},
	}
	if info.paired then
		return rows
	end
	local intervals: { any } = {}
	for _, i in release.intervals() do
		table.insert(intervals, { value = i.id, label = i.label })
	end
	local p = info.pending
	if p and not info.checkout and not info.installing then
		table.insert(rows, {
			id = "u:install",
			label = i18n.t("settings.updates.install.label", { version = p.label }),
			hint = i18n.t("settings.updates.install.hint"),
			control = { k = "action", label = i18n.t("settings.actions.install") },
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
	return rows
end

local function updates(info: release.Info, now: number): { any }
	return {
		{ id = "updates", title = i18n.t("settings.nav.updates"), rows = update_rows(info, now) },
		{
			id = "omp",
			title = i18n.t("settings.updates.extension"),
			rows = {
				{
					id = "u:link",
					label = i18n.t("settings.updates.link"),
					hint = release.omp_status(info.omp, info.paired),
					control = if release.omp_can_link(info.omp, info.paired)
						then { k = "action", label = i18n.t("settings.actions.link") }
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
			rows = {
				{ id = "data", label = i18n.t("settings.about.folder"), hint = dir, control = { k = "keys", keys = {} } },
				{
					id = "how",
					label = i18n.t("settings.about.tracking.label"),
					hint = i18n.t("tracking.how"),
					control = { k = "keys", keys = {} },
				},
			},
		},
	}
end

local LEADS: { [string]: string } = {
	general = "tracking.general_lead",
	tracking = "tracking.lead",
	writer = "tracking.writer_lead",
	shortcuts = "tracking.shortcuts_lead",
	order = "tracking.order_lead",
	preset = "settings.lead.preset",
	about = "settings.lead.about",
	updates = "settings.lead.updates",
}

local function empty_section(page: string): any
	return {
		id = "none-" .. page,
		title = i18n.t("settings.empty.title"),
		rows = {
			{
				id = "wait-" .. page,
				label = i18n.t("settings.empty.start.label"),
				hint = i18n.t("settings.empty.start.hint"),
				control = { k = "keys", keys = {} },
			},
		},
	}
end

-- The page to show: `page` when it exists, else the preset page for a column that is gone, else General.
local function resolve(cfg: config.Config?, page: string): string
	if page == "general" or page == "tracking" or page == "writer" or page == "shortcuts" or page == "updates" or page == "about" then
		return page
	end
	local preset = if cfg then config.active(cfg) else nil
	if not preset then
		return "general"
	elseif page == "preset" or (page == "order" and #preset.columns > 0) then
		return page
	end
	for _, col in preset.columns do
		if settings.column_page(col) == page then
			return page
		end
	end
	return if string.sub(page, 1, 4) == "col:" then "preset" else "general"
end

-- Include the other pages so a search or a navigation click never waits for
-- another round trip. The host still remembers the page for reopen/colAdd.
function settings.model(cfg: config.Config?, models: Models, st: State, dir: string, upd: release.Info, now: number, ux: Ui): any
	st.page = resolve(cfg, st.page)
	local live = if cfg then reconcile(cfg) else nil
	local pages: { any } = {}
	local function add(id: string, label: string, group: string, sections: { any }, icon: string?)
		if next(st.revisions) then
			for _, section in sections do
				for _, row in section.rows do
					row.revision = st.revisions[row.id]
				end
			end
		end
		table.insert(pages, { id = id, label = label, group = group, icon = icon, lead = i18n.t(LEADS[id] or "settings.lead.column"), sections = sections })
	end
	local board = i18n.t("settings.nav.board")
	local plugin = i18n.t("settings.nav.plugin")
	add("general", i18n.t("settings.nav.general"), board, if cfg then general(cfg, ux) else { interface_section(ux), empty_section("general") })
	add("tracking", i18n.t("tracking.title"), board, if cfg then tracking(cfg, ux) else { native_section(ux), empty_section("tracking") })
	add("writer", i18n.t("settings.nav.writer"), board, if cfg then writer(cfg) else { empty_section("writer") })
	add("shortcuts", i18n.t("tracking.shortcuts"), board, shortcuts(ux))
	local preset = if cfg then config.active(cfg) else nil
	if cfg and preset then
		local group = i18n.t("settings.nav.columns_group", { preset = config.preset_name(preset.id, preset.name) })
		add("preset", i18n.t("settings.nav.preset"), group, preset_sections(cfg, preset))
		local order: { any } = {}
		for i, col in preset.columns do
			table.insert(order, {
				id = "c:" .. scopes[preset.id].columns[col.id] .. ":move", label = config.column_name(col.id, col.label),
				control = { k = "move", value = i, max = #preset.columns },
			})
		end
		if #order > 0 then
			add("order", i18n.t("tracking.order"), group, { { id = "order", rows = order } })
		end
		for i, col in preset.columns do
			local icon = if table.find(config.ICONS, col.icon) then col.icon else "note"
			add(settings.column_page(col), config.column_name(col.id, col.label), group, column_sections(preset, i, col), icon)
		end
	end
	add("updates", i18n.t("settings.nav.updates"), plugin, updates(upd, now))
	add("about", i18n.t("settings.nav.about"), plugin, about(dir))
	return {
		page = st.page, pages = pages, live = live, catalogs = if cfg then catalogs(cfg, models) else nil,
		words = {
			title = i18n.t("view.settings_title"), search = i18n.t("settings.pane.search"),
			settings = i18n.t("browser.settings"), analyzed = i18n.t("tracking.analyzed"),
			saving = i18n.t("tracking.saving"), saved = i18n.t("tracking.saved"), failed = i18n.t("tracking.save_failed"),
			moveUp = i18n.t("tracking.move_up"), moveDown = i18n.t("tracking.move_down"),
			clear = i18n.t("settings.pane.clear"), close = i18n.t("settings.pane.close"),
			results = i18n.t("settings.pane.results"), empty = i18n.t("settings.pane.empty"),
			choose = i18n.t("settings.pane.choose"), noOptions = i18n.t("settings.pane.no_options"),
			apply = i18n.t("settings.pane.apply"), reset = i18n.t("settings.pane.reset"),
			decrease = i18n.t("settings.pane.decrease"), increase = i18n.t("settings.pane.increase"),
			on = i18n.t("settings.default.on"), off = i18n.t("settings.default.off"),
			cancel = i18n.t("confirm.cancel"), required = i18n.t("settings.pane.required"),
			range = i18n.t("settings.pane.range"), pages = i18n.t("settings.pane.pages"),
			previous = i18n.t("settings.pane.previous"), next = i18n.t("settings.pane.next"),
		},
	}
end

local TYPES: { [string]: string } = {
	native = "boolean", semantic = "boolean",
	cardWidth = "choice", cardCustom = "number",
	trackingMode = "choice", notifyForeground = "boolean", notifyBackground = "boolean", analysisModel = "choice",
	autoTrack = "scope", keepExited = "boolean", retryExp = "boolean", ["u:auto"] = "boolean",
	exitedDays = "number", idle = "number", historyK = "number", retries = "number", retryMinutes = "number",
	language = "choice", settingsView = "choice", openHow = "choice", model = "choice", fallback = "choice",
	["u:every"] = "choice", ["u:channel"] = "choice", preset = "choice",
	modelCustom = "text", fallbackCustom = "text",
	["u:check"] = "action", ["u:install"] = "action", ["u:link"] = "action",
}
local PRESET: { [string]: string } = { presetName = "text", presetNew = "action", presetDelete = "delete", colAdd = "action" }
local COLUMN: { [string]: string } = {
	label = "text", icon = "choice", source = "choice", method = "choice", command = "text", prompt = "text",
	commandTemplate = "choice", promptTemplate = "choice", limit = "number", height = "number", position = "number",
	move = "number", attention = "boolean", remove = "delete",
}

local function target(cfg: config.Config?, key: string): (string, string?, string?)
	if TYPES[key] then
		return if key == "analysisModel" then "model" else key, TYPES[key], nil
	end
	local preset = if cfg then config.active(cfg) else nil
	local scope = if preset then scopes[preset.id] else nil
	if preset and scope then
		local name, id = string.match(key, "^(%a+):(%d+)$")
		if name and PRESET[name] and id == scope.id then
			return name, PRESET[name], nil
		end
		local column, field = string.match(key, "^c:(%d+):(%a+)$")
		if column and field and COLUMN[field] then
			for index, col in preset.columns do
				if scope.columns[col.id] == column then
					return "c:" .. index .. ":" .. field, COLUMN[field], col.id
				end
			end
		end
	end
	return key, nil, nil
end

function settings.event(st: State, cfg: config.Config?, ev: any): Outcome
	local key = string.match(ev.key, "^pref%-(.+)$")
	if key == "page" and ev.ev == "page" then
		st.page = resolve(cfg, ev.value)
	elseif key == "close" and ev.ev == "close" then
		table.clear(st.revisions)
		return { kind = "close" }
	elseif key and (ev.ev == "apply" or ev.ev == "reset") then
		local row, kind, column = target(cfg, key)
		if not kind then
			return { kind = "none" }
		end
		local value: any = ev.value
		if ev.ev == "reset" then
			if not TYPES[key] or kind == "action" or kind == "text" or row == "preset" then
				return { kind = "none" }
			end
			value = nil
		elseif row == "cardWidth" and width.mode(value) ~= value then
			return { kind = "none" }
		elseif row == "trackingMode" and not config.valid_tracking_mode(value) then
			return { kind = "none" }
		elseif kind == "scope" then
			if value == "false" then
				value = false
			elseif not cfg or not config.can_auto_track(cfg, value) then
				return { kind = "none" }
			end
		elseif kind == "delete" then
			if value ~= "confirm" or not cfg or (not column and #cfg.presets <= 1) then
				return { kind = "none" }
			end
			local preset = config.active(cfg) :: config.Preset
			if column then
				scopes[preset.id].columns[column] = nil
			else
				scopes[preset.id] = nil
			end
			value = true
		elseif kind == "action" then
			value = true
		elseif kind == "boolean" then
			if value ~= "true" and value ~= "false" then
				return { kind = "none" }
			end
			value = value == "true"
		elseif kind == "number" then
			value = tonumber(value)
			if not value or value % 1 ~= 0 or (row == "cardCustom" and not width.valid(value)) then
				return { kind = "none" }
			end
		elseif kind == "text" then
			value = string.gsub(value, "^%s+", "")
			value = string.gsub(value, "%s+$", "")
			if row == "modelCustom" then
				row = "model"
			elseif row == "fallbackCustom" then
				row = "fallback"
			end
		end
		-- The host applies the outcome synchronously. A per-editor receipt
		-- distinguishes a return to the original value from an old refresh.
		if kind == "text" or kind == "number" then
			st.revisions[key] = (st.revisions[key] or 0) + 1
		end
		return { kind = "apply", row = row, value = value }
	end
	return { kind = "none" }
end

return settings
