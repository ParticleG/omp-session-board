--!strict
local width = require("../cardwidth")

-- Bundle control events are covered in settings.test.luau. Each client
-- still reads and validates the persisted width independently.
local localPrefs: { [string]: any } = {}
local function get(key: string): any return localPrefs[key] end
local function other(key: string): any return if key == "card_width" then "compact" else nil end
local function selectMode(mode: string?, expected: number)
	localPrefs.card_width = mode
	local px, saved = width.read(get)
	assert(px == expected and saved == (mode or "standard"))
end

selectMode("compact", 360)
selectMode("standard", 480)
selectMode("wide", 560)
selectMode("custom", 480)
for _, n in { 320, 720, 473 } do
	localPrefs.card_custom = n
	assert(width.read(get) == n and width.read(other) == 360, "another client's width must stay independent")
end
selectMode(nil, 480)
selectMode("custom", 473)
localPrefs.card_custom = nil
assert(width.read(get) == 480)

local invalid: { any } = { 319, 473.5, 721, "480px", false }
for _, bad in invalid do
	localPrefs.card_custom = bad
	local pixels, mode = width.read(get)
	assert(pixels == 480 and mode == "custom", "invalid saved pixels must still be editable")
end
localPrefs.card_width = "invalid"
local px, mode = width.read(get)
assert(px == 480 and mode == "standard")
assert(width.read(function() error("KV is unreadable") end) == 480)
print("all passed")
