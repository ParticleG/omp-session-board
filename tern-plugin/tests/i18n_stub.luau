--!strict
-- A stand-in for tern.i18n under the plain luau CLI: a message comes back as
-- its key and sorted arguments, `key(a=1, b=x)`, so tests assert which message
-- the code picked and with what. Requiring this module installs it.

local i18n = require("../i18n")

local function t(key: string, args: i18n.Args?): string
	if args == nil then
		return key
	end
	local parts: { string } = {}
	for k, v in args :: i18n.Args do
		table.insert(parts, k .. "=" .. tostring(v))
	end
	if #parts == 0 then
		return key
	end
	table.sort(parts)
	return key .. "(" .. table.concat(parts, ", ") .. ")"
end

i18n.use({
	t = t,
	ago = function(unix_secs: number, opts: { now: number?, form: string? }?): string
		local now = if opts and opts.now then opts.now else os.time()
		return "ago:" .. tostring(now - unix_secs)
	end,
	number = function(n: number): string
		return tostring(n)
	end,
	list = function(items: { string }): string
		return table.concat(items, ", ")
	end,
})

return i18n
