--!strict
-- The local board edits these keys; each window reads its own machine's KV,
-- even when the widget is showing a remote host's sessions.
local width = {
	presets = { compact = 360, standard = 480, wide = 560 } :: { [string]: number },
	min = 320, max = 720,
}

function width.valid(n: any): boolean
	return type(n) == "number" and n >= width.min and n <= width.max and n % 1 == 0
end

function width.mode(value: any): string
	return if value == "custom" or (type(value) == "string" and width.presets[value]) then value else "standard"
end

function width.read(get: (string) -> any): (number, string)
	local ok, choice = pcall(get, "card_width")
	local mode = if ok then width.mode(choice) else "standard"
	if mode == "custom" then
		local saved, n = pcall(get, "card_custom")
		return if saved and width.valid(n) then n else width.presets.standard, mode
	end
	return width.presets[mode], mode
end

return width
