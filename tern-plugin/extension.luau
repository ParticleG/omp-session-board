--!strict
-- Has omp load the extension this plugin ships (omp-extension/) through omp's
-- own plugin manager: `omp plugin link <plugin>/omp-extension` makes it omp's
-- plugin `omp-session-board`, and an update of this plugin reaches omp because
-- the link points at the folder updates replace. The host half runs this a few
-- seconds after it loads, and the Updates page's Link runs it on request
-- (`asked`). What omp already has is left alone where it is the user's:
-- - a link to this folder, on or off in omp, stays as it is;
-- - a link to another folder that exists (a clone a developer linked) stays,
--   unless asked;
-- - omp's own install of the board (the `omp plugin install github:…` this
--   plugin used to take: a real folder among omp's plugins) is uninstalled and
--   replaced by the link, so omp loads one copy, the one updates reach;
-- - no entry: linked, unless this plugin linked this folder before (KV_LINKED)
--   and it was uninstalled since, which stays the user's call until asked.
-- omp lists no entry whose folder is gone, so the link a moved plugin folder
-- left counts as none and is made again.

local i18n = require("./i18n")
local release = require("./release")

local M = {}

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

local function set(state: string, path: string?, detail: string?)
	link = { state = state, path = path, detail = detail }
	changed()
end

local function kv_get(key: string): any
	local ok, value = pcall(tern.kv.get, key)
	return if ok then value else nil
end

local function first_line(text: string): string?
	return string.match(text, "^%s*([^\n]*%S)")
end

local function why(r: ProcessResult): string
	if r.timed_out then
		return i18n.t("updates.error.timed_out", { command = "omp" })
	end
	return first_line(r.stderr) or first_line(r.stdout) or i18n.t("updates.error.exited", { command = "omp", status = r.status })
end

local function run(argv: { string }, done: (ProcessResult) -> ())
	local ok, err = pcall(function()
		tern.process.run(argv, { env = OMP_ENV, timeout_ms = 120000 }, function(r: ProcessResult)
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
	run(argv, done)
end

local function linked()
	omp({ "link", DIR }, function(r)
		running = false
		if r.status ~= 0 then
			local command = "omp plugin link " .. DIR
			local diagnostic = first_line(r.stderr) or first_line(r.stdout) or ("exit " .. r.status)
			tern.log.warn("session-board: linking the omp extension failed: " .. diagnostic .. "; run: " .. command)
			set("failed", nil, i18n.t("link.error.link", { detail = why(r), command = command }))
			return
		end
		pcall(tern.kv.set, KV_LINKED, DIR)
		set("ours", DIR)
	end)
end

-- Sets up the link as described at the top; `asked`: the user asked, so a link
-- they removed or pointed elsewhere is made again.
function M.setup(asked: boolean)
	if running then
		return
	end
	running = true
	omp({ "list", "--json" }, function(r)
		local ok, doc = pcall(tern.json.decode, r.stdout)
		if r.status ~= 0 or not ok or type(doc) ~= "table" or type(doc.npm) ~= "table" then
			running = false
			set("failed", nil, if r.status ~= 0 then why(r) else i18n.t("link.error.no_list", { command = "omp plugin list --json" }))
			return
		end
		local entry: { path: string, enabled: boolean }? = nil
		for _, item in doc.npm do
			if type(item) == "table" and item.name == PACKAGE and type(item.path) == "string" then
				entry = { path = item.path, enabled = item.enabled ~= false }
			end
		end
		if entry == nil then
			if not asked and kv_get(KV_LINKED) == DIR then
				running = false
				set("removed")
				return
			end
			set("missing")
			linked()
			return
		end
		local found = entry :: { path: string, enabled: boolean }
		-- Whether omp's entry is a link, and where it and this folder lead.
		local script = 'if [ -L "$1" ]; then echo link; else echo dir; fi; (cd -P -- "$1" && pwd -P); (cd -P -- "$2" && pwd -P)'
		run({ "sh", "-c", script, "sh", found.path, DIR }, function(r2)
			local kind, there, here = string.match(r2.stdout, "^(%a+)\n([^\n]*)\n([^\n]*)")
			if kind == nil then
				running = false
				set("failed", nil, i18n.t("link.error.resolve", { path = found.path, detail = why(r2) }))
			elseif there == here then
				running = false
				pcall(tern.kv.set, KV_LINKED, DIR)
				set(if found.enabled then "ours" else "off", DIR)
			elseif kind == "link" then
				if asked then
					linked()
				else
					running = false
					set("elsewhere", there)
				end
			else
				-- omp's own install of the board: one copy only, the one updates reach.
				omp({ "uninstall", PACKAGE }, function(r3)
					if r3.status ~= 0 then
						running = false
						set("failed", nil, i18n.t("link.error.uninstall", { detail = why(r3) }))
						return
					end
					linked()
				end)
			end
		end)
	end)
end

return M
