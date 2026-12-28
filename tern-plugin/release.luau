--!strict
-- Updates, without I/O so tests run under the plain `luau` CLI: versions, when
-- a check is due, what `git ls-remote` says is newer, and what the board says
-- about it. update.luau runs git and `tern plugin install`; extension.luau has
-- omp load the extension this plugin ships.

local i18n = require("./i18n")

local release = {}

export type Interval = { id: string, label: string, hours: number? }

local intervals = {
	{ id = "1h", key = "updates.interval.hourly", hours = 1 },
	{ id = "6h", key = "updates.interval.six_hours", hours = 6 },
	{ id = "1d", key = "updates.interval.daily", hours = 24 },
	{ id = "1w", key = "updates.interval.weekly", hours = 24 * 7 },
	{ id = "off", key = "updates.interval.off", hours = nil },
} :: { { id: string, key: string, hours: number? } }
release.DEFAULT_INTERVAL = "6h"

-- "release": the newest version tag (vX.Y.Z), the one each GitHub release
-- carries; "main": the newest commit on main, released or not.
function release.channels(): { { value: string, label: string, detail: string } }
	return {
		{ value = "release", label = i18n.t("updates.channel.release"), detail = i18n.t("updates.channel.release_detail") },
		{ value = "main", label = i18n.t("updates.channel.main"), detail = i18n.t("updates.channel.main_detail") },
	}
end

-- The user's update settings (tern.kv `updates`).
export type Prefs = { every: string, channel: string, auto: boolean }

-- An update a check found: `ref` is what git clones (a tag, or main), `sha`
-- the commit when the check knows it (main's tip).
export type Pending = { label: string, ref: string, version: string?, sha: string? }

-- How the last check or install went. `reason`: "up_to_date", "available",
-- "updated", "check_failed" or "install_failed"; `version` names the update.
export type Outcome = { ok: boolean, at: number, reason: string, detail: string?, version: string? }

-- Whether omp loads the extension this plugin ships (extension.luau): "ours";
-- "off" (ours, turned off in omp); "elsewhere" (another folder's, `path`);
-- "removed" (this plugin linked it and it was uninstalled since); "missing"
-- (linking now); "unlinked" (`detail` is the manual registration command);
-- "failed" (`detail` says why); "unknown" (not looked yet).
export type OmpLink = { state: string, path: string?, detail: string?, posix_link: boolean?, retry: boolean? }

-- Everything the board shows about updates.
export type Info = {
	-- The installed version (plugin.toml), and commit when known.
	version: string,
	sha: string?,
	paired: boolean?,
	-- The git checkout this copy runs from (`tern plugin link`); nil for a copy
	-- `tern plugin install` made, the only kind the board updates itself.
	checkout: string?,
	prefs: Prefs,
	checked_at: number?,
	checking: boolean,
	pending: Pending?,
	-- The label of the update being installed.
	installing: string?,
	outcome: Outcome?,
	omp: OmpLink,
}

local function interval_for(id: string): { id: string, key: string, hours: number? }
	for _, i in intervals do
		if i.id == id then
			return i
		end
	end
	return interval_for(release.DEFAULT_INTERVAL)
end

local function localized_interval(i: { id: string, key: string, hours: number? }): Interval
	return { id = i.id, label = i18n.t(i.key), hours = i.hours }
end

function release.interval(id: string): Interval
	return localized_interval(interval_for(id))
end

function release.intervals(): { Interval }
	local choices: { Interval } = {}
	for _, i in intervals do
		table.insert(choices, localized_interval(i))
	end
	return choices
end

function release.prefs(raw: any): Prefs
	local t: { [string]: any } = if type(raw) == "table" then raw else {}
	local every = if type(t.every) == "string" then t.every else release.DEFAULT_INTERVAL
	return {
		every = interval_for(every).id,
		channel = if t.channel == "main" then "main" else "release",
		auto = t.auto == true,
	}
end

-- "1.2.3" (a leading "v" allowed) as numbers; nil for anything else, pre-releases included.
function release.parse(v: string): { number }?
	local a, b, c = string.match(v, "^v?(%d+)%.(%d+)%.(%d+)$")
	if not a then
		return nil
	end
	return { tonumber(a) :: number, tonumber(b) :: number, tonumber(c) :: number }
end

-- Whether version `a` is newer than `b`; any release is newer than an unreadable `b`.
function release.newer(a: string, b: string): boolean
	local x = release.parse(a)
	if not x then
		return false
	end
	local y = release.parse(b)
	if not y then
		return true
	end
	for i = 1, 3 do
		if x[i] ~= y[i] then
			return x[i] > y[i]
		end
	end
	return false
end

-- The newest release in `git ls-remote --tags --refs` output, when newer than `installed`.
function release.from_tags(out: string, installed: string): Pending?
	local best: string? = nil
	for line in string.gmatch(out, "[^\n]+") do
		local tag = string.match(line, "refs/tags/(v%d+%.%d+%.%d+)%s*$")
		if tag and (best == nil or release.newer(tag, best :: string)) then
			best = tag
		end
	end
	if best and release.newer(best, installed) then
		return { label = best, ref = best, version = string.sub(best, 2), sha = nil }
	end
	return nil
end

-- main's tip in `git ls-remote <url> refs/heads/main` output (nil when the
-- output has none), and the update to it unless `installed` is that commit.
function release.from_head(out: string, installed: string?): (string?, Pending?)
	local sha = string.match("\n" .. out, "\n(%x+)%s+refs/heads/main")
	if not sha then
		return nil, nil
	end
	if sha == installed then
		return sha, nil
	end
	return sha, { label = "main @" .. string.sub(sha, 1, 7), ref = "main", version = nil, sha = sha }
end

-- Whether an automatic check is due.
function release.due(prefs: Prefs, checked: number?, now: number): boolean
	local hours = interval_for(prefs.every).hours
	if hours == nil then
		return false
	end
	return checked == nil or now - checked >= hours * 3600
end

-- The installed copy as the board names it: "v0.4.0", with its commit when known.
function release.installed(info: Info): string
	local version = if info.sha
		then i18n.t("updates.installed.commit", { version = info.version, commit = string.sub(info.sha, 1, 7) })
		else i18n.t("updates.installed.version", { version = info.version })
	return if info.paired then i18n.t("updates.installed.paired", { version = version }) else version
end

export type Offer = { label: string, busy: boolean, title: string }

-- What the board's head offers: an update to install, or the one being installed.
function release.offer(info: Info): Offer?
	if info.paired then
		return nil
	elseif info.installing then
		return {
			label = i18n.t("updates.updating", { version = info.installing }),
			busy = true,
			title = i18n.t("updates.offer.installing", { version = info.installing }),
		}
	end
	local p = info.pending
	if p and not info.checkout then
		return {
			label = i18n.t("updates.offer.label", { version = p.label }),
			busy = false,
			title = i18n.t("updates.offer.available", { version = p.label, installed = release.installed(info) }),
		}
	end
	return nil
end

-- The Updates page's status line.
function release.status(info: Info, now: number): string
	if info.paired then
		return i18n.t("updates.status.paired")
	elseif info.installing then
		return i18n.t("updates.updating", { version = info.installing })
	elseif info.checking then
		return i18n.t("updates.status.checking")
	end
	local o = info.outcome
	if o and o.reason == "install_failed" then
		return i18n.t("updates.status.install_failed", {
			version = o.version or "?", when = i18n.ago(o.at, now), detail = o.detail or i18n.t("updates.error.unknown"),
		})
	end
	local p = info.pending
	if p then
		if info.checkout then
			return i18n.t("updates.status.checkout", { version = p.label, path = info.checkout, command = "git pull" })
		end
		return i18n.t("updates.status.available", { version = p.label, installed = release.installed(info) })
	end
	if o and o.reason == "check_failed" then
		return i18n.t("updates.status.check_failed", {
			when = i18n.ago(o.at, now), detail = o.detail or i18n.t("updates.error.unknown"),
		})
	elseif o and o.reason == "updated" then
		return i18n.t("updates.status.updated", { version = o.version or release.installed(info), when = i18n.ago(o.at, now) })
	end
	if info.checked_at then
		return i18n.t("updates.status.checked", { when = i18n.ago(info.checked_at, now) })
	end
	return if interval_for(info.prefs.every).hours then i18n.t("updates.status.unchecked") else i18n.t("updates.status.off")
end

-- For display only. PowerShell also recognizes curly single quotes as
-- delimiters; doubling the actual character preserves it in the path.
function release.link_command(dir: string, windows: boolean): string
	if windows then
		for _, quote in { "'", "‘", "’", "‚", "‛" } do
			dir = string.gsub(dir, quote, quote .. quote)
		end
	else
		dir = string.gsub(dir, "'", "'\\''")
	end
	return "omp plugin link '" .. dir .. "'"
end

-- Only regular POSIX installs let the user redirect a known symlink.
function release.omp_can_link(link: OmpLink, paired: boolean?): boolean
	return link.state == "unlinked"
		or (not paired and (link.state == "removed" or (link.state == "failed" and link.retry == true)
			or (link.state == "elsewhere" and link.posix_link == true)))
end

-- What the omp extension row says.
function release.omp_status(link: OmpLink, paired: boolean?): string
	local s = link.state
	if s == "ours" then
		return i18n.t(if paired then "link.status.paired" else "link.status.ours")
	elseif s == "off" then
		return i18n.t("link.status.off")
	elseif s == "elsewhere" then
		local path = link.path or i18n.t("link.other_folder")
		-- POSIX records whether the entry is a symlink. Windows leaves that
		-- field unset and can recheck registration without reloading.
		if link.posix_link == false then return i18n.t("link.status.standalone", { path = path }) end
		if link.posix_link == nil then return i18n.t("link.status.independent", { path = path }) end
		return i18n.t("link.status.elsewhere", { path = path })
	elseif s == "removed" then
		return i18n.t("link.status.removed")
	elseif s == "unlinked" then
		return i18n.t("link.status.unlinked", { command = link.detail })
	elseif s == "failed" then
		return i18n.t("link.status.failed", { detail = link.detail or i18n.t("updates.error.unknown") })
	elseif s == "missing" then
		return i18n.t("link.status.missing")
	end
	return i18n.t("link.status.unknown")
end

return release
