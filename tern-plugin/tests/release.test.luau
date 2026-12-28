--!strict
-- Tests for release.luau under the plain `luau` CLI: luau tests/release.test.luau

require("./i18n_stub")
local release = require("../release")

local failures = 0
local function check(name: string, cond: boolean)
	if cond then
		print("ok   " .. name)
	else
		failures += 1
		print("FAIL " .. name)
	end
end

check("versions compare by number, not text", release.newer("0.10.0", "0.9.9") and not release.newer("0.9.9", "0.10.0"))
check("an equal version is not newer", not release.newer("v1.2.3", "1.2.3"))
check("pre-releases and junk are never newer", not release.newer("1.3.0-rc1", "1.2.3") and not release.newer("main", "1.2.3"))
check("any release is newer than an unreadable version", release.newer("0.0.1", "?"))

local TAGS = table.concat({
	"1111111111111111111111111111111111111111\trefs/tags/v0.3.0",
	"2222222222222222222222222222222222222222\trefs/tags/v0.10.0",
	"3333333333333333333333333333333333333333\trefs/tags/v0.9.1",
	"4444444444444444444444444444444444444444\trefs/tags/v1.0.0-rc1",
	"5555555555555555555555555555555555555555\trefs/tags/nightly",
}, "\n") .. "\n"
local p = release.from_tags(TAGS, "0.3.1")
check("the newest release tag is the update", p ~= nil and p.ref == "v0.10.0" and p.version == "0.10.0" and p.label == "v0.10.0")
check("no update when the newest release is installed", release.from_tags(TAGS, "0.10.0") == nil)
check("no update from a newer installed copy", release.from_tags(TAGS, "0.11.0") == nil)
check("no tags, no update", release.from_tags("", "0.1.0") == nil)

local TIP = "abcdef0123456789abcdef0123456789abcdef01"
local HEAD = TIP .. "\trefs/heads/main\n"
local sha, pending = release.from_head(HEAD, nil)
check("main's tip is an update when the installed commit is unknown", sha == TIP and pending ~= nil
	and pending.ref == "main" and pending.sha == TIP and pending.label == "main @abcdef0")
sha, pending = release.from_head(HEAD, TIP)
check("main's tip installed: no update", sha == TIP and pending == nil)
sha, pending = release.from_head("", TIP)
check("no main in the answer: nothing to say", sha == nil and pending == nil)

local prefs = release.prefs(nil)
check("defaults: releases, every 6 hours, ask first", prefs.every == "6h" and prefs.channel == "release" and prefs.auto == false)
check("unknown settings fall back", release.prefs({ every = "2m", channel = "beta", auto = "yes" }).every == "6h"
	and release.prefs({ channel = "beta" }).channel == "release" and release.prefs({ auto = "yes" }).auto == false)
check("a check is due when none ran", release.due(prefs, nil, 1000))
check("not due within the interval", not release.due(prefs, 1000, 1000 + 6 * 3600 - 1))
check("due once the interval passed", release.due(prefs, 1000, 1000 + 6 * 3600))
check("never due when checks are off", not release.due(release.prefs({ every = "off" }), nil, 1000))

local function info(over: { [string]: any }): release.Info
	local i: { [string]: any } = {
		version = "0.4.0",
		sha = nil,
		checkout = nil,
		prefs = prefs,
		checked_at = nil,
		checking = false,
		pending = nil,
		installing = nil,
		outcome = nil,
		omp = { state = "ours" },
	}
	for k, v in over do
		i[k] = v
	end
	return i :: any
end

local update = { label = "v0.5.0", ref = "v0.5.0", version = "0.5.0" }
local offer = release.offer(info({ pending = update }))
check("an installed copy offers the update", offer ~= nil and offer.label == "updates.offer.label(version=v0.5.0)" and not offer.busy)
check("a git checkout offers no install", release.offer(info({ pending = update, checkout = "/src/board" })) == nil)
local busy = release.offer(info({ pending = update, installing = "v0.5.0" }))
check("an install under way shows instead", busy ~= nil and busy.busy and busy.label == "updates.updating(version=v0.5.0)")
check("nothing to offer when up to date", release.offer(info({})) == nil)

local now = 100000
check("status: an update is out", release.status(info({ pending = update }), now)
	== "updates.status.available(installed=updates.installed.version(version=0.4.0), version=v0.5.0)")
check("status: a checkout updates with git pull", release.status(info({ pending = update, checkout = "/src/board" }), now)
	== "updates.status.checkout(command=git pull, path=/src/board, version=v0.5.0)")
check("status: up to date says when it checked", release.status(info({ checked_at = now - 300 }), now)
	== "updates.status.checked(when=time.ago(age=ago:300))")
check("status: a failed check says why", release.status(info({
	checked_at = now - 60,
	outcome = { ok = false, at = now - 60, reason = "check_failed", detail = "offline" },
}), now) == "updates.status.check_failed(detail=offline, when=time.ago(age=ago:60))")
check("status: a failed install wins over the pending update", release.status(info({
	pending = update,
	outcome = { ok = false, at = now, reason = "install_failed", detail = "exit 1", version = "v0.5.0" },
}), now) == "updates.status.install_failed(detail=exit 1, version=v0.5.0, when=time.just_now)")
check("status: the commit shows for main installs", release.status(info({ pending = update, sha = "0123456789abcdef" }), now)
	== "updates.status.available(installed=updates.installed.commit(commit=0123456, version=0.4.0), version=v0.5.0)")
check("status: checks off", release.status(info({ prefs = release.prefs({ every = "off" }) }), now) == "updates.status.off")

local preview = info({ paired = true, sha = TIP, pending = update, installing = update.label })
check("paired copies identify the exact build", release.installed(preview)
	== "updates.installed.paired(version=updates.installed.commit(commit=abcdef0, version=0.4.0))")
check("a paired copy never advertises an interrupted or pending update",
	release.offer(preview) == nil and release.status(preview, now) == "updates.status.paired")
preview.installing = nil
check("a paired copy does not offer an old pending install", release.offer(preview) == nil)
check("a paired link does not promise automatic updates", release.omp_status(preview.omp, true) == "link.status.paired")
check("the manual registration hint includes the command", release.omp_status({
	state = "unlinked", detail = "omp plugin link 'C:\\测试 目录\\omp-extension'",
}) == "link.status.unlinked(command=omp plugin link 'C:\\测试 目录\\omp-extension')")
check("a removed POSIX link can still be restored", release.omp_can_link({ state = "removed" }))
local failed: release.OmpLink = { state = "failed", retry = true }
check("regular POSIX can retry transient link failures", release.omp_can_link(failed, false))
check("failed inspection never enables linking on Windows or paired builds",
	not release.omp_can_link({ state = "failed", retry = false }, false) and not release.omp_can_link(failed, true))
local external: release.OmpLink = { state = "elsewhere", path = "/src/board", posix_link = true }
check("a regular POSIX user can redirect a different symlink", release.omp_can_link(external, false))
check("a paired POSIX copy cannot redirect the same symlink", not release.omp_can_link(external, true))
check("a Windows junction is never redirected", not release.omp_can_link({ state = "elsewhere", path = "C:\\board" }, false))

check("PowerShell escapes ASCII and typographic quote delimiters", release.link_command("C:\\O’Brien\\‘a‚b‛c' [$x]", true)
	== "omp plugin link 'C:\\O’’Brien\\‘‘a‚‚b‛‛c'' [$x]'")
check("POSIX quotes only ASCII apostrophes", release.link_command("/O’Brien/it's here", false)
	== "omp plugin link '/O’Brien/it'\\''s here'")
check("independent installs get migration guidance", release.omp_status({ state = "elsewhere", path = "C:\\other" })
	== "link.status.independent(path=C:\\other)")
local standalone: release.OmpLink = { state = "elsewhere", path = "/opt/board", posix_link = false }
check("POSIX standalone recovery does not depend on Windows registration refresh",
	not release.omp_can_link(standalone) and release.omp_status(standalone) == "link.status.standalone(path=/opt/board)")

if failures > 0 then
	error(failures .. " test(s) failed")
end
print("all passed")
