--!strict
-- The board's words. Inside Tern this is `tern.i18n`: catalogs from locales/
-- (en.toml, zh-Hans.toml), ICU messages, in Tern's language unless the user
-- picked one for the board (Settings › General › Language, kept in tern.kv
-- `language`; every call then names it as `locale`). Every module asks here,
-- never `tern.i18n` directly, so the plain-luau tests can install a stand-in
-- with `use` (tests/i18n_stub.luau): they assert keys and arguments, and the
-- catalog test (omp-extension/test/catalog.test.ts) checks that every key
-- they name exists in each catalog.

local i18n = {}

-- String, number or boolean values; typed loosely so table literals pass as they are.
export type Args = { [string]: any }

type Api = {
	t: (key: string, args: Args?) -> string,
	ago: (unix_secs: number, opts: { now: number?, form: string?, locale: string? }?) -> string,
	number: (n: number, opts: { decimals: number?, percent: boolean?, bytes: boolean?, locale: string? }?) -> string,
	list: (items: { string }, opts: { style: string?, locale: string? }?) -> string,
	locale: () -> string,
	locales: () -> { string },
}

local api: Api? = nil
-- The language the user picked for the board; nil follows Tern.
local chosen: string? = nil

-- Replaces `tern.i18n`: tests only.
function i18n.use(stand_in: Api)
	api = stand_in
end

local function get(): Api
	if api == nil then
		api = tern.i18n :: any
	end
	return api :: Api
end

-- The languages the board ships: a catalog for each.
function i18n.languages(): { string }
	return get().locales()
end

-- Tern's language.
function i18n.tern_locale(): string
	return get().locale()
end

-- The language the user picked, or nil when the board follows Tern.
function i18n.language(): string?
	return chosen
end

-- Picks the board's language: a tag the board ships, else (nil, or one it does not) Tern's. Returns the pick.
function i18n.set_language(tag: any): string?
	chosen = nil
	if type(tag) == "string" then
		for _, l in i18n.languages() do
			if l == tag then
				chosen = tag
			end
		end
	end
	return chosen
end

-- `args` naming the picked language, unless they name one themselves.
local function localized(args: Args?): Args?
	if chosen == nil or (args and args.locale ~= nil) then
		return args
	end
	local out: Args = if args then table.clone(args) else {}
	out.locale = chosen
	return out
end

-- A message from the catalogs; a key no catalog has comes back as `args.default`, else the key.
function i18n.t(key: string, args: Args?): string
	return get().t(key, localized(args))
end

-- A duration: "42s", "5m", "3h", "2d" in English.
function i18n.age(seconds: number, now: number): string
	if seconds < 5 then
		return i18n.t("time.now")
	elseif seconds < 60 then
		return i18n.t("time.seconds", { count = math.floor(seconds) })
	end
	return get().ago(now - seconds, { now = now, locale = chosen })
end

-- How long ago Unix time `at` was: "just now", "5m ago" in English.
function i18n.ago(at: number, now: number): string
	if now - at < 60 then
		return i18n.t("time.just_now")
	end
	return i18n.t("time.ago", { age = get().ago(at, { now = now, locale = chosen }) })
end

function i18n.number(n: number, decimals: number?): string
	return get().number(n, { decimals = decimals, locale = chosen })
end

-- "a, b and c" in English.
function i18n.list(items: { string }, style: string?): string
	return get().list(items, { style = style, locale = chosen })
end

return i18n
