--!strict
-- Tests for config.luau under the plain `luau` CLI: luau tests/config.test.luau

require("./i18n_stub")
local config = require("../config")

local failures = 0
local function check(name: string, cond: boolean)
	if cond then
		print("ok   " .. name)
	else
		failures += 1
		print("FAIL " .. name)
	end
end

local function sample(): config.Config
	return config.read({
		schema = config.SCHEMA,
		autoTrack = false,
		keepExited = true,
		idleAfterMinutes = 30,
		writerModel = "@smol",
		activePreset = "status",
		presets = {
			{
				id = "status",
				name = "Status card",
				columns = ({
					{ id = "goal", label = "Goal", method = "prompt", source = "transcript", prompt = "Goal?" },
					{ id = "done", label = "Done", method = "raw", source = "git" },
				} :: { any }),
			},
		},
		templates = {
			prompts = { { id = "risks", label = "Risks", prompt = "Risks so far." } },
			commands = { { id = "diff", label = "Diff it", command = "git diff --stat" } },
		},
		futureKey = { kept = true },
	}) :: config.Config
end

check("read rejects other schemas", config.read({ schema = "x" }) == nil)

-- Built-in names: the English ones files before 0.5.0 spelled out read as none, and the read says so.
do
	local raw = {
		schema = config.SCHEMA,
		presets = {
			{ id = "status", name = "Status card", columns = { { id = "goal", label = "Goal" }, { id = "mine", label = "Mine" } } },
			{ id = "custom", name = "My preset", columns = { { id = "goal", label = "My goal" } } },
		},
		templates = { prompts = { { id = "risks", label = "Risks", prompt = "r" } }, commands = {} },
	}
	local read, dropped = config.read(raw)
	local r = read :: config.Config
	check("legacy built-in names are dropped and reported", dropped and r.presets[1].name == "" and r.presets[1].columns[1].label == ""
		and r.prompts[1].label == "")
	check("names of the user's own are kept", r.presets[1].columns[2].label == "Mine" and r.presets[2].name == "My preset"
		and r.presets[2].columns[1].label == "My goal")
	local again, dropped_again = config.read(config.encode(r))
	check("the written file leaves built-in names out and reads clean", not dropped_again and (config.encode(r) :: any).presets[1].name == nil
		and (config.encode(r) :: any).presets[1].columns[1].label == nil and (again :: config.Config).presets[1].columns[2].label == "Mine")
	check("a built-in name comes from the catalogs by id", config.column_name("goal", "") == "columns.goal(default=goal)"
		and config.preset_name("status", nil) == "presets.status(default=status)"
		and config.template_name("prompts", "risks", "") == "templates.prompts.risks(default=risks)")
	check("a label equal to the id (older backends) is a built-in name too", config.column_name("goal", "goal") == "columns.goal(default=goal)")
	check("an English name older files spelled out is a built-in name too (state files of exited sessions)",
		config.column_name("waitingOnMe", "Waiting on me") == "columns.waitingOnMe(default=waitingOnMe)"
			and config.preset_name("status", "Status card") == "presets.status(default=status)"
			and config.template_name("commands", "tail", "Last 20 lines of the source") == "templates.commands.tail(default=tail)")
	check("an own name shows as it is", config.column_name("goal", "My goal") == "My goal")
end

do
	for _, shell in { "pwsh", "sh", "future" } do
		local configWithShell = config.read({ schema = config.SCHEMA, commandShell = shell }) :: config.Config
		assert(config.apply(configWithShell, "model", "@slow"))
		check("settings keep the configured command interpreter: " .. shell, config.encode(configWithShell).commandShell == shell)
	end
	check("editing old settings does not opt sh commands into a new interpreter", config.encode(sample()).commandShell == nil)
	local invalid = config.read({ schema = config.SCHEMA, commandShell = false }) :: config.Config
	check("an invalid interpreter never becomes an implicit legacy shell", config.encode(invalid).commandShell == false)
end

do
	local fresh = config.read({ schema = config.SCHEMA }) :: config.Config
	check("new sessions do not opt in to Writer or reminders", not fresh.autoTrack and not fresh.notifyForeground and not fresh.notifyBackground)
	local legacy = config.read({ schema = config.SCHEMA, autoTrack = true }) :: config.Config
	check("an existing Writer opt-in survives upgrade", legacy.autoTrack and legacy.trackingMode == "full")
	-- The host's JSON probe substitutes false for a dropped null mode.
	local invalid = config.read({ schema = config.SCHEMA, autoTrack = true, trackingMode = false }) :: config.Config
	check("an explicit null mode cannot revive legacy full tracking after saving settings",
		invalid.trackingMode == "basic" and not invalid.autoTrack and not config.encode(invalid).autoTrack)
	local malformed = config.read({ schema = config.SCHEMA, trackingMode = "future", autoTrack = true,
		notifyForeground = "true", notifyBackground = 1 }) :: config.Config
	check("unknown modes and malformed opt-ins cannot enable analysis or reminders", malformed.trackingMode == "basic"
		and not malformed.autoTrack and not malformed.notifyForeground and not malformed.notifyBackground)
	check("an action-only default does not turn on automatic tracking", config.apply(fresh, "trackingMode", "actions") and not fresh.autoTrack)
	assert(config.apply(fresh, "autoTrack", true) and config.apply(fresh, "notifyBackground", true))
	local encoded = config.encode(fresh)
	check("actions-only consent must not start a full preset in a pre-upgrade session", not encoded.autoTrack and encoded.autoTrackActions)
	local again = config.read(encoded) :: config.Config
	check("action-only tracking and system reminders round-trip independently", again.trackingMode == "actions"
		and again.autoTrack and not again.notifyForeground and again.notifyBackground)
	check("invalid changes leave the current opt-ins alone", not config.apply(again, "trackingMode", "all")
		and not config.apply(again, "notifyBackground", "false") and again.trackingMode == "actions" and again.notifyBackground)
	check("manual preset choice does not expand the automatic scope", config.apply(fresh, "trackingMode", "full")
		and not fresh.autoTrack and not config.encode(fresh).autoTrack)
	assert(config.apply(again, "trackingMode", "basic"))
	check("basic clears auto tracking even for old extensions", not config.encode(again).autoTrack and not config.apply(again, "autoTrack", true))
	check("returning to full requires a separate opt-in", config.apply(again, "trackingMode", "full") and not again.autoTrack)
end

local c = sample()
check("read fills column defaults", c.presets[1].columns[2].height == 3 and c.presets[1].columns[2].icon == "note")
check("unknown keys survive a write", (config.encode(c) :: any).futureKey.kept == true)

check("switch rows", config.apply(c, "autoTrack", true) and c.autoTrack == true)
check("number rows clamp", config.apply(c, "idle", 99999) and c.idleAfterMinutes == 1440)
check("retention defaults to 7 days", c.exitedRetentionDays == 7 and (config.encode(c) :: any).exitedRetentionDays == 7)
check("retention takes whole days, 0 to 365", config.apply(c, "exitedDays", 2.6) and c.exitedRetentionDays == 2
	and config.apply(c, "exitedDays", -1) and c.exitedRetentionDays == 0 and config.apply(c, "exitedDays", 999) and c.exitedRetentionDays == 365)
check("model row", config.apply(c, "model", "@slow:high") and c.writerModel == "@slow:high")
check("empty model is refused", not config.apply(c, "model", "") and c.writerModel == "@slow:high")
check("writer settings default when the file has none", c.writerFallbackModel == "" and c.writerHistoryTokens == 64000
	and c.writerRetries == 4 and c.writerRetryMinutes == 5 and c.writerRetryExponential == true)
check("a fallback is set", config.apply(c, "fallback", "@tiny") and c.writerFallbackModel == "@tiny"
	and (config.encode(c) :: any).writerFallbackModel == "@tiny")
check("None clears the fallback", config.apply(c, "fallback", "none") and c.writerFallbackModel == "")
check("the history limit is in thousands, 0 or at least 8K", config.apply(c, "historyK", 128) and c.writerHistoryTokens == 128000
	and config.apply(c, "historyK", 2) and c.writerHistoryTokens == 8000 and config.apply(c, "historyK", 0) and c.writerHistoryTokens == 0)
check("retry rows clamp", config.apply(c, "retries", 99) and c.writerRetries == 20 and config.apply(c, "retryMinutes", 0)
	and c.writerRetryMinutes == 1 and config.apply(c, "retryExp", false) and c.writerRetryExponential == false)

check("a prompt template fills the column's prompt", config.apply(c, "c:1:promptTemplate", "risks") and c.presets[1].columns[1].prompt == "Risks so far.")
check("method change", config.apply(c, "c:2:method", "command") and c.presets[1].columns[2].method == "command")
check("a command template fills the command", config.apply(c, "c:2:commandTemplate", "diff") and c.presets[1].columns[2].command == "git diff --stat")
check("bad method is refused", not config.apply(c, "c:2:method", "magic"))
check("unknown column index is refused", not config.apply(c, "c:9:label", "x"))

check("add a column", config.apply(c, "colAdd", true) and #c.presets[1].columns == 3 and c.presets[1].columns[3].id == "col")
check("add another gets a unique id", config.apply(c, "colAdd", true) and c.presets[1].columns[4].id == "col2")
check("move a column to a position", config.apply(c, "c:4:position", 3) and c.presets[1].columns[3].id == "col2")
check("move it back", config.apply(c, "c:3:position", 4) and c.presets[1].columns[4].id == "col2")
check("a position past the ends clamps", config.apply(c, "c:4:position", 99) == false
	and config.apply(c, "c:4:position", -3) and c.presets[1].columns[1].id == "col2"
	and config.apply(c, "c:1:position", 4) and c.presets[1].columns[4].id == "col2")
check("remove", config.apply(c, "c:4:remove", true) and #c.presets[1].columns == 3)

check("new preset copies the active one and becomes active", config.apply(c, "presetNew", true) and #c.presets == 2
	and c.activePreset == c.presets[2].id and #c.presets[2].columns == 3)
c.presets[2].columns[1].label = "Changed"
check("the copy is independent", c.presets[1].columns[1].label == "")
check("the copy is named after the original", c.presets[2].name == "presets.copy(name=presets.status(default=status))")
check("a new column has a name of its own", c.presets[1].columns[3].label == "columns.new")
check("rename the active preset", config.apply(c, "presetName", "Mine") and c.presets[2].name == "Mine")
check("renaming a column to its built-in name keeps it built in", config.apply(c, "c:1:label", "columns.goal(default=goal)")
	and c.presets[2].columns[1].label == "")
check("switch preset", config.apply(c, "preset", "status") and c.activePreset == "status")
check("unknown preset is refused", not config.apply(c, "preset", "nope"))
check("delete the active preset", config.apply(c, "presetDelete", true) and #c.presets == 1 and c.activePreset == c.presets[1].id)
check("the last preset cannot be deleted", not config.apply(c, "presetDelete", true))

local encoded: any = config.encode(c)
check("encode writes the schema and presets", encoded.schema == config.SCHEMA and #encoded.presets == 1 and encoded.presets[1].columns[1].id ~= nil)

if failures > 0 then
	error(failures .. " test(s) failed")
end
print("all passed")
