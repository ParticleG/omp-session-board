--!strict
local width = require("../cardwidth")
local settings = require("../settings")

local state = settings.new()
local function change(row: string, value: any): settings.Outcome
	return settings.event(state, nil, { ev = "change", item = row, value = value })
end

local localPrefs: { [string]: any } = {}
local function get(key: string): any return localPrefs[key] end
local function other(key: string): any return if key == "card_width" then "compact" else nil end
local function selectMode(mode: string?, expected: number)
	local event = change("cardWidth", mode)
	assert(event.kind == "apply" and event.row == "cardWidth")
	localPrefs.card_width = event.value
	local px, saved = width.read(get)
	assert(px == expected and saved == (mode or "standard"))
end

selectMode("compact", 360)
selectMode("standard", 480)
selectMode("wide", 560)
selectMode("custom", 480)
for _, n in { 320, 720, 473 } do
	local event = change("cardCustom", n)
	assert(event.kind == "apply" and event.row == "cardCustom")
	localPrefs.card_custom = event.value
	assert(width.read(get) == n and width.read(other) == 360, "another client's width must stay independent")
end
selectMode(nil, 480)
selectMode("custom", 473)
local reset = change("cardCustom", nil)
assert(reset.kind == "apply" and reset.value == nil)
localPrefs.card_custom = reset.value
assert(width.read(get) == 480)

local invalid: { any } = { 319, 473.5, 721, "480px", false }
for _, bad in invalid do
	assert(change("cardCustom", bad).kind == "none")
	localPrefs.card_custom = bad
	local pixels, mode = width.read(get)
	assert(pixels == 480 and mode == "custom", "invalid saved pixels must still be editable")
end
assert(change("cardWidth", "invalid").kind == "none")
localPrefs.card_width = "invalid"
local px, mode = width.read(get)
assert(px == 480 and mode == "standard")
assert(width.read(function() error("KV is unreadable") end) == 480)
print("all passed")
