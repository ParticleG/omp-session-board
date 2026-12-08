--!strict
-- Updates, without I/O so tests run under the plain `luau` CLI: versions, when
-- a check is due, what `git ls-remote` says is newer, and what the board says
-- about it. update.luau runs git and `tern plugin install`; extension.luau has
-- omp load the extension this plugin ships.

local board = require("./board")

local release = {}

export type Interval = { id: string, label: string, hours: number? }

release.INTERVALS = {
	{ id = "1h", label = "Hourly", hours = 1 },
	{ id = "6h", label = "Every 6 hours", hours = 6 },
	{ id = "1d", label = "Daily", hours = 24 },
	{ id = "1w", label = "Weekly", hours = 24 * 7 },
	{ id = "off", label = "Off", hours = nil },
} :: { Interval }
release.DEFAULT_INTERVAL = "6h"

-- "release": the newest version tag (vX.Y.Z), the one each GitHub release
-- carries; "main": the newest commit on main, released or not.
release.CHANNELS = {
	{ value = "release", label = "Releases", detail = "The newest vX.Y.Z release" },
	{ value = "main", label = "Latest commit", detail = "The newest commit on main, released or not" },
}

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
-- (not set up yet); "failed" (`detail` says why); "unknown" (not looked yet).
export type OmpLink = { state: string, path: string?, detail: string? }

-- Everything the board shows about updates.
export type Info = {
	-- The installed version (plugin.toml), and commit when known.
	version: string,
	sha: string?,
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

function release.interval(id: string): Interval
	for _, i in release.INTERVALS do
		if i.id == id then
			return i
		end
	end
	return release.interval(release.DEFAULT_INTERVAL)
end

function release.prefs(raw: any): Prefs
	local t: { [string]: any } = if type(raw) == "table" then raw else {}
	local every = if type(t.every) == "string" then t.every else release.DEFAULT_INTERVAL
	return {
		every = release.interval(every).id,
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
	local hours = release.interval(prefs.every).hours
	if hours == nil then
		return false
	end
	return checked == nil or now - checked >= hours * 3600
end

-- The installed copy as the board names it: "v0.4.0", with its commit when known.
function release.installed(info: Info): string
	local v = "v" .. info.version
	return if info.sha then v .. " (" .. string.sub(info.sha, 1, 7) .. ")" else v
end

export type Offer = { label: string, busy: boolean, title: string }

-- What the board's head offers: an update to install, or the one being installed.
function release.offer(info: Info): Offer?
	if info.installing then
		return {
			label = "Updating to " .. info.installing .. "…",
			busy = true,
			title = "Installing Session Board " .. info.installing .. "; the board reloads when it is done.",
		}
	end
	local p = info.pending
	if p and not info.checkout then
		return {
			label = "Update to " .. p.label,
			busy = false,
			title = "Session Board " .. p.label .. " is out; you have " .. release.installed(info) .. ".",
		}
	end
	return nil
end

-- The Updates page's status line.
function release.status(info: Info, now: number): string
	local function ago(t: number): string
		local age = board.age(math.max(0, now - t))
		return if age == "now" then "just now" else age .. " ago"
	end
	if info.installing then
		return "Updating to " .. info.installing .. "…"
	elseif info.checking then
		return "Checking for updates…"
	end
	local o = info.outcome
	if o and o.reason == "install_failed" then
		return "The update to " .. (o.version or "?") .. " failed " .. ago(o.at) .. ": " .. (o.detail or "unknown error")
	end
	local p = info.pending
	if p then
		if info.checkout then
			return p.label .. " is out. This copy runs from a git checkout (" .. info.checkout .. "): update it with git pull."
		end
		return p.label .. " is out; you have " .. release.installed(info) .. "."
	end
	if o and o.reason == "check_failed" then
		return "Couldn't check for updates " .. ago(o.at) .. ": " .. (o.detail or "unknown error")
	elseif o and o.reason == "updated" then
		return "Updated to " .. (o.version or release.installed(info)) .. " " .. ago(o.at) .. "."
	end
	if info.checked_at then
		return "Up to date · checked " .. ago(info.checked_at :: number)
	end
	return if release.interval(info.prefs.every).hours then "Not checked yet" else "Automatic checks are off"
end

-- What the omp extension row says.
function release.omp_status(link: OmpLink): string
	local s = link.state
	if s == "ours" then
		return "omp loads the extension from this plugin's omp-extension folder; updates reach it there. Run /restart in omp sessions after one."
	elseif s == "off" then
		return "omp has the extension from this plugin but it is turned off: omp plugin enable omp-session-board, then /restart omp sessions."
	elseif s == "elsewhere" then
		return "omp loads omp-session-board from " .. (link.path or "another folder") .. ", not from this plugin: updates here do not reach it."
	elseif s == "removed" then
		return "You uninstalled the extension this plugin set up; the board leaves it that way. Link sets it up again."
	elseif s == "failed" then
		return "Setting up the omp extension failed: " .. (link.detail or "unknown error")
	elseif s == "missing" then
		return "Setting up the omp extension…"
	end
	return "Looking at omp's plugins…"
end

return release
