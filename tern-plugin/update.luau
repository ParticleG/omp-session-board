--!strict
-- Updates of this plugin and the omp extension it ships. The host half runs
-- once per machine, so nothing here coordinates windows. On the user's
-- interval a check asks the upstream with `git ls-remote`: the newest vX.Y.Z
-- tag on the release channel, main's tip on the main channel. The board then
-- offers the update (or installs it, with automatic installs on). An install
-- clones that ref into the plugin's data folder, writes installed.json (the
-- commit) into the clone's tern-plugin/ folder and hands that folder to
-- `tern plugin install --force`, which replaces this copy and reloads the
-- plugin; the reloaded VM finds its installed.json and records how it went.
-- omp loads the extension from this folder (extension.luau), so the same
-- install updates it; running omp sessions keep the old one until restarted.
-- A copy `tern plugin link` runs from a git checkout is checked but never
-- replaced: its owner updates it with git.
-- A paired preview is managed outside Tern. Leave the ordinary copy's KV
-- records and staging folder untouched, including an interrupted install.

local board = require("./board")
local extension = require("./extension")
local i18n = require("./i18n")
local release = require("./release")

local M = {}

local UPSTREAM = (function(): string
	local explicit = tern.getenv("OMP_SESSION_BOARD_UPSTREAM")
	return if explicit and explicit ~= "" then explicit else "https://github.com/ParticleG/omp-session-board.git"
end)()
local KV_PREFS = "updates" -- release.Prefs
local KV_STATE = "update" -- { checked_at, pending, outcome }
local KV_INSTALLING = "update-installing" -- { label, ref, sha, at }: an install under way
-- Written into each copy this updater installs: the commit it came from.
local INSTALLED_FILE = "installed.json"
local STAGE = tern.plugin.data .. "/update"
-- No credential prompts: a remote that wants them fails the check instead.
local GIT_ENV = { GIT_TERMINAL_PROMPT = "0", GCM_INTERACTIVE = "never" }
local FIRST_CHECK_MS = 30 * 1000 -- after a load, past Tern's own startup work
local TICK_MS = 10 * 60 * 1000 -- how often a due check is looked for
local FINISH_MS = 15 * 1000 -- after `tern plugin install` succeeds, how long the reload gets
local INSTALL_STALE_S = 10 * 60 -- an install never finished by then failed
local START_FAILED = -2 -- tern.process.run uses -1 for signals and nonnegative exit codes.

type State = { checked_at: number?, pending: release.Pending?, outcome: release.Outcome? }
type Installing = { label: string, ref: string, sha: string?, at: number }

local checking = false
local started = false
local changed: () -> () = function() end
-- The git checkout this copy runs from, and its HEAD, when it is one.
local checkout: string? = nil
local checkout_sha: string? = nil

function M.on_change(fn: () -> ())
	changed = fn
end

local function kv_get(key: string): any
	local ok, value = pcall(tern.kv.get, key)
	return if ok then value else nil
end

local function kv_set(key: string, value: any)
	pcall(tern.kv.set, key, value)
end

local function str(v: any): string?
	return if type(v) == "string" then v else nil
end

local function num(v: any): number?
	return if type(v) == "number" then v else nil
end

-- tern.kv hands back tables it guards; the updater works on plain copies.
local function pending_of(v: any): release.Pending?
	if type(v) ~= "table" or type(v.label) ~= "string" or type(v.ref) ~= "string" then
		return nil
	end
	return { label = v.label, ref = v.ref, version = str(v.version), sha = str(v.sha) }
end

local function outcome_of(v: any): release.Outcome?
	if type(v) ~= "table" or type(v.reason) ~= "string" or type(v.at) ~= "number" then
		return nil
	end
	return { ok = v.ok == true, at = v.at, reason = v.reason, detail = str(v.detail), version = str(v.version) }
end

local function state(): State
	local raw = kv_get(KV_STATE)
	local t: { [string]: any } = if type(raw) == "table" then raw else {}
	return { checked_at = num(t.checked_at), pending = pending_of(t.pending), outcome = outcome_of(t.outcome) }
end

local function save(st: State)
	kv_set(KV_STATE, { checked_at = st.checked_at, pending = st.pending, outcome = st.outcome })
end

local function installing(): Installing?
	local v = kv_get(KV_INSTALLING)
	if type(v) ~= "table" or type(v.label) ~= "string" or type(v.ref) ~= "string" or type(v.at) ~= "number" then
		return nil
	end
	return { label = v.label, ref = v.ref, sha = str(v.sha), at = v.at }
end

-- Identify the running copy once, not a replacement on disk awaiting reload.
-- Only installed.json marks a preview; Tern's git origin can supply a commit.
local function metadata(file: string): { [string]: any }?
	local ok, text = pcall(tern.fs.read, file, 64 * 1024)
	if not ok then
		return nil
	end
	local decoded, doc = pcall(tern.json.decode, text)
	return if decoded and type(doc) == "table" then doc else nil
end

local function installation(): (string?, boolean)
	local installed = metadata(INSTALLED_FILE)
	local paired = installed ~= nil and installed.preview == "paired"
	local sha = if installed then str(installed.sha) else nil
	if sha and string.match(sha, "^%x+$") then
		return sha, paired
	end
	local origin = metadata(".tern-origin.json")
	local commit = if origin then str(origin.commit) else nil
	return if commit then string.match(commit, "^%x+$") else nil, paired
end

local INSTALLED_SHA, PAIRED = installation()

function M.prefs(): release.Prefs
	return release.prefs(if PAIRED then { every = "off" } else kv_get(KV_PREFS))
end

function M.installed_commit(): string?
	return INSTALLED_SHA
end

-- The commit this copy came from: its checkout's HEAD, else what its files say.
local function installed_sha(): string?
	if checkout then
		return checkout_sha
	end
	return M.installed_commit()
end

function M.info(): release.Info
	local st = if PAIRED then nil else state()
	local inst = if PAIRED then nil else installing()
	return {
		version = board.VERSION,
		sha = installed_sha(),
		paired = PAIRED,
		checkout = checkout,
		prefs = M.prefs(),
		checked_at = st and st.checked_at,
		checking = checking,
		pending = st and st.pending,
		installing = if inst then inst.label else nil,
		outcome = st and st.outcome,
		omp = extension.state(),
	}
end

local function first_line(text: string): string?
	return string.match(text, "^%s*([^\n]*%S)")
end

local function why(r: ProcessResult, what: string): string
	if r.status == START_FAILED then
		return i18n.t("updates.error.start_failed", { command = string.match(what, "^%S+"), detail = r.stderr })
	elseif r.timed_out then
		return i18n.t("updates.error.timed_out", { command = what })
	end
	return first_line(r.stderr) or first_line(r.stdout) or i18n.t("updates.error.exited", { command = what, status = r.status })
end

local function run(argv: { string }, timeout_ms: number, done: (ProcessResult) -> ())
	local ok, err = pcall(function()
		tern.process.run(argv, { env = GIT_ENV, timeout_ms = timeout_ms }, function(r: ProcessResult)
			done(r)
		end)
	end)
	if not ok then
		done({ status = START_FAILED, stdout = "", stderr = tostring(err), timed_out = false })
	end
end

local function failed(label: string, detail: string, operation: string, result: ProcessResult?)
	kv_set(KV_INSTALLING, nil)
	pcall(tern.fs.remove, STAGE)
	local st = state()
	st.outcome = { ok = false, at = os.time(), reason = "install_failed", detail = detail, version = label }
	save(st)
	-- The board keeps the localized detail; logs identify the failed step and raw diagnostics.
	local diagnostic = if result then first_line(result.stderr) or first_line(result.stdout) or tostring(result.status) else nil
	tern.log.warn("session-board: the update to " .. label .. " failed: " .. operation .. (if diagnostic then ": " .. diagnostic else ""))
	changed()
end

-- Records how an install went, once this copy is the new one (or never became it).
function M.finish()
	if PAIRED then
		return
	end
	local inst = installing()
	if inst == nil then
		return
	end
	if inst.sha ~= nil and installed_sha() == inst.sha then
		kv_set(KV_INSTALLING, nil)
		local st = state()
		st.pending = nil
		st.outcome = { ok = true, at = os.time(), reason = "updated", version = inst.label }
		save(st)
		pcall(tern.fs.remove, STAGE)
		changed()
	elseif os.time() - inst.at > INSTALL_STALE_S then
		failed(inst.label, i18n.t("updates.error.reload"), "Tern did not load the new copy")
	end
end

-- Installs the pending update; see the top.
function M.install()
	if PAIRED then
		return
	end
	local st = state()
	local p = st.pending
	if p == nil or checkout or installing() then
		return
	end
	local label, ref = p.label, p.ref
	kv_set(KV_INSTALLING, { label = label, ref = ref, at = os.time() })
	changed()
	pcall(tern.fs.remove, STAGE)
	pcall(tern.fs.mkdir, STAGE)
	local src = STAGE .. "/src"
	local clone = { "git", "clone", "--quiet", "--depth", "1", "--single-branch", "--branch", ref, UPSTREAM, src }
	run(clone, 180000, function(r)
		if r.status ~= 0 then
			failed(label, i18n.t("updates.error.download", { detail = why(r, "git clone") }), "git clone", r)
			return
		end
		run({ "git", "-C", src, "rev-parse", "HEAD" }, 10000, function(r2)
			local sha = string.match(r2.stdout, "^(%x+)%s*$")
			local dir = src .. "/tern-plugin"
			local ok, manifest = pcall(tern.fs.read, dir .. "/plugin.toml", 64 * 1024)
			local id = if ok then string.match(manifest, '\nid%s*=%s*"([^"]+)"') else nil
			if sha == nil then
				failed(label, i18n.t("updates.error.no_commit", { detail = why(r2, "git rev-parse") }), "git rev-parse HEAD", r2)
				return
			elseif id ~= tern.plugin.id then
				failed(label, i18n.t("updates.error.no_plugin", { plugin = tern.plugin.id }), "missing plugin " .. tern.plugin.id)
				return
			end
			local wrote = pcall(tern.fs.write, dir .. "/" .. INSTALLED_FILE, tern.json.encode({ sha = sha, ref = ref }) .. "\n")
			if not wrote then
				failed(label, i18n.t("updates.error.write", { file = INSTALLED_FILE }), "could not write " .. INSTALLED_FILE)
				return
			end
			kv_set(KV_INSTALLING, { label = label, ref = ref, sha = sha, at = os.time() })
			-- Replaces this copy and reloads the plugin: this VM may not see the end.
			run({ "tern", "plugin", "install", "--force", dir }, 180000, function(r3)
				if r3.status ~= 0 then
					failed(label, why(r3, "tern plugin install"), "tern plugin install", r3)
					return
				end
				tern.timer(FINISH_MS, function()
					M.finish()
				end)
			end)
		end)
	end)
end

-- Asks the upstream what is newest; `then_install`: install what it finds
-- (automatic installs). A check's own failure is kept for the Updates page.
function M.check(then_install: boolean)
	if PAIRED or checking or installing() then
		return
	end
	local prefs = M.prefs()
	checking = true
	changed()
	local main = prefs.channel == "main"
	local argv = if main then { "git", "ls-remote", UPSTREAM, "refs/heads/main" } else { "git", "ls-remote", "--tags", "--refs", UPSTREAM }
	run(argv, 60000, function(r)
		checking = false
		local st = state()
		local now = os.time()
		st.checked_at = now
		local pending: release.Pending? = nil
		if r.status ~= 0 then
			st.outcome = { ok = false, at = now, reason = "check_failed", detail = why(r, "git ls-remote") }
			save(st)
			changed()
			return
		end
		if main then
			local tip, p = release.from_head(r.stdout, installed_sha())
			if tip == nil then
				st.outcome = { ok = false, at = now, reason = "check_failed", detail = i18n.t("updates.error.no_branch") }
				save(st)
				changed()
				return
			end
			pending = p
		else
			pending = release.from_tags(r.stdout, board.VERSION)
		end
		local last = st.outcome
		st.pending = pending
		if pending and last and last.reason == "install_failed" and last.version == pending.label then
			-- Keep saying why that update failed until one installs.
		elseif pending then
			st.outcome = { ok = true, at = now, reason = "available", version = pending.label }
		else
			st.outcome = { ok = true, at = now, reason = "up_to_date" }
		end
		save(st)
		changed()
		if pending and then_install and checkout == nil then
			M.install()
		end
	end)
end

-- A row of the Updates page: `u:every`, `u:channel`, `u:auto` set a preference;
-- `u:check`, `u:install` and `u:link` act.
function M.apply(row: string, value: any)
	if row == "u:link" then
		if value == true then
			extension.setup(true, PAIRED)
		end
		return
	elseif PAIRED then
		return
	elseif row == "u:check" then
		if tern.runtime.os == "windows" then extension.setup(false, PAIRED) end
		M.check(false)
		return
	elseif row == "u:install" then
		M.install()
		return
	end
	local p = M.prefs()
	if row == "u:every" and type(value) == "string" then
		p.every = release.interval(value).id
	elseif row == "u:channel" and (value == "release" or value == "main") then
		if value == p.channel then
			return
		end
		p.channel = value
		-- What the other channel found no longer applies.
		local st = state()
		st.pending = nil
		save(st)
	elseif row == "u:auto" and type(value) == "boolean" then
		p.auto = value
	else
		return
	end
	kv_set(KV_PREFS, { every = p.every, channel = p.channel, auto = p.auto })
	changed()
	if row == "u:channel" then
		M.check(p.auto)
	end
end

local function tick()
	local prefs = M.prefs()
	if release.due(prefs, state().checked_at, os.time()) then
		M.check(prefs.auto)
	end
	tern.timer(TICK_MS, tick)
end

-- At load: records how an install that reloaded the plugin went, finds out
-- whether this copy is a git checkout, sets up the omp extension, and starts
-- the checks.
function M.start()
	if started then
		return
	end
	started = true
	tern.timer(3000, function()
		extension.setup(false, PAIRED)
	end)
	if PAIRED then
		return
	end
	local dir = tern.plugin.dir
	for _, root in { dir, dir .. "/.." } do
		if checkout == nil and tern.fs.exists(root .. "/.git") then
			checkout = root
		end
	end
	if checkout then
		run({ "git", "-C", dir, "rev-parse", "--show-toplevel", "HEAD" }, 10000, function(r)
			local top, sha = string.match(r.stdout, "^([^\n]+)\n(%x+)")
			if top then
				checkout = top
				checkout_sha = sha
				changed()
			end
		end)
	end
	M.finish()
	if installing() then
		tern.timer(INSTALL_STALE_S * 1000, function()
			M.finish()
		end)
	end
	tern.timer(FIRST_CHECK_MS, tick)
end

return M
