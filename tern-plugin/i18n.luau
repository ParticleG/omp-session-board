--!strict
-- The board's words. Inside Tern this is `tern.i18n`: catalogs from locales/
-- (en.toml, zh-Hans.toml), the host's language, ICU messages. Every module
-- asks here, never `tern.i18n` directly, so the plain-luau tests can install a
-- stand-in with `use` (tests/i18n_stub.luau): they assert keys and arguments,
-- and the catalog test (omp-extension/test/catalog.test.ts) checks that every
-- key they name exists in each catalog.

local i18n = {}

-- String, number or boolean values; typed loosely so table literals pass as they are.
export type Args = { [string]: any }

type Api = {
	t: (key: string, args: Args?) -> string,
	ago: (unix_secs: number, opts: { now: number?, form: string? }?) -> string,
	number: (n: number, opts: { decimals: number?, percent: boolean?, bytes: boolean? }?) -> string,
	list: (items: { string }, opts: { style: string? }?) -> string,
}

local api: Api? = nil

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

-- A message from the catalogs; a key no catalog has comes back as `args.default`, else the key.
function i18n.t(key: string, args: Args?): string
	return get().t(key, args)
end

-- A duration: "42s", "5m", "3h", "2d" in English.
function i18n.age(seconds: number, now: number): string
	if seconds < 5 then
		return i18n.t("time.now")
	elseif seconds < 60 then
		return i18n.t("time.seconds", { count = math.floor(seconds) })
	end
	return get().ago(now - seconds, { now = now })
end

-- How long ago Unix time `at` was: "just now", "5m ago" in English.
function i18n.ago(at: number, now: number): string
	if now - at < 60 then
		return i18n.t("time.just_now")
	end
	return i18n.t("time.ago", { age = get().ago(at, { now = now }) })
end

function i18n.number(n: number, decimals: number?): string
	return get().number(n, { decimals = decimals })
end

-- "a, b and c" in English.
function i18n.list(items: { string }, style: string?): string
	return get().list(items, { style = style })
end

return i18n
