--!strict
-- Has omp load the extension this plugin ships (omp-extension/) through omp's
-- own plugin manager: `omp plugin link <plugin>/omp-extension` makes it omp's
-- plugin `omp-session-board`, and an update of this plugin reaches omp because
-- the link points at the folder updates replace. The host half runs this a few
-- seconds after it loads, and the Updates page's Link runs it on request
-- (`asked`). Windows and paired builds only inspect on startup and Link can
-- only add a missing registration. Regular POSIX installs migrate omp's old
-- standalone install and link automatically unless the user removed a link we
-- made (KV_LINKED). A different symlink is replaced only on an explicit Link.

local i18n = require("./i18n")
local release = require("./release")

local M = {}

local WINDOWS = tern.runtime.os == "windows"
local PACKAGE = "omp-session-board"
local KV_LINKED = "omp-linked" -- the folder this plugin last had omp link
local DIR = tern.plugin.dir .. "/omp-extension"
local OMP_ENV = { NO_COLOR = "1" }

local link: release.OmpLink = { state = "unknown" }
local running = false
local changed: () -> () = function() end

function M.state(): release.OmpLink
	return link
end

-- Called whenever the state changes (the host renders open boards).
function M.on_change(fn: () -> ())
	changed = fn
end

local function set(state: string, path: string?, detail: string?, posix_link: boolean?)
	link = { state = state, path = path, detail = detail, posix_link = posix_link,
		retry = state == "failed" and not WINDOWS }
	changed()
end

local function kv_get(key: string): any
	local ok, value = pcall(tern.kv.get, key)
	return if ok then value else nil
end

local function first_line(text: string): string?
	return string.match(text, "^%s*([^\n]*%S)")
end

local function why(r: ProcessResult, command: string): string
	if r.timed_out then
		return i18n.t("updates.error.timed_out", { command = command })
	end
	return first_line(r.stderr) or first_line(r.stdout) or i18n.t("updates.error.exited", { command = command, status = r.status })
end

local function run(argv: { string }, env: { [string]: string }, done: (ProcessResult) -> ())
	local ok, err = pcall(function()
		tern.process.run(argv, { env = env, timeout_ms = 120000 }, function(r: ProcessResult)
			done(r)
		end)
	end)
	if not ok then
		done({ status = -1, stdout = "", stderr = tostring(err), timed_out = false })
	end
end

local function omp(args: { string }, done: (ProcessResult) -> ())
	local argv = { "omp", "plugin" }
	for _, a in args do
		table.insert(argv, a)
	end
	run(argv, OMP_ENV, done)
end

local function linked(manual: boolean)
	omp({ "link", DIR }, function(r)
		running = false
		if r.status ~= 0 then
			local command = release.link_command(DIR, WINDOWS)
			local diagnostic = first_line(r.stderr) or first_line(r.stdout) or ("exit " .. r.status)
			tern.log.warn("session-board: linking the omp extension failed: " .. diagnostic .. "; run: " .. command)
			set("failed", nil, i18n.t("link.error.link", { detail = why(r, "omp"), command = command }))
			return
		end
		if not manual then
			pcall(tern.kv.set, KV_LINKED, DIR)
		end
		set("ours", DIR)
	end)
end

-- omp reports its node_modules junction rather than its target. Keep both
-- paths out of the PowerShell source, even for spaces, quotes and wildcards.
local function inspect_windows(path: string, enabled: boolean)
	local script = [[
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion -lt [semver]'7.2.0') { throw 'PowerShell 7.2+ required' }
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
function Get-DirectoryTarget([string] $path) {
    $dir = [IO.DirectoryInfo]::new($path)
    $target = $dir.ResolveLinkTarget($true)
    if ($null -ne $target) { $dir = $target }
    if (-not $dir.Exists) { throw "Directory not found: $path" }
    [IO.Path]::TrimEndingDirectorySeparator($dir.FullName)
}
$there = Get-DirectoryTarget $env:BOARD_OMP_ENTRY
$here = Get-DirectoryTarget $env:BOARD_OMP_DIR
if ([StringComparer]::OrdinalIgnoreCase.Equals($there, $here)) { 'same' } else { $there }
]]
	local env = { BOARD_OMP_ENTRY = path, BOARD_OMP_DIR = DIR, NO_COLOR = "1" }
	run({ "pwsh.exe", "-NoProfile", "-NonInteractive", "-Command", script }, env, function(r)
		running = false
		local there = first_line(r.stdout)
		if r.status ~= 0 or not there then
			set("failed", nil, i18n.t("link.error.pwsh", { path = path, detail = why(r, "pwsh.exe") }))
		elseif there == "same" then
			set(if enabled then "ours" else "off", DIR)
		else
			set("elsewhere", there)
		end
	end)
end

-- Recheck even after a click: another installer may have registered the
-- extension since the settings page was drawn.
function M.setup(asked: boolean, paired: boolean)
	if running or (asked and not release.omp_can_link(link, paired)) then
		return
	end
	local manual = WINDOWS or paired
	running = true
	omp({ "list", "--json" }, function(r)
		local function no_list()
			running = false
			set("failed", nil, if r.status ~= 0 then why(r, "omp") else i18n.t("link.error.no_list", { command = "omp plugin list --json" }))
		end
		local ok, doc = pcall(tern.json.decode, r.stdout)
		if r.status ~= 0 or not ok or type(doc) ~= "table" or type(doc.npm) ~= "table" then
			no_list()
			return
		end
		local entry: { path: string, enabled: boolean }? = nil
		for _, item in doc.npm do
			if type(item) ~= "table" or type(item.name) ~= "string" then
				no_list()
				return
			end
			if item.name == PACKAGE then
				if entry or type(item.path) ~= "string" or item.path == "" then
					no_list()
					return
				end
				entry = { path = item.path, enabled = item.enabled ~= false }
			end
		end
		if entry == nil then
			if manual and not asked then
				running = false
				set("unlinked", nil, release.link_command(DIR, WINDOWS))
			elseif not asked and kv_get(KV_LINKED) == DIR then
				running = false
				set("removed")
			else
				set("missing")
				linked(manual)
			end
			return
		end
		local found = entry :: { path: string, enabled: boolean }
		if WINDOWS then
			inspect_windows(found.path, found.enabled)
			return
		end
		-- Whether omp's entry is a link, and where it and this folder lead.
		local script = 'if [ -L "$1" ]; then echo link; else echo dir; fi; (cd -P -- "$1" && pwd -P) && (cd -P -- "$2" && pwd -P)'
		run({ "sh", "-c", script, "sh", found.path, DIR }, OMP_ENV, function(r2)
			local kind, there, here = string.match(r2.stdout, "^(%a+)\n([^\n]+)\n([^\n]+)\n?$")
			if r2.status ~= 0 or (kind ~= "link" and kind ~= "dir") then
				running = false
				set("failed", nil, i18n.t("link.error.resolve", { path = found.path, detail = why(r2, "sh") }))
			elseif there == here then
				running = false
				if not manual then
					pcall(tern.kv.set, KV_LINKED, DIR)
				end
				set(if found.enabled then "ours" else "off", DIR)
			elseif kind == "link" and asked and not manual and link.state == "elsewhere" and link.path == there then
				-- The user chose to replace this very link, not one that appeared
				-- or changed targets while the settings page was open.
				set("missing")
				linked(false)
			elseif manual or kind == "link" or (asked and not (link.state == "failed" and link.path == there)) then
				running = false
				set("elsewhere", there, nil, kind == "link")
			else
				-- omp's own install of the board: one copy only, the one updates reach.
				omp({ "uninstall", PACKAGE }, function(r3)
					if r3.status ~= 0 then
						running = false
						set("failed", there, i18n.t("link.error.uninstall", { detail = why(r3, "omp") }))
						return
					end
					linked(false)
				end)
			end
		end)
	end)
end

return M
