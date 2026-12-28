--!strict
-- The board config (docs/contract.md) as the settings page edits it: reading
-- the decoded file with defaults for what is missing, and applying one
-- settings row change. Pure Luau, tested under the plain `luau` CLI.
--
-- Built-in names come from the catalogs by id: a column, preset or template
-- whose `label` (`name` for presets) is empty is named `columns.<id>`,
-- `presets.<id>`, `templates.prompts.<id>` or `templates.commands.<id>` in the
-- reader's language. Files from before 0.5.0 spelled those names out in English;
-- `read` drops them (LEGACY) and says so, and the host writes the file back.

local i18n = require("./i18n")

local config = {}

config.SCHEMA = "omp-session-board/config@1"

local METHODS = { "raw", "command", "prompt" }
local SOURCES = { "transcript", "user_messages", "assistant_messages", "last_assistant", "tool_calls", "git", "none" }

export type Option = { value: string, label: string, detail: string }

local function options(kind: string, values: { string }): { Option }
	local out: { Option } = {}
	for _, v in values do
		table.insert(out, { value = v, label = i18n.t(kind .. "." .. v .. ".label"), detail = i18n.t(kind .. "." .. v .. ".detail") })
	end
	return out
end

-- A column's methods and sources, named in the reader's language.
function config.methods(): { Option }
	return options("methods", METHODS)
end

function config.sources(): { Option }
	return options("sources", SOURCES)
end

config.ICONS = {
	"pin", "message", "commit", "activity", "bell", "forward", "warn", "diff", "list", "note", "terminal",
	"lightbulb", "check", "help", "flame", "sparkle", "branch", "doc",
}

-- The English names files from before 0.5.0 wrote for built-in ids.
local LEGACY = {
	columns = {
		goal = "Goal", decided = "Decided", done = "Done", inProgress = "In progress", waitingOnMe = "Waiting on me",
		next = "Next", diffstat = "Diff", risks = "Risks",
	},
	presets = { status = "Status card", compact = "Compact", review = "Review" },
	prompts = {
		goal = "Goal", in_progress = "In progress", waiting_on_me = "Waiting on me", next = "Next",
		decisions = "Decisions", risks = "Risks", summary = "Summary", questions = "Open questions",
	},
	commands = {
		git_diff_stat = "git diff --stat", git_status = "git status --short", git_log = "git log (10)",
		tail = "Last 20 lines of the source", grep_todo = "TODO lines of the source",
	},
} :: { [string]: { [string]: string } }

-- `name` unless it is empty, the id itself (what backends before 0.5.0 fill in) or the English name those
-- spelled out (state files of exited sessions keep it), else the built-in name of `kind` (a LEGACY table)
-- under catalog key `key`.
local function named(kind: string, key: string, id: string, name: string?): string
	if name and name ~= "" and name ~= id and name ~= LEGACY[kind][id] then
		return name
	end
	return i18n.t(key .. "." .. id, { default = id })
end

-- The name a column shows: its own label, else its built-in name.
function config.column_name(id: string, label: string?): string
	return named("columns", "columns", id, label)
end

function config.preset_name(id: string, name: string?): string
	return named("presets", "presets", id, name)
end

-- `kind`: "prompts" or "commands".
function config.template_name(kind: string, id: string, label: string?): string
	return named(kind, "templates." .. kind, id, label)
end

export type Column = {
	id: string,
	label: string,
	icon: string,
	method: string,
	source: string,
	command: string,
	prompt: string,
	height: number,
	limit: number,
	attention: boolean,
}

-- `name` (presets) and `label` (the rest) are "" for a built-in name.
export type Preset = { id: string, name: string, columns: { Column } }

export type Config = {
	trackingMode: string,
	autoTrack: boolean,
	notifyForeground: boolean,
	notifyBackground: boolean,
	keepExited: boolean,
	-- Days an exited tracked session stays before the board deletes it; 0 keeps it.
	exitedRetentionDays: number,
	idleAfterMinutes: number,
	writerModel: string,
	-- Model omp moves the writer to when the writer model fails a request; "" for none.
	writerFallbackModel: string,
	-- Tokens of writer history before omp compacts it; 0 keeps omp's default.
	writerHistoryTokens: number,
	-- Automatic retries of a failed writer update, the minutes before the first, and doubling.
	writerRetries: number,
	writerRetryMinutes: number,
	writerRetryExponential: boolean,
	activePreset: string,
	presets: { Preset },
	prompts: { { id: string, label: string, prompt: string } },
	commands: { { id: string, label: string, command: string } },
	-- Keys of the file this code does not know, written back untouched.
	extra: { [string]: any },
}

local function str(v: any, fallback: string): string
	return if type(v) == "string" then v else fallback
end

local function num(v: any, fallback: number): number
	return if type(v) == "number" then v else fallback
end

config.HISTORY_TOKENS = 64000
config.MIN_HISTORY_TOKENS = 8000

-- 0 keeps omp's default; anything else at least MIN_HISTORY_TOKENS.
local function history_tokens(n: number): number
	local t = math.clamp(math.floor(n), 0, 2000000)
	return if t == 0 then 0 else math.max(config.MIN_HISTORY_TOKENS, t)
end

-- A built-in name the file spells out in English (LEGACY) reads as none.
local function own(kind: string, id: string, name: any, dropped: { boolean }): string
	local s = str(name, "")
	if s ~= "" and LEGACY[kind][id] == s then
		dropped[1] = true
		return ""
	end
	return s
end

local function column_of(raw: any, dropped: { boolean }): Column?
	if type(raw) ~= "table" or type(raw.id) ~= "string" then
		return nil
	end
	return {
		id = raw.id,
		label = own("columns", raw.id, raw.label, dropped),
		icon = str(raw.icon, "note"),
		method = str(raw.method, "prompt"),
		source = str(raw.source, "transcript"),
		command = str(raw.command, ""),
		prompt = str(raw.prompt, ""),
		height = math.clamp(num(raw.height, 3), 1, 40),
		limit = math.clamp(num(raw.limit, 20), 1, 500),
		attention = raw.attention == true,
	}
end

function config.valid_tracking_mode(value: any): boolean
	return value == "basic" or value == "actions" or value == "full"
end

-- An opt-in belongs to the scope shown by the originating board, not
-- whatever default another board may have chosen in the meantime.
function config.can_auto_track(c: Config, scope: any): boolean
	return scope == c.trackingMode and (scope == "actions" or scope == "full")
end

local KNOWN = {
	schema = true, autoTrack = true, keepExited = true, exitedRetentionDays = true, idleAfterMinutes = true, writerModel = true,
	trackingMode = true, autoTrackActions = true, notifyForeground = true, notifyBackground = true,
	writerFallbackModel = true, writerHistoryTokens = true, writerRetries = true, writerRetryMinutes = true,
	writerRetryExponential = true, activePreset = true, presets = true, templates = true,
}

-- The decoded config file, or nil when there is none yet (the backend writes it).
-- The second result is true when the file spelled out built-in names (LEGACY):
-- the caller writes it back without them.
function config.read(raw: any): (Config?, boolean)
	if type(raw) ~= "table" or raw.schema ~= config.SCHEMA then
		return nil, false
	end
	local dropped = { false }
	local presets: { Preset } = {}
	for _, p in (if type(raw.presets) == "table" then raw.presets else {}) do
		if type(p) == "table" and type(p.id) == "string" then
			local cols: { Column } = {}
			for _, c in (if type(p.columns) == "table" then p.columns else {}) do
				local col = column_of(c, dropped)
				if col then
					table.insert(cols, col)
				end
			end
			table.insert(presets, { id = p.id, name = own("presets", p.id, p.name, dropped), columns = cols })
		end
	end
	local templates = if type(raw.templates) == "table" then raw.templates else {}
	local prompts = {}
	for _, t in (if type(templates.prompts) == "table" then templates.prompts else {}) do
		if type(t) == "table" and type(t.id) == "string" and type(t.prompt) == "string" then
			table.insert(prompts, { id = t.id, label = own("prompts", t.id, t.label, dropped), prompt = t.prompt })
		end
	end
	local commands = {}
	for _, t in (if type(templates.commands) == "table" then templates.commands else {}) do
		if type(t) == "table" and type(t.id) == "string" and type(t.command) == "string" then
			table.insert(commands, { id = t.id, label = own("commands", t.id, t.label, dropped), command = t.command })
		end
	end
	local extra: { [string]: any } = {}
	for k, v in raw do
		if not KNOWN[k] then
			extra[k] = v
		end
	end
	-- A missing mode is the pre-1.0 Writer. Never infer consent from an
	-- unrecognized mode, or leave an old extension a live autoTrack flag.
	local mode = if raw.trackingMode == nil then "full" elseif config.valid_tracking_mode(raw.trackingMode) then raw.trackingMode else "basic"
	return {
		trackingMode = mode,
		autoTrack = if mode == "actions" then raw.autoTrackActions == true else mode == "full" and raw.autoTrack == true,
		notifyForeground = raw.notifyForeground == true,
		notifyBackground = raw.notifyBackground == true,
		keepExited = raw.keepExited ~= false,
		exitedRetentionDays = math.clamp(math.floor(num(raw.exitedRetentionDays, 7)), 0, 365),
		idleAfterMinutes = math.clamp(num(raw.idleAfterMinutes, 30), 1, 1440),
		writerModel = str(raw.writerModel, "@smol"),
		writerFallbackModel = str(raw.writerFallbackModel, ""),
		writerHistoryTokens = history_tokens(num(raw.writerHistoryTokens, config.HISTORY_TOKENS)),
		writerRetries = math.clamp(math.floor(num(raw.writerRetries, 4)), 0, 20),
		writerRetryMinutes = math.clamp(math.floor(num(raw.writerRetryMinutes, 5)), 1, 240),
		writerRetryExponential = raw.writerRetryExponential ~= false,
		activePreset = str(raw.activePreset, if presets[1] then presets[1].id else "status"),
		presets = presets,
		prompts = prompts,
		commands = commands,
		extra = extra,
	}, dropped[1]
end

-- `t` without its "" names: the file leaves built-in names out.
local function without_empty(t: { [string]: any }, key: string): { [string]: any }
	if t[key] == "" then
		t[key] = nil
	end
	return t
end

-- The JSON value to write back.
function config.encode(c: Config, array: (({ any }) -> { any })?): { [string]: any }
	local arr = array or function(t: { any }): { any }
		return t
	end
	local presets = {}
	for _, p in c.presets do
		local cols = {}
		for _, col in p.columns do
			table.insert(cols, without_empty({
				id = col.id, label = col.label, icon = col.icon, method = col.method, source = col.source,
				command = col.command, prompt = col.prompt, height = col.height, limit = col.limit, attention = col.attention,
			}, "label"))
		end
		table.insert(presets, without_empty({ id = p.id, name = p.name, columns = arr(cols) }, "name"))
	end
	local prompts, commands = {}, {}
	for _, t in c.prompts do
		table.insert(prompts, without_empty({ id = t.id, label = t.label, prompt = t.prompt }, "label"))
	end
	for _, t in c.commands do
		table.insert(commands, without_empty({ id = t.id, label = t.label, command = t.command }, "label"))
	end
	local out: { [string]: any } = {}
	for k, v in c.extra do
		out[k] = v
	end
	out.schema = config.SCHEMA
	out.trackingMode = c.trackingMode
	-- Pre-mode extensions understand autoTrack as consent to the entire preset.
	out.autoTrack = c.autoTrack and c.trackingMode == "full"
	out.autoTrackActions = c.autoTrack and c.trackingMode == "actions"
	out.notifyForeground = c.notifyForeground
	out.notifyBackground = c.notifyBackground
	out.keepExited = c.keepExited
	out.exitedRetentionDays = c.exitedRetentionDays
	out.idleAfterMinutes = c.idleAfterMinutes
	out.writerModel = c.writerModel
	out.writerFallbackModel = c.writerFallbackModel
	out.writerHistoryTokens = c.writerHistoryTokens
	out.writerRetries = c.writerRetries
	out.writerRetryMinutes = c.writerRetryMinutes
	out.writerRetryExponential = c.writerRetryExponential
	out.activePreset = c.activePreset
	out.presets = arr(presets)
	out.templates = { prompts = arr(prompts), commands = arr(commands) }
	return out
end

function config.active(c: Config): Preset?
	for _, p in c.presets do
		if p.id == c.activePreset then
			return p
		end
	end
	return c.presets[1]
end

local function unique_id(taken: { [string]: boolean }, base: string): string
	local clean = string.gsub(base, "[^%w_-]", "")
	if clean == "" or not string.match(clean, "^%a") then
		clean = "col" .. clean
	end
	clean = string.sub(clean, 1, 32)
	if not taken[clean] then
		return clean
	end
	local n = 2
	while taken[clean .. n] do
		n += 1
	end
	return clean .. n
end

-- Applies settings row `row` taking `value`. Returns false for an unknown row.
-- Rows: `trackingMode`, `autoTrack` (displayed scope or false), `notifyForeground`, `notifyBackground`,
-- `keepExited`, `exitedDays`, `idle`, `model`, `fallback` ("none" clears it),
-- `historyK` (thousands of tokens), `retries`, `retryMinutes`, `retryExp`, `preset`, `presetName`,
-- `presetNew`, `presetDelete`, `colAdd`, and `c:<index>:<field>` for a column
-- of the active preset (`label`, `icon`, `method`, `source`, `command`,
-- `commandTemplate`, `prompt`, `promptTemplate`, `height`, `limit`,
-- `attention`, `position` (1-based: where the column moves), `remove`).
function config.apply(c: Config, row: string, value: any): boolean
	if row == "trackingMode" and config.valid_tracking_mode(value) then
		-- Changing the default for manual starts must not expand an
		-- actions-only automatic opt-in to raw data and preset commands.
		if value == "basic" or (value == "full" and c.trackingMode ~= "full") then c.autoTrack = false end
		c.trackingMode = value
	elseif row == "autoTrack" then
		if value ~= false and not config.can_auto_track(c, value) then return false end
		c.autoTrack = value ~= false
	elseif row == "notifyForeground" and type(value) == "boolean" then
		c.notifyForeground = value
	elseif row == "notifyBackground" and type(value) == "boolean" then
		c.notifyBackground = value
	elseif row == "keepExited" then
		c.keepExited = value == true
	elseif row == "exitedDays" and type(value) == "number" then
		c.exitedRetentionDays = math.clamp(math.floor(value), 0, 365)
	elseif row == "idle" and type(value) == "number" then
		c.idleAfterMinutes = math.clamp(value, 1, 1440)
	elseif row == "model" and type(value) == "string" and value ~= "" then
		c.writerModel = value
	elseif row == "fallback" and type(value) == "string" then
		c.writerFallbackModel = if value == "none" then "" else value
	elseif row == "historyK" and type(value) == "number" then
		c.writerHistoryTokens = history_tokens(math.floor(value) * 1000)
	elseif row == "retries" and type(value) == "number" then
		c.writerRetries = math.clamp(math.floor(value), 0, 20)
	elseif row == "retryMinutes" and type(value) == "number" then
		c.writerRetryMinutes = math.clamp(math.floor(value), 1, 240)
	elseif row == "retryExp" then
		c.writerRetryExponential = value == true
	elseif row == "preset" and type(value) == "string" then
		for _, p in c.presets do
			if p.id == value then
				c.activePreset = value
				return true
			end
		end
		return false
	elseif row == "presetName" and type(value) == "string" and value ~= "" then
		local p = config.active(c)
		if not p then
			return false
		end
		-- The built-in name, as the settings page shows it, stays built in (and follows the language).
		p.name = if value == config.preset_name(p.id, "") then "" else value
	elseif row == "presetNew" then
		local p = config.active(c)
		local taken: { [string]: boolean } = {}
		for _, q in c.presets do
			taken[q.id] = true
		end
		local id = unique_id(taken, "custom")
		local cols = {}
		local source: { Column } = if p then p.columns else {}
		for _, col in source do
			table.insert(cols, table.clone(col))
		end
		local name = if p then i18n.t("presets.copy", { name = config.preset_name(p.id, p.name) }) else i18n.t("presets.custom")
		table.insert(c.presets, { id = id, name = name, columns = cols })
		c.activePreset = id
	elseif row == "presetDelete" then
		if #c.presets <= 1 then
			return false
		end
		for i, p in c.presets do
			if p.id == c.activePreset then
				table.remove(c.presets, i)
				break
			end
		end
		c.activePreset = c.presets[1].id
	elseif row == "colAdd" then
		local p = config.active(c)
		if not p then
			return false
		end
		local taken: { [string]: boolean } = {}
		for _, col in p.columns do
			taken[col.id] = true
		end
		table.insert(p.columns, {
			id = unique_id(taken, "col"), label = i18n.t("columns.new"), icon = "note", method = "prompt", source = "transcript",
			command = "", prompt = "", height = 3, limit = 20, attention = false,
		})
	else
		local index, field = string.match(row, "^c:(%d+):(%a+)$")
		local p = config.active(c)
		local i = tonumber(index)
		local col = if p and i then p.columns[i] else nil
		if not p or not i or not col or not field then
			return false
		end
		if field == "label" and type(value) == "string" and value ~= "" then
			col.label = if value == config.column_name(col.id, "") then "" else value
		elseif field == "icon" and type(value) == "string" then
			col.icon = value
		elseif field == "method" and (value == "raw" or value == "command" or value == "prompt") then
			col.method = value
		elseif field == "source" and type(value) == "string" then
			col.source = value
		elseif field == "command" and type(value) == "string" then
			col.command = value
		elseif field == "prompt" and type(value) == "string" then
			col.prompt = value
		elseif field == "commandTemplate" and type(value) == "string" then
			for _, t in c.commands do
				if t.id == value then
					col.command = t.command
				end
			end
		elseif field == "promptTemplate" and type(value) == "string" then
			for _, t in c.prompts do
				if t.id == value then
					col.prompt = t.prompt
				end
			end
		elseif field == "height" and type(value) == "number" then
			col.height = math.clamp(value, 1, 40)
		elseif field == "limit" and type(value) == "number" then
			col.limit = math.clamp(value, 1, 500)
		elseif field == "attention" then
			col.attention = value == true
		elseif (field == "position" or field == "move") and type(value) == "number" then
			if field == "move" and math.abs(value) ~= 1 then return false end
			local to = math.clamp(if field == "move" then i + value else math.floor(value), 1, #p.columns)
			if to == i then
				return false
			end
			table.insert(p.columns, to, table.remove(p.columns, i) :: Column)
		elseif field == "remove" then
			table.remove(p.columns, i)
		else
			return false
		end
	end
	return true
end

return config
