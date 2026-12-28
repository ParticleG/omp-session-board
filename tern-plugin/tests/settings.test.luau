--!strict
require("./i18n_stub")
local config = require("../config")
local settings = require("../settings")
local prefs = require("../settingsui")
local release = require("../release")

local state = settings.new()
local cfg = config.read({
	schema = config.SCHEMA,
	presets = {
		{ id = "one:二", columns = { { id = "goal:a" }, { id = "next" }, { id = "more" } } },
		{ id = "two", columns = { { id = "goal:a" } } },
	},
}) :: config.Config
local info: release.Info = { version = "1.0", checking = false, prefs = release.prefs(nil), omp = { state = "ours" } }
local function model(): any
	return settings.model(cfg, { roles = { { id = "@smol", model = "writer" } }, models = { "other" } },
		state, "board", info, 1, { settings_view = "page", open_how = "beside" })
end

local function row(data: any, page: string, label: string): string
	for _, p in data.pages do
		if p.id == page then
			for _, section in p.sections do
				for _, r in section.rows do
					if r.label == label then
						return r.id
					end
				end
			end
		end
	end
	error("missing setting: " .. label)
end

local function event(id: string, text: string, kind: string?): settings.Outcome
	return settings.event(state, cfg, { key = "pref-" .. id, ev = kind or "apply", value = text })
end

local before = model()
local widthRow = row(before, "general", "settings.card_width.label")
for _, mode in { "compact", "standard", "wide", "custom" } do
	local pick = event(widthRow, mode)
	assert(pick.kind == "apply" and pick.value == mode)
end
assert(event(widthRow, "unknown").kind == "none")
local custom = settings.model(nil, { roles = {}, models = {} }, state, "board", info, 1,
	{ settings_view = "page", open_how = "beside", card_mode = "custom", card_px = 473 })
local pxRow = row(custom, "general", "settings.card_width.pixels")
for _, n in { 320, 473, 720 } do
	local change = event(pxRow, tostring(n))
	assert(change.kind == "apply" and change.value == n)
end
for _, invalid in { "319", "720.5", "721", "480px" } do
	assert(event(pxRow, invalid).kind == "none")
end
local resetWidth = event(widthRow, "", "reset")
assert(resetWidth.kind == "apply" and resetWidth.value == nil)
local native = row(before, "tracking", "tracking.native")
local disabled = event(native, "false")
assert(disabled.kind == "apply" and disabled.row == "native" and disabled.value == false and not cfg.autoTrack)
assert(event(native, "maybe").kind == "none")
local semantic = row(before, "tracking", "tracking.semantic")
local optIn = event(semantic, "true")
assert(optIn.kind == "apply" and optIn.row == "semantic" and optIn.value == true and not cfg.autoTrack)
assert(event(semantic, "maybe").kind == "none")
local resetSemantic = event(semantic, "", "reset")
assert(resetSemantic.kind == "apply" and resetSemantic.value == nil)
local move = row(before, "order", "columns.goal:a(default=goal:a)")
local prompt = row(before, "col:goal:a", "settings.column.prompt.label")
local remove = row(before, "col:goal:a", "settings.column.remove")
local delete = row(before, "preset", "settings.preset.delete")
event("page", "col:goal:a", "page")
local moveGoal = event(move, "1")
assert(moveGoal.kind == "apply" and config.apply(cfg, moveGoal.row, moveGoal.value))
local again = event(move, "1")
assert(again.kind == "apply" and config.apply(cfg, again.row, again.value))
assert(cfg.presets[1].columns[3].id == "goal:a", "two queued moves use the current Host position")
local up = event(move, "-1")
assert(up.kind == "apply" and config.apply(cfg, up.row, up.value))
local moved = model()
assert(moved.page == "col:goal:a" and row(moved, moved.page, "settings.column.prompt.label") == prompt)
local edit = event(prompt, "  中文\n第 2 行  ")
assert(edit.kind == "apply" and config.apply(cfg, edit.row, edit.value))
assert(cfg.presets[1].columns[2].prompt == "中文\n第 2 行" and cfg.presets[1].columns[1].prompt == "")
assert(config.apply(cfg, "preset", "two"))
assert(event(move, "1").kind == "none", "a hidden preset must not reorder a different preset's columns")
assert(event(delete, "confirm").kind == "none" and event(remove, "confirm").kind == "none" and event(prompt, "stale").kind == "none")
assert(config.apply(cfg, "c:1:remove", true))
assert(model().page == "preset")

local selector = event("modelCustom", "  provider/model:high  ")
assert(selector.kind == "apply" and selector.row == "model" and selector.value == "provider/model:high")
local fallback = event("fallbackCustom", " ")
assert(fallback.kind == "apply" and fallback.row == "fallback" and fallback.value == "")
local off = event("keepExited", "false")
assert(off.kind == "apply" and off.value == false)
local reset = event("keepExited", "", "reset")
assert(reset.kind == "apply" and reset.value == nil)
local zero = event("exitedDays", "0")
assert(zero.kind == "apply" and zero.value == 0)
assert(event("exitedDays", "3.5").kind == "none" and event("keepExited", "off").kind == "none")
assert(event("close", "", "close").kind == "close")

-- Record the actual bundle operations, delaying delivery of sends to the
-- service so refreshes and user input can interleave deterministically.
local log: { [string]: { { any } } } = {}
local ui: any = setmetatable({}, {
	__index = function(_, op: string)
		return function(...: any)
			local calls = log[op]
			if not calls then
				calls = {}
				log[op] = calls
			end
			table.insert(calls, { ... })
		end
	end,
})
local function input(key: string, verb: string, value: string)
	prefs.event(ui, { key = "pref-" .. key, ev = verb, value = value } :: any)
end
local function click(key: string)
	input(key, "click", "")
end
local function deliver()
	local call = table.remove(log.send, 1)
	assert(call, "missing settings submission")
	local out = settings.event(state, cfg, { key = call[1], ev = call[2], value = call[3] })
	if out.kind == "apply" then
		assert(config.apply(cfg, out.row, out.value))
	end
end
local function field(id: string): string
	for i = #log.field, 1, -1 do
		local call = log.field[i]
		if call[1] == "pref-input-" .. id then
			return call[2]
		end
	end
	error("missing field " .. id)
end

event("page", "general", "page")
prefs.update(ui, model(), "page")

-- Search the option descriptions, not just the setting name. Changes to
-- the default and either reminder must not opt any sessions into analysis.
input("search", "input", "TRACKING.ACTIONS_DETAIL")
input("search", "shortcut", "result")
input("pick-3-trackingMode", "shortcut", "prev")
deliver()
local selectedMode = cfg.trackingMode
assert(selectedMode == "actions" and not cfg.autoTrack)
assert(event("trackingMode", "unknown").kind == "none")
assert(event("notifyForeground", "1").kind == "none")
local clearMode = event("trackingMode", "", "reset")
assert(clearMode.kind == "apply" and clearMode.row == "trackingMode" and clearMode.value == nil)
click("nav-tracking")
deliver()
assert(model().page == "tracking")
prefs.update(ui, model(), "window")
click("action-notifyForeground")
deliver()
assert(cfg.notifyForeground and not cfg.notifyBackground and not cfg.autoTrack)
prefs.update(ui, model(), "window")
click("action-notifyBackground")
click("action-notifyForeground")
deliver()
deliver()
assert(not cfg.notifyForeground and cfg.notifyBackground and not cfg.autoTrack)

-- The other board changes the default before our Actions-only click arrives.
click("action-autoTrack")
assert(config.apply(cfg, "trackingMode", "full"))
deliver()
assert(not cfg.autoTrack and event("autoTrack", "true").kind == "none")
prefs.update(ui, model(), "window")
click("action-autoTrack")
deliver()
assert(config.encode(cfg).autoTrack)
prefs.update(ui, model(), "window")
click("action-autoTrack")
assert(config.apply(cfg, "trackingMode", "actions"))
deliver()
assert(not cfg.autoTrack, "turning off tracking must still work after a scope change")
prefs.update(ui, model(), "window")
click("action-autoTrack")
deliver()
assert(cfg.autoTrack and config.encode(cfg).autoTrackActions)
click("pick-1-trackingMode")
deliver()
assert(cfg.trackingMode == "basic" and not cfg.autoTrack)
prefs.update(ui, model(), "window")
click("action-autoTrack")
assert(#log.send == 0, "basic mode must not offer automatic analysis")

-- A refresh while another page is active must keep the local model selector
-- draft. An explicit pick from the shared analysis model menu replaces it.
click("nav-writer")
deliver()
input("input-modelCustom", "input", "custom draft")
click("nav-tracking")
deliver()
local refreshed = model()
refreshed.source, refreshed.analyzed, refreshed.total, refreshed.saveState = "studio", 2, 3, "saved"
prefs.update(ui, refreshed, "page")
click("nav-writer")
deliver()
assert(field("modelCustom") == "custom draft")
click("nav-tracking")
deliver()
click("action-analysisModel")
input("action-analysisModel", "menu", "2")
deliver()
prefs.update(ui, model(), "page")
click("nav-writer")
deliver()
assert(cfg.writerModel == "other" and field("modelCustom") == "other")
click("nav-general")
deliver()
prefs.update(ui, model(), "page")
click("more-idle")
click("less-idle")
prefs.update(ui, model(), "page") -- an old 30 is not the second receipt
deliver()
assert(cfg.idleAfterMinutes == 35)
prefs.update(ui, model(), "page")
assert(field("idle") == "30", "the first receipt overwrote the second edit")
input("input-idle", "input", "42")
local writes = #log.field
deliver()
assert(cfg.idleAfterMinutes == 30)
prefs.update(ui, model(), "page")
assert(#log.field == writes, "a receipt rewrote the native draft")
click("apply-idle")
click("more-idle")
deliver()
deliver()
prefs.update(ui, model(), "page") -- coalesced receipts
assert(cfg.idleAfterMinutes == 47 and field("idle") == "47")
assert(config.apply(cfg, "idle", 50))
prefs.update(ui, model(), "page")
assert(field("idle") == "50", "a retired submission masked a later change")

assert(config.apply(cfg, "colAdd", true))
event("page", "col:col", "page")
local added = model()
local newPrompt = row(added, "col:col", "settings.column.prompt.label")
local newRemove = row(added, "col:col", "settings.column.remove")
prefs.update(ui, added, "window")
input("input-" .. newPrompt, "input", "保留\n草稿")
input("search", "input", "no matches")
prefs.update(ui, model(), "window")
click("clear")
assert(field(newPrompt) == "保留\n草稿")
click("nav-general")
deliver()
click("nav-col:col")
deliver()
prefs.update(ui, model(), "window")
assert(field(newPrompt) == "保留\n草稿")
assert(event(newRemove, "").kind == "none")
click("action-" .. newRemove)
input("action-" .. newRemove, "confirm", "cancel")
assert(#log.send == 0)
click("action-" .. newRemove)
input("action-" .. newRemove, "confirm", "confirm")
deliver()
assert(#cfg.presets[2].columns == 0)
-- No intervening model: the replacement already has the same config id.
assert(config.apply(cfg, "colAdd", true))
local replacement = model()
prefs.update(ui, replacement, "window")
assert(field(row(replacement, "col:col", "settings.column.prompt.label")) == "")
assert(event(newRemove, "confirm").kind == "none" and event(newPrompt, "stale").kind == "none")

assert(config.apply(cfg, "presetNew", true))
event("page", "preset", "page")
local copy = model()
local name = row(copy, "preset", "settings.preset.name")
local drop = row(copy, "preset", "settings.preset.delete")
prefs.update(ui, copy, "page")
input("input-" .. name, "input", "Deleted copy")
assert(event(drop, "").kind == "none")
click("action-" .. drop)
input("action-" .. drop, "confirm", "confirm")
deliver()
assert(config.apply(cfg, "presetNew", true))
local fresh = model()
prefs.update(ui, fresh, "page")
assert(field(row(fresh, "preset", "settings.preset.name")) == cfg.presets[3].name)
assert(event(drop, "confirm").kind == "none" and event(name, "stale").kind == "none")
print("ok   settings: draft receipts, dynamic identity, confirmations, moves and resets")

-- Switch from the normal update controls to a paired build, then deliver
-- stale clicks. Only a confirmed missing registration should allow Link.
event("page", "updates", "page")
info.pending = { label = "v2.0.0", ref = "v2.0.0" }
prefs.update(ui, model(), "page")
info.paired = true
info.omp = { state = "unlinked", detail = "omp plugin link '/test path/omp-extension'" }
local paired = model()
local link = row(paired, "updates", "settings.updates.link")
for _, page in paired.pages do
	if page.id == "updates" then
		for _, section in page.sections do
			for _, r in section.rows do
				if r.id == link then
					assert(r.hint == "link.status.unlinked(command=omp plugin link '/test path/omp-extension')")
				else
					assert(r.control.k == "keys" and r.hint == "updates.status.paired", "preview exposed an update control")
				end
			end
		end
	end
end
prefs.update(ui, paired, "page")
click("action-u:check")
click("action-u:install")
click("action-u:auto")
assert(#log.send == 0, "stale update controls survived in a paired build")
click("action-" .. link)
local sent = assert(table.remove(log.send, 1))
local request = settings.event(state, cfg, { key = sent[1], ev = sent[2], value = sent[3] })
assert(request.kind == "apply" and request.row == "u:link" and request.value == true)
for _, status in { "elsewhere", "off", "ours", "failed", "unknown", "missing" } do
	info.omp = { state = status }
	prefs.update(ui, model(), "page")
	click("action-" .. link)
	assert(#log.send == 0, "unexpected Link action: " .. status)
end
info.omp = { state = "elsewhere", path = "/src/board", posix_link = true }
prefs.update(ui, model(), "page")
click("action-" .. link)
assert(#log.send == 0, "paired POSIX must not replace an existing link")
info.paired = false
prefs.update(ui, model(), "page")
assert(#log.send == 0, "showing a different POSIX link must not redirect it")
click("action-" .. link)
local redirect = assert(table.remove(log.send, 1))
local action = settings.event(state, cfg, { key = redirect[1], ev = redirect[2], value = redirect[3] })
assert(action.kind == "apply" and action.row == "u:link" and action.value == true)
info.omp = { state = "elsewhere", path = "C:\\board" }
prefs.update(ui, model(), "page")
click("action-" .. link)
assert(#log.send == 0, "Windows must not redirect a junction")
print("ok   settings: paired builds, missing registration and explicit POSIX relink")
