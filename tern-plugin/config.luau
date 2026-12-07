--!strict
-- The board config (docs/contract.md) as the settings page edits it: reading
-- the decoded file with defaults for what is missing, and applying one
-- settings row change. Pure Luau, tested under the plain `luau` CLI.

local config = {}

config.SCHEMA = "omp-session-board/config@1"

config.METHODS = {
	{ value = "raw", label = "Raw", detail = "Show the source as it is" },
	{ value = "command", label = "Command", detail = "Run a shell command on the source" },
	{ value = "prompt", label = "Prompt", detail = "Have the writer model write it" },
}

config.SOURCES = {
	{ value = "transcript", label = "Transcript", detail = "The conversation (prompt: what is new since the last update)" },
	{ value = "user_messages", label = "Your messages", detail = "What you typed, verbatim" },
	{ value = "assistant_messages", label = "Agent replies", detail = "The agent's latest replies" },
	{ value = "last_assistant", label = "Last reply", detail = "The agent's latest reply" },
	{ value = "tool_calls", label = "Tool calls", detail = "The latest tool calls" },
	{ value = "git", label = "Git work", detail = "Commits and changed files since tracking started" },
	{ value = "none", label = "Nothing", detail = "For commands that need no input" },
}

config.ICONS = {
	"pin", "message", "commit", "activity", "bell", "forward", "warn", "diff", "list", "note", "terminal",
	"lightbulb", "check", "help", "flame", "sparkle", "branch", "doc",
}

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

export type Preset = { id: string, name: string, columns: { Column } }

export type Config = {
	autoTrack: boolean,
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

local function column_of(raw: any): Column?
	if type(raw) ~= "table" or type(raw.id) ~= "string" then
		return nil
	end
	return {
		id = raw.id,
		label = str(raw.label, raw.id),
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

local KNOWN = {
	schema = true, autoTrack = true, keepExited = true, exitedRetentionDays = true, idleAfterMinutes = true, writerModel = true,
	writerFallbackModel = true, writerHistoryTokens = true, writerRetries = true, writerRetryMinutes = true,
	writerRetryExponential = true, activePreset = true, presets = true, templates = true,
}

-- The decoded config file, or nil when there is none yet (the backend writes it).
function config.read(raw: any): Config?
	if type(raw) ~= "table" or raw.schema ~= config.SCHEMA then
		return nil
	end
	local presets: { Preset } = {}
	for _, p in (if type(raw.presets) == "table" then raw.presets else {}) do
		if type(p) == "table" and type(p.id) == "string" then
			local cols: { Column } = {}
			for _, c in (if type(p.columns) == "table" then p.columns else {}) do
				local col = column_of(c)
				if col then
					table.insert(cols, col)
				end
			end
			table.insert(presets, { id = p.id, name = str(p.name, p.id), columns = cols })
		end
	end
	local templates = if type(raw.templates) == "table" then raw.templates else {}
	local prompts = {}
	for _, t in (if type(templates.prompts) == "table" then templates.prompts else {}) do
		if type(t) == "table" and type(t.id) == "string" and type(t.prompt) == "string" then
			table.insert(prompts, { id = t.id, label = str(t.label, t.id), prompt = t.prompt })
		end
	end
	local commands = {}
	for _, t in (if type(templates.commands) == "table" then templates.commands else {}) do
		if type(t) == "table" and type(t.id) == "string" and type(t.command) == "string" then
			table.insert(commands, { id = t.id, label = str(t.label, t.id), command = t.command })
		end
	end
	local extra: { [string]: any } = {}
	for k, v in raw do
		if not KNOWN[k] then
			extra[k] = v
		end
	end
	return {
		autoTrack = raw.autoTrack == true,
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
	}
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
			table.insert(cols, {
				id = col.id, label = col.label, icon = col.icon, method = col.method, source = col.source,
				command = col.command, prompt = col.prompt, height = col.height, limit = col.limit, attention = col.attention,
			})
		end
		table.insert(presets, { id = p.id, name = p.name, columns = arr(cols) })
	end
	local out: { [string]: any } = {}
	for k, v in c.extra do
		out[k] = v
	end
	out.schema = config.SCHEMA
	out.autoTrack = c.autoTrack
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
	out.templates = { prompts = arr(c.prompts), commands = arr(c.commands) }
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
-- Rows: `autoTrack`, `keepExited`, `exitedDays`, `idle`, `model`, `fallback` ("none" clears it),
-- `historyK` (thousands of tokens), `retries`, `retryMinutes`, `retryExp`, `preset`, `presetName`,
-- `presetNew`, `presetDelete`, `colAdd`, and `c:<index>:<field>` for a column
-- of the active preset (`label`, `icon`, `method`, `source`, `command`,
-- `commandTemplate`, `prompt`, `promptTemplate`, `height`, `limit`,
-- `attention`, `up`, `down`, `remove`).
function config.apply(c: Config, row: string, value: any): boolean
	if row == "autoTrack" then
		c.autoTrack = value == true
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
		p.name = value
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
		table.insert(c.presets, { id = id, name = (if p then p.name .. " copy" else "Custom"), columns = cols })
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
			id = unique_id(taken, "col"), label = "New column", icon = "note", method = "prompt", source = "transcript",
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
			col.label = value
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
		elseif field == "up" and i > 1 then
			p.columns[i], p.columns[i - 1] = p.columns[i - 1], p.columns[i]
		elseif field == "down" and i < #p.columns then
			p.columns[i], p.columns[i + 1] = p.columns[i + 1], p.columns[i]
		elseif field == "remove" then
			table.remove(p.columns, i)
		else
			return false
		end
	end
	return true
end

return config
