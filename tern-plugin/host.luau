--!strict
-- Session Board, host half: the board is a block, so it runs where the panes
-- run and hears clicks from every window attached to them, a remote client's
-- included (a canvas only reaches the plugin's window half, which a client
-- without the plugin installed does not have). It reads the backend's files
-- (docs/contract.md), keeps every open board current, and acts through the
-- board folder and the `tern` command line.

local agents = require("./agents")
local board = require("./board")
local width = require("./cardwidth")
local config = require("./config")
local extension = require("./extension")
local followups = require("./followups")
local guard = require("./guard")
local i18n = require("./i18n")
local navigation = require("./navigation")
local release = require("./release")
local settings = require("./settings")
local summary = require("./summary")
local update = require("./update")
local view = require("./view")

-- One build for the head, settings and restart marks: the manifest's version, and the commit
-- this copy was installed from (relative paths resolve in the plugin dir).
do
	local ok, manifest = pcall(tern.fs.read, "plugin.toml", 64 * 1024)
	local version = if ok then string.match(manifest, '\nversion%s*=%s*"([^"]+)"') else nil
	if version then
		board.VERSION = version
	end
	board.COMMIT = update.installed_commit()
end

local TICK_MS = 2000
-- With no board open, the sessions are still read for the widget's counts, less often.
local BACKGROUND_MS = 5000
local MAX_STATE_BYTES = 4 * 1024 * 1024
local MAX_CONFIG_BYTES = 1024 * 1024
local NARROW_COLS = 64

local WINDOWS = tern.runtime.os == "windows"
local HOME = tern.getenv("HOME")
local PROFILE = if WINDOWS then tern.getenv("USERPROFILE") else nil
if not HOME or HOME == "" then HOME = PROFILE end

local function root(): string
	local explicit = tern.getenv("OMP_SESSION_BOARD_DIR")
	if explicit and explicit ~= "" then
		return explicit
	end
	local xdg = tern.getenv("XDG_STATE_HOME")
	if xdg and xdg ~= "" then return xdg .. "/omp-session-board" end
	-- Match boardRoot in the extension. Preserve a pre-upgrade board under
	-- HOME, but prefer the Windows profile for a new one.
	if PROFILE and PROFILE ~= "" and HOME ~= PROFILE
		and (not HOME or not tern.fs.exists(HOME .. "/.local/state/omp-session-board/v1")) then
		HOME = PROFILE
	end
	return (HOME or "") .. "/.local/state/omp-session-board"
end

local DIR = root() .. "/v1"
local SESSIONS = DIR .. "/sessions"
local CONTROL = DIR .. "/control"
local CONFIG_FILE = DIR .. "/config.json"
local MODELS_FILE = DIR .. "/models.json"
local EXPORT = tern.plugin.data .. "/rendered.json"
local FEED = tern.plugin.data .. "/" .. agents.FILE
local MAX_FEED_BYTES = 1024 * 1024
-- How often `tern inspect` is asked again for the omp session ids of agent panes.
local INSPECT_EVERY_S = 60
-- How often it is asked with no window reporting agents and no board open.
local INSPECT_BACKGROUND_S = 20

type BlockState = {
	mode: string,
	collapsed: { [string]: boolean },
	open: { [string]: boolean },
	model_menu: boolean,
	confirm: view.Confirm?,
	set: settings.State,
}

-- ---- shared data, refreshed by the tick ----

local sessions: { board.Session } = {}
local native = followups.new()
local ui_prefs: settings.Ui
local cfg: config.Config? = nil
local models: settings.Models = { roles = {}, models = {} }
local model: board.Model = board.build({}, { archived = {}, seen = {} }, { keep_exited = true, idle_after_s = 1800 }, 0)
local exported = ""
local scanned_at = 0
-- Whether a window on this machine wrote the agent feed lately.
local feed_fresh = false
-- What each agent pane runs, from `tern inspect`: its omp session id, or false.
local omp_of: board.OmpOf = {}
local locations: { [number]: string } = {}
local pane_files: { [number]: string } = {}
-- The daemon's last `tern inspect` answer: its omp panes, and when each last printed.
local inventory: { list: { agents.Raw }, quiet: { [number]: number }, at: number,
	ids: board.OmpOf, evidence: guard.Evidence }? = nil
-- The fallback's own record of when each pane's state started.
local daemon_memory: agents.Memory = {}
local inspected_at = 0
local inspecting = false
-- Deletion candidates and when the board first saw each qualify (board.due),
-- and the time of the previous check.
local watching: { [string]: number } = {}
local last_check: number? = nil
local refresh: () -> ()
local save_config: (migration: boolean?) -> ()
local writing, dirty = false, false
local pending_keep_off = false
local blocks: { [number]: { state: BlockState, cx: BlockCx } } = {}

local function read_json(path: string, max: number): any
	local ok, value = pcall(function()
		local text = tern.fs.read(path, max)
		local raw = tern.json.decode(text)
		-- Tern drops null object members. Probe missing mode and shell keys, using the
		-- decoder to distinguish the top-level key from nested or quoted text.
		-- Nothing else from the probe is used, including any changed strings.
		if path == CONFIG_FILE and type(raw) == "table" and string.find(text, ":%s*null") then
			local probe = tern.json.decode((string.gsub(text, ":%s*null", ":false")))
			if raw.trackingMode == nil and probe.trackingMode == false then raw.trackingMode = false end
			if raw.commandShell == nil and probe.commandShell == false then raw.commandShell = tern.json.null end
		end
		return raw
	end)
	return if ok then value else nil
end

local function prefs(): board.Prefs
	local ok, raw = pcall(tern.kv.get, "prefs")
	return board.preferences(ok, raw, tern.json.null)
end

local function save_prefs(p: board.Prefs)
	if p.unavailable then return end
	local function obj(t: { [string]: any }): any
		return if next(t) == nil then tern.json.null else t
	end
	tern.kv.set("prefs", { archived = obj(p.archived), seen = obj(p.seen), dismissed = if p.dismissed then obj(p.dismissed) else nil })
end

local function board_settings(): board.Settings
	local c = cfg
	local days = if c then c.exitedRetentionDays else 7
	return {
		keep_exited = if c then c.keepExited else true,
		idle_after_s = (if c then c.idleAfterMinutes else 30) * 60,
		exited_keep_s = if days > 0 then days * 86400 else nil,
	}
end

-- Deletes a session's state, revision hint and writer conversation. Only for a
-- session no backend runs for: a live one would write them again.
local function remove_files(id: string)
	pcall(tern.fs.remove, SESSIONS .. "/" .. id .. ".json")
	pcall(tern.fs.remove, SESSIONS .. "/." .. id .. ".rev")
	pcall(tern.fs.remove, DIR .. "/writers/" .. id .. ".jsonl")
end

-- Asks the daemon (`tern inspect`) what each pane runs: the omp session ids,
-- and the omp panes for when no window reports agents. Often while a pane is
-- unknown or no window reports, else every INSPECT_EVERY_S; the callback
-- refreshes the board.
local function inspect_panes(rows: { agents.Row }?, sessions_on_disk: { board.Session }, now: number)
	local evidence = guard.evidence(sessions_on_disk, rows, now)
	local old = inventory
	local changed = false
	if old then
		omp_of, changed = guard.align(omp_of, pane_files, old.evidence, evidence, tern.sha256)
	end
	local wait = 5
	if changed then
		wait = 1
	elseif rows and board.resolved(rows, omp_of) then
		wait = INSPECT_EVERY_S
	elseif not rows and next(blocks) == nil then
		wait = INSPECT_BACKGROUND_S
	end
	if inspecting or now - inspected_at < wait then
		return
	end
	inspecting = true
	inspected_at = now
	local ok = pcall(tern.process.run, { "tern", "inspect", "--json" }, { timeout_ms = 10000 }, function(r: ProcessResult)
		inspecting = false
		local decoded, tree = pcall(tern.json.decode, r.stdout)
		if r.status ~= 0 or not decoded or type(tree) ~= "table" or type(tree.panes) ~= "table" then
			return
		end
		local at = os.time()
		local list, quiet, ids = agents.from_inspect(tree, at)
		omp_of = ids
		locations, pane_files = agents.locations(tree)
		inventory = { list = list, quiet = quiet, at = at, ids = ids, evidence = evidence }
		refresh()
	end)
	if not ok then
		inspecting = false
	end
end

-- The window feed's rows, or nil when no window wrote it lately.
local function feed(now: number): { agents.Row }?
	local raw = read_json(FEED, MAX_FEED_BYTES)
	if type(raw) ~= "table" or type(raw.at) ~= "number" or now - raw.at > agents.STALE_S then
		return nil
	end
	return agents.rows(agents.decode(raw))
end

local function native_helper(input: any, timeout: number, done: (any) -> ())
	local install = tern.getenv("BUN_INSTALL") or (HOME and HOME .. "/.bun")
	local exe = if tern.getenv("OS") == "Windows_NT" then "bun.exe" else "bun"
	if install and tern.fs.exists(install .. "/bin/" .. exe) then exe = install .. "/bin/" .. exe end
	local dir = tern.plugin.dir
	local ok = pcall(tern.process.run, { exe, "--no-env-file", "--no-install", dir .. "/omp-extension/src/native-scan.ts" },
		{ cwd = dir, stdin = tern.json.encode(input), timeout_ms = timeout }, function(r: ProcessResult)
			local decoded, rows = pcall(tern.json.decode, r.stdout)
			done(if r.status == 0 and decoded and type(rows) == "table" then rows else nil)
		end)
	if not ok then done(nil) end
end

-- A run child can outlive this VM. Revoke its permission on disable, reload
-- or invalidation; the worker checks it before launching omp and while it runs.
local LEASE = tern.plugin.data .. "/semantic.lease"
local function revoke()
	if not pcall(tern.fs.write, LEASE, "null") then
		tern.log.warn("session-board: could not revoke the active model request")
	end
end
if tern.fs.exists(LEASE) then revoke() end
pcall(function()
	tern.on("unload", function(_cx: EffectCx)
		if native.cancel then native.cancel() end
	end)
end)

local function sync_followups(p: board.Prefs, now: number)
	local opts, worker = nil, nil
	if ui_prefs.native and ui_prefs.semantic then
		-- Invalidate the in-memory queue on an updated model catalog. The
		-- helper resolves the live role independently before every request.
		local selected = "@smol"
		for _, role in models.roles do
			if role.id == "@smol" then selected = role.model; break end
		end
		opts = { dir = tern.plugin.data, state = DIR }
		worker = {
			model = selected, cancel = revoke,
			run = function(jobs: { followups.Job }, done: ({ string }?) -> ())
				local permit = tostring(os.time()) .. ":" .. tostring(tern.now())
				if not pcall(tern.fs.write, LEASE, tern.json.encode(permit)) then done(nil); return end
				native_helper({ requests = jobs, semantic = opts, permit = permit }, 65000, function(ids)
					revoke()
					done(ids)
				end)
			end,
		}
	end
	followups.sync(native, sessions, p, ui_prefs.native == true, now, function(requests, done)
		native_helper({ requests = requests, semantic = opts }, 8000, done)
	end, worker)
end

-- What a scan leaves for `tidy`.
type Scan = {
	now: number,
	-- Ids by file name; nil without a sessions folder.
	present: { [string]: boolean }?,
	-- The window feed's rows; nil when no window wrote it lately.
	rows: { agents.Row }?,
	prefs: board.Prefs,
	-- config.json still spells out built-in names.
	legacy_config: boolean,
}

-- Reads the sessions, agents, config and models into `model`. Writes nothing: it also runs with no board open.
local function scan(): Scan
	local now = os.time()
	local list: { board.Session } = {}
	-- Ids by file name, parsed or not: an unreadable or older-format file still keeps its prefs.
	local present: { [string]: boolean }? = nil
	if tern.fs.exists(SESSIONS) then
		local names: { [string]: boolean } = {}
		present = names
		for _, name in tern.fs.list(SESSIONS) do
			if string.sub(name, 1, 1) ~= "." and string.sub(name, -5) == ".json" then
				names[string.sub(name, 1, -6)] = true
				local s = board.parse(read_json(SESSIONS .. "/" .. name, MAX_STATE_BYTES))
				if s then
					if name ~= s.id .. ".json" then s.native_eligible = false end
					-- Resume needs the omp session file: an exited session without one has no card.
					if s.tracking and board.exited(s, now) then
						local file = s.session_file
						s.missing = file == nil or not tern.fs.exists(file)
					end
					table.insert(list, s)
				end
			end
		end
	end
	local rows = feed(now)
	feed_fresh = rows ~= nil
	inspect_panes(rows, list, now)
	local inv = inventory
	if not rows and inv and now - inv.at <= 30 then
		-- No window reports agents: the daemon's omp panes, working or idle.
		agents.observe(daemon_memory, inv.list, now, inv.quiet)
		rows = agents.rows(daemon_memory)
	end
	if rows then
		list = board.with_agents(list, rows, omp_of, now, feed_fresh, WINDOWS)
	end
	sessions = list
	local dropped = false
	if not writing then
		cfg, dropped = config.read(read_json(CONFIG_FILE, MAX_CONFIG_BYTES))
	end
	local m = read_json(MODELS_FILE, MAX_CONFIG_BYTES)
	local roles, names = {}, {}
	if type(m) == "table" then
		for _, r in (if type(m.roles) == "table" then m.roles else {}) do
			if type(r) == "table" and type(r.id) == "string" and type(r.model) == "string" then
				table.insert(roles, { id = r.id, model = r.model })
			end
		end
		for _, n in (if type(m.models) == "table" then m.models else {}) do
			if type(n) == "string" then
				table.insert(names, n)
			end
		end
	end
	models = { roles = roles, models = names }
	local p = prefs()
	sync_followups(p, now)
	model = board.build(sessions, p, board_settings(), now)
	scanned_at = now
	return {
		now = now,
		present = present,
		rows = if feed_fresh then rows else nil,
		prefs = p,
		legacy_config = dropped == true,
	}
end

-- Saves and deletes what a scan found out of date. Only with a board open.
local function tidy(found: Scan)
	local now = found.now
	if found.legacy_config then
		save_config(true)
	end
	-- Forget prefs of cards that are gone: a session whose file is gone, an agent
	-- the window feed no longer lists (see board.can_prune).
	local p = found.prefs
	local present = found.present
	if present and board.can_prune(found.rows, omp_of) then
		local known = present :: { [string]: boolean }
		for _, s in sessions do
			known[s.id] = true
		end
		if board.prune(p, known) then save_prefs(p) end
	end
	-- Crashed untracked sessions, and tracked ones exited past the retention,
	-- once they have qualified for a while; never one Tern shows in a pane.
	local running: { [string]: boolean } = {}
	local inv = inventory
	for _, id in (if inv then inv.ids else omp_of) do
		if type(id) == "string" then
			running[id] = true
		end
	end
	for _, id in board.due(watching, model.remove, running, now, last_check) do
		remove_files(id)
	end
	last_check = now
end

-- Forgets the boards whose pane is gone. Tern versions with `unmount` say so at once (below), and still list the
-- pane of a closed block for a while; older ones have only the list.
local function drop_closed()
	local live: { [number]: boolean } = {}
	for _, p in tern.pane.list() do
		live[p.pane] = true
	end
	for pane in blocks do
		if not live[pane] then
			blocks[pane] = nil
		end
	end
end

local function load()
	drop_closed()
	local found = scan()
	if next(blocks) ~= nil then
		tidy(found)
	end
end

-- What the board shows, as plain data, for scripts that compare it with the state files.
local function export()
	local groups = {}
	local now = os.time()
	local bundled = extension.state().state == "ours"
	for _, g in model.groups do
		local cards = tern.json.array()
		for _, c in g.cards do
			local s = c.session
			local cols = tern.json.array()
			for _, col in s.columns do
				local items = tern.json.array()
				local src: { board.Item } = col.items or {}
				for _, it in src do
					table.insert(items, it.text)
				end
				table.insert(cols, { id = col.id, text = col.text or tern.json.null, items = items, status = col.status })
			end
			table.insert(cards, {
				id = s.id,
				title = s.title,
				tracking = s.tracking,
				activity = s.activity,
				attention = c.attention or tern.json.null,
				ask = c.ask or tern.json.null,
				turn = s.turn,
				columns = cols,
				restart = bundled and board.outdated(s, now),
			})
		end
		groups[g.id] = cards
	end
	local text = tern.json.encode({ total = model.total, groups = groups }, true)
	if text ~= exported then
		pcall(tern.fs.write, EXPORT, text)
		exported = text
	end
end

local function render_all()
	drop_closed()
	for _, b in blocks do
		b.cx:render()
	end
end

refresh = function()
	local ok, err = pcall(function()
		load()
	end)
	if not ok then
		tern.log.error("session-board refresh failed:", err)
	end
	pcall(export)
	render_all()
	if tern.chrome then
		tern.chrome.refresh()
	end
end

-- Runs with no board open too: the widget and the status line count from it.
local function loop()
	tern.timer(if next(blocks) == nil then BACKGROUND_MS else TICK_MS, loop)
	refresh()
end

-- ---- the widget ----

-- This machine's name: when the focused pane's host offers no such widget, Tern shows another host's.
local machine: string? = nil

-- Offers the counts to the widget bar of every window attached to this host. Again to rename it.
local function offer_widget()
	-- Older Tern versions have no widgets in the host half.
	if not tern.chrome then
		return
	end
	tern.chrome.widget("board", {
		name = i18n.t("window.board"),
		description = i18n.t("widget.description"),
		icon = "columns",
		render = function(): WidgetView?
			local view = board.summary(model, machine)
			return {
				text = view.text, tone = view.tone, title = view.title, command = "plugin." .. tern.plugin.id .. ".open",
			}
		end,
	})
end

-- ---- writing to the board folder ----

-- Writes `value` as JSON to `path` atomically: a dot-named sibling renamed into place.
local sequence = 0
local function write_json(path: string, value: any, after: ((boolean) -> ())?)
	local dir = string.match(path, "^(.*)/[^/]+$") or "."
	local name = string.match(path, "([^/]+)$") or path
	sequence += 1
	local tmp = dir .. "/." .. name .. "." .. math.floor(tern.now()) .. "-" .. sequence .. ".tmp"
	local argv = { "mv", "-f", tmp, path }
	local opts: ProcessOptions = { timeout_ms = 5000 }
	if WINDOWS then
		argv = { "pwsh.exe", "-NoProfile", "-NonInteractive", "-Command", [[
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion -lt [semver]'7.2.0') { throw 'PowerShell 7.2+ required' }
[IO.File]::Move($env:BOARD_TMP, $env:BOARD_DEST, $true)
]] }
		opts.env = { BOARD_TMP = tmp, BOARD_DEST = path }
	end
	local function finish(ok: boolean, detail: string)
		if not ok then
			pcall(tern.fs.remove, tmp)
			tern.log.error("session-board: writing", path, "failed:", detail)
		end
		if after then after(ok) end
	end
	local started, err = pcall(function()
		tern.fs.mkdir(dir)
		tern.fs.write(tmp, tern.json.encode(value, true) .. "\n")
		tern.process.run(argv, opts, function(r: ProcessResult)
			finish(r.status == 0, r.stderr)
		end)
	end)
	if not started then finish(false, tostring(err)) end
end

local function request(id: string, action: string, after: (boolean) -> ())
	write_json(CONTROL .. "/" .. id .. ".json", {
		schema = "omp-session-board/control@1",
		-- A pre-mode backend ignores track-actions; it would treat track as full consent.
		action = if action == "track" and cfg and cfg.trackingMode == "actions" then "track-actions" else action,
		at = os.date("!%Y-%m-%dT%H:%M:%S.000Z"),
	}, after)
end

-- Starting pwsh can take longer than the gap between edits. Keep new edits
-- in memory and publish them in order; never retry an old shared file.
save_config = function(migration: boolean?)
	local c = cfg
	if not c then return end
	if writing then
		dirty = true
		return
	end
	writing = true
	write_json(CONFIG_FILE, config.encode(c, tern.json.array), function(ok)
		writing = false
		if dirty then
			dirty = false
			save_config()
		elseif ok or not migration then
			refresh()
		end
	end)
end

-- A surviving child publishes the first edit, but its callback belongs to
-- this VM. Never replay a stale copy over another editor's config on reload.
tern.on("unload", function(cx: EffectCx)
	if dirty then cx:toast("warning", i18n.t("toast.unsaved_settings")) end
	if pending_keep_off then cx:toast("warning", i18n.t("toast.interrupted_keep_off")) end
end)

-- ---- actions ----

local function find(id: string): board.Session?
	for _, s in sessions do
		if s.id == id then
			return s
		end
	end
	return nil
end

local function toast(cx: BlockCx, level: string, text: string, sub: string?)
	cx:toast(level :: any, text, sub)
end

local function mark_seen(s: board.Session)
	local p = prefs()
	if p.seen[s.id] ~= s.since then
		p.seen[s.id] = s.since
		save_prefs(p)
	end
end

-- A host process has no implicit pane. Scope widget inspections to the sender.
local function tern_cli(args: { string }, done: (ProcessResult) -> ())
	local argv = { "tern" }
	for _, a in args do
		table.insert(argv, a)
	end
	local ok, err = pcall(function()
		tern.process.run(argv, { timeout_ms = 10000 }, done)
	end)
	if not ok then
		done({ status = -1, stdout = "", stderr = tostring(err), timed_out = false })
	end
end

local function editing_panes(): { number }
	local editing = tern.json.array()
	for pane, block in blocks do
		if block.state.mode == "settings" then table.insert(editing, pane) end
	end
	return editing
end

-- A window key can be shared by several clients. Only the requesting window
-- moves focus; the host verifies the file and connection, never runs `focus`.
local instance = tostring(os.time()) .. ":" .. tostring(tern.now())
local function widget_message(ev: HostMessage, how: string): any
	local data = ev.data
	local client = ev.client
	local window = ev.window
	local route: string? = nil
	if data.version ~= nil then
		if data.version ~= summary.VERSION or not tern.sha256 then return { version = summary.VERSION } end
		-- Bind the card to this plugin instance and the sending connection,
		-- including for Hosts with no actionable sessions.
		route = tern.sha256(instance .. "\0" .. tostring(client) .. "\0" .. tostring(window))
		if data.op ~= "summary" and data.route ~= route then return false end
	elseif data.op == "summary" then
		return { version = summary.VERSION }
	end
	if data.op == "open_how" then return summary.open_how(data, how, route, editing_panes) end
	local receipt = data.op == "visited"
	local function action(s: board.Session, file: string): string?
		if type(client) ~= "number" or not window or not tern.sha256 or not s.pane or omp_of[s.pane] ~= s.id
			or navigation.file(s, pane_files) ~= file then return nil end
		-- The live feed and background inventory can arrive in either order.
		if s.kind == "agent" and feed_fresh and s.file_digest ~= tern.sha256(file) then return nil end
		return tern.sha256(navigation.key(s, file, client, receipt))
	end
	if data.op == "summary" then
		local now = os.time()
		return {
			version = summary.VERSION, route = route,
			data = if now >= scanned_at and now - scanned_at <= agents.STALE_S
				then board.widget_data(model, machine, locations, pane_files, action, now, data.follow ~= true) else nil,
		}
	elseif data.op == "widget" then
		local view = board.summary(model, machine)
		local generation = if type(data.generation) == "number" then data.generation else nil
		return {
			text = view.text, tone = view.tone, title = view.title,
			card = board.widget_card(model, machine, locations, pane_files, action, os.time(), generation),
		}
	end
	if type(client) ~= "number" or not window or type(data.id) ~= "string" or type(data.key) ~= "string" then return false end
	local function current(): (board.Session?, string?)
		local s = find(data.id)
		if not s or board.exited(s, os.time()) or prefs().archived[s.id] then return nil, nil end
		local file = if s.pane then pane_files[s.pane] else nil
		if not file or action(s, file) ~= data.key then return nil, nil end
		return s, file
	end
	local _, file = current()
	if not file then return false end
	tern_cli({ "inspect", "--window", window, "--json" }, function(r)
		local ok, tree = pcall(tern.json.decode, r.stdout)
		local pane, shared, tab = navigation.target(if r.status == 0 and ok then tree else nil, data.id, file, client, window)
		local s, live_file = current()
		if not pane or not s or live_file ~= file or (s.kind == "agent" and s.pane ~= pane) then
			if not shared then inspected_at = 0 end
			ev:reply(false)
			return
		end
		local witness: number? = nil
		if s.kind == "board" then
			local source = board.parse(read_json(SESSIONS .. "/" .. s.id .. ".json", MAX_STATE_BYTES))
			local matches, reported = navigation.matches(s, source, os.time())
			if not matches then
				ev:reply(false)
				return
			end
			if reported == pane then witness = tab end
		end
		local unread = navigation.unread(s, prefs().seen[s.id], receipt)
		if not receipt then
			ev:reply({ route = route, file = tern.sha256(file), pane = pane, tab = witness, unread = unread, shared = shared })
		elseif data.pane == pane and unread then
			mark_seen(s)
			ev:reply(true)
			refresh()
		else
			ev:reply(false)
		end
	end)
	return nil
end

local function go(cx: BlockCx, s: board.Session)
	local pane = s.pane
	if not pane then
		toast(cx, "error", i18n.t("toast.no_pane"))
		return
	end
	mark_seen(s)
	tern_cli({ "focus", tostring(math.floor(pane)) }, function(r)
		if r.status ~= 0 then
			toast(cx, "error", i18n.t("toast.go_failed", { title = s.title }), (string.gsub(r.stderr, "%s+$", "")))
		end
	end)
end

-- Opens a tab in the board's own Tern session running the session's resume command.
local function resume(cx: BlockCx, s: board.Session)
	if #s.resume_argv == 0 then
		toast(cx, "error", i18n.t("toast.no_resume", { title = s.title }))
		return
	end
	local p = prefs()
	p.archived[s.id] = nil
	save_prefs(p)
	tern_cli({ "ls", "--json" }, function(r)
		local target: string? = nil
		local ok, tree = pcall(tern.json.decode, r.stdout)
		if ok and type(tree) == "table" then
			for _, sess in (if type(tree.sessions) == "table" then tree.sessions else {}) do
				for _, tab in (if type(sess.tabs) == "table" then sess.tabs else {}) do
					for _, blk in (if type(tab.blocks) == "table" then tab.blocks else {}) do
						if blk.id == cx.pane then
							target = sess.name
						end
					end
				end
			end
		end
		local args = { "new", "tab" }
		if target then
			table.insert(args, target)
		end
		for _, a in { "--cwd", s.resume_cwd, "--" } do
			table.insert(args, a)
		end
		for _, a in s.resume_argv do
			table.insert(args, a)
		end
		tern_cli(args, function(r2)
			if r2.status ~= 0 then
				toast(cx, "error", i18n.t("toast.resume_failed", { title = s.title }), (string.gsub(r2.stderr, "%s+$", "")))
			else
				toast(cx, "success", i18n.t("toast.resuming", { title = s.title }), if target then i18n.t("toast.new_tab", { target = target }) else nil)
			end
		end)
	end)
end

local function request_failed(cx: BlockCx, s: board.Session)
	toast(cx, "error", i18n.t("toast.control_failed", { title = s.title }))
end

-- Publish one request at a time, including on Windows where each move
-- starts pwsh. Never discard history or turn off Keep exited on a failed move.
local function untrack(cx: BlockCx, targets: { board.Session }, keep_off: boolean)
	if keep_off then
		if pending_keep_off then return end
		pending_keep_off = true
	end
	local function finish(ok: boolean)
		if keep_off then
			pending_keep_off = false
			local c = cfg
			if ok and c then
				config.apply(c, "keepExited", false)
				save_config()
			end
		end
		refresh()
	end
	local function publish(index: number)
		local s = targets[index]
		if not s then
			finish(true)
			return
		end
		local exited = board.exited(s, os.time())
		local function unchanged(): boolean
			local current = board.parse(read_json(SESSIONS .. "/" .. s.id .. ".json", MAX_STATE_BYTES))
			if board.same_exit(s, current, os.time()) then return true end
			finish(false)
			toast(cx, "error", i18n.t("toast.exit_changed", { title = s.title }))
			return false
		end
		if exited and not unchanged() then return end
		request(s.id, "untrack", function(ok)
			if not ok then
				finish(false)
				request_failed(cx, s)
				return
			end
			if exited then
				if not unchanged() then return end
				remove_files(s.id)
				local p = prefs()
				p.archived[s.id], p.seen[s.id] = nil, nil
				save_prefs(p)
			end
			publish(index + 1)
		end)
	end
	publish(1)
end

local function exited_tracked(): { board.Session }
	local out = {}
	local now = os.time()
	for _, s in sessions do
		if s.tracking and board.exited(s, now) then
			table.insert(out, s)
		end
	end
	return out
end

local function run_confirm(state: BlockState, cx: BlockCx)
	local c = state.confirm
	state.confirm = nil
	if not c then
		return
	end
	if c.act == "update" then
		update.install()
	elseif c.act == "untrack" then
		local s = find(c.value)
		if s then
			untrack(cx, { s }, false)
			return
		end
	elseif c.act == "keep_off" and cfg then
		untrack(cx, exited_tracked(), true)
		return
	end
	refresh()
end

-- How the board and its settings open (settings.Ui), kept in tern.kv for both halves.
local UI_DEFAULTS: settings.Ui = { settings_view = "page", open_how = "beside" }
local UI_VALUES: { [string]: { [string]: boolean } } = {
	settings_view = { page = true, window = true },
	open_how = { beside = true, glimpse = true },
}
ui_prefs = table.clone(UI_DEFAULTS)

local function load_ui_prefs()
	local loaded, native_pref = pcall(tern.kv.get, "native")
	ui_prefs.native = loaded and native_pref == true
	local available, semantic_pref = pcall(tern.kv.get, "semantic")
	ui_prefs.semantic = ui_prefs.native == true and available and semantic_pref == true
	for key, allowed in UI_VALUES do
		local ok, v = pcall(tern.kv.get, key)
		local value = if ok and type(v) == "string" and allowed[v] then v else (UI_DEFAULTS :: any)[key]
		;(ui_prefs :: any)[key] = value
	end
end

local function set_ui_pref(key: string, value: any)
	local v = if type(value) == "string" and UI_VALUES[key][value] then value else (UI_DEFAULTS :: any)[key]
	;(ui_prefs :: any)[key] = v
	local ok, err = pcall(function()
		tern.kv.set(key, if v == (UI_DEFAULTS :: any)[key] then nil else v)
	end)
	if not ok then
		tern.log.error("session-board: saving", key, "failed:", err)
	end
end

-- The board's shortcut in effect, which the window half keeps in tern.kv (Tern's keymap is read in windows only).
local function load_open_keys()
	local ok, v = pcall(tern.kv.get, "open_keys")
	local keys: { string }? = nil
	if ok and type(v) == "table" then
		keys = {}
		for _, chord in v do
			if type(chord) == "string" then
				table.insert(keys :: { string }, chord)
			end
		end
	end
	ui_prefs.open_keys = keys
end

local function apply_setting(cx: BlockCx, state: BlockState, row: string, value: any)
	if row == "native" or row == "semantic" then
		local enabled = value == true
		if row == "semantic" and enabled and not ui_prefs.native then return end
		local ok, err = pcall(function()
			if row == "native" and not enabled then tern.kv.set("semantic", nil) end
			tern.kv.set(row, if enabled then true else nil)
		end)
		if not ok then
			tern.log.error("session-board: saving follow-ups failed:", err)
			toast(cx, "error", i18n.t("toast.follow_save_failed"))
			if enabled then return end
		end
		if row == "native" then
			ui_prefs.native = enabled
			if not enabled then ui_prefs.semantic = false end
		else
			ui_prefs.semantic = enabled
		end
		refresh()
		return
	end
	if row == "cardWidth" or row == "cardCustom" then
		local key = if row == "cardWidth" then "card_width" else "card_custom"
		if not pcall(tern.kv.set, key, value) then
			tern.log.error("session-board: failed to save", key)
		end
		render_all()
		return
	end
	if row == "settingsView" or row == "openHow" then
		set_ui_pref(if row == "settingsView" then "settings_view" else "open_how", value)
		render_all()
		return
	end
	if row == "language" then
		-- The board's own language, kept in tern.kv for both halves; "tern" (or Reset) follows Tern.
		local picked = i18n.set_language(if value == "tern" then nil else value)
		local ok, err = pcall(function()
			tern.kv.set("language", picked)
		end)
		if not ok then
			tern.log.error("session-board: saving the language failed:", err)
		end
		offer_widget()
		refresh()
		return
	end
	if string.sub(row, 1, 2) == "u:" then
		local defaults: { [string]: any } = { ["u:every"] = release.DEFAULT_INTERVAL, ["u:channel"] = "release", ["u:auto"] = false }
		if value == nil then
			value = defaults[row]
		end
		update.apply(row, value)
		return
	end
	local c = cfg
	if not c then
		return
	end
	if row == "keepExited" and value == false and c.keepExited then
		local n = #exited_tracked()
		state.confirm = {
			act = "keep_off",
			value = "",
			labels = function()
				return i18n.t("confirm.keep_off_title"),
					if n > 0 then i18n.t("confirm.keep_off_delete", { count = n }) else i18n.t("confirm.keep_off_empty"),
					if n > 0 then i18n.t("confirm.delete_count", { count = n }) else i18n.t("confirm.turn_off")
			end,
		}
		return
	end
	if value == nil then
		-- Reset to the default.
		local defaults: { [string]: any } = {
			autoTrack = false,
			keepExited = true,
			exitedDays = 7,
			idle = 30,
			model = "@smol",
			fallback = "none",
			historyK = config.HISTORY_TOKENS // 1000,
			retries = 4,
			retryMinutes = 5,
			retryExp = true,
		}
		value = defaults[row]
		if value == nil then
			return
		end
	end
	if config.apply(c, row, value) then
		if row == "colAdd" then
			-- Open the new column's page.
			local p = config.active(c)
			local last = if p then p.columns[#p.columns] else nil
			if last then
				state.set.page = settings.column_page(last)
			end
		end
		save_config()
	end
end

local function board_action(state: BlockState, act: string, value: string?, cx: BlockCx)
	if act == "settings" then
		state.mode = "settings"
		state.model_menu = false
		return
	elseif act == "jump" and value then
		state.collapsed[value] = false
		tern.timer(80, function()
			cx:frame({ { "reveal", "main.body." .. value, "start" } })
		end)
		return
	elseif string.sub(act, 1, 6) == "model:" then
		state.model_menu = false
		apply_setting(cx, state, "model", string.sub(act, 7))
		return
	elseif act == "cancel" then
		state.confirm = nil
		return
	elseif act == "update" then
		local info = update.info()
		local p = info.pending
		if p and not info.installing and not info.checkout then
			state.confirm = {
				act = "update",
				value = p.ref,
				labels = function()
					return i18n.t("confirm.update_title", { version = p.label }),
						i18n.t("confirm.update_body", { installed = release.installed(info) }), i18n.t("head.update")
				end,
			}
		end
		return
	elseif act == "confirm" then
		run_confirm(state, cx)
		return
	end
	if (act == "dismiss" or act == "restore") and value then
		local id, revision = string.match(value, "^([^:]+):(.+)$")
		local s = if id then find(id) else nil
		if not s or not s.hint or s.hint.passive or s.hint.revision ~= revision then return end
		local p = prefs()
		local marks = p.dismissed :: { [string]: string }
		if act == "dismiss" then
			followups.dismiss(marks, s.id, s.hint.revision)
		elseif marks[s.id] == revision then
			marks[s.id] = nil
		end
		save_prefs(p)
		refresh()
		return
	end
	local s = if value then find(value) else nil
	if not s then
		return
	end
	if act == "go" then
		go(cx, s)
	elseif act == "resume" then
		resume(cx, s)
	elseif act == "hide" or act == "show" then
		local p = prefs()
		if act == "hide" then
			p.archived[s.id] = true
		else
			p.archived[s.id] = nil
		end
		save_prefs(p)
	elseif act == "track" then
		local id = s.omp_id
		if not id then
			toast(cx, "error", i18n.t("toast.only_omp"))
		else
			request(id, "track", function(ok)
				if not ok then
					request_failed(cx, s)
				elseif s.kind ~= "agent" then
					toast(cx, "info", i18n.t("toast.tracking", { title = s.title }), i18n.t("toast.tracking_body"))
				elseif extension.state().state == "ours" then
					toast(cx, "info", i18n.t("toast.track_on_restart", { title = s.title }), i18n.t("toast.restart_body"))
				else
					toast(cx, "info", i18n.t("toast.track_pending", { title = s.title }), release.omp_status(extension.state()))
				end
			end)
		end
	elseif act == "stop" or act == "delete" then
		local title = s.title
		state.confirm = {
			act = "untrack",
			value = s.id,
			labels = function()
				if act == "delete" then
					return i18n.t("confirm.delete_title", { title = title }), i18n.t("confirm.delete_body"), i18n.t("confirm.delete")
				end
				return i18n.t("confirm.stop_title", { title = title }), i18n.t("confirm.stop_body"), i18n.t("confirm.stop")
			end,
		}
	end
	refresh()
end

-- Whether `ev` comes from the settings page (the prefs node, in `main` or in `layer`).
local function from_settings(ev: UiEvent): boolean
	local id = (ev :: any).id
	return type(id) == "string" and string.match(id, "%.prefs$") ~= nil
end

local function on_event(state: BlockState, ev: UiEvent, cx: BlockCx)
	-- The settings window floats over a live board: only its own events go to it.
	local window = ui_prefs.settings_view == "window"
	if state.mode == "settings" and (not window or from_settings(ev)) then
		if ev.ev == "action" and (ev.act == "confirm" or ev.act == "cancel") then
			board_action(state, ev.act, nil, cx)
			return
		end
		local out = settings.event(state.set, cfg, ev)
		if out.kind == "close" then
			state.mode = "board"
		elseif out.kind == "apply" then
			apply_setting(cx, state, out.row, out.value)
		end
		return
	end
	if ev.ev == "toggle" then
		local key = ev.key
		if type(key) == "string" then
			local id = string.match(key, "^s%-(.+)$")
			if id then
				state.open[id] = not ev.collapsed
				local s = find(id)
				if s and s.tracking and not ev.collapsed then
					mark_seen(s)
				end
			elseif key == "model" then
				state.model_menu = ev.open == true
			else
				state.collapsed[key] = ev.collapsed == true
			end
		end
		return
	end
	if ev.ev == "action" and type(ev.act) == "string" then
		board_action(state, ev.act, if type(ev.value) == "string" then ev.value else nil, cx)
	end
end

local function head_info(cx: BlockCx, vs: BlockState): view.HeadInfo
	local current = if cfg then cfg.writerModel else "@smol"
	local resolved: string? = nil
	local options = {}
	for _, r in models.roles do
		table.insert(options, { id = r.id, label = r.id, detail = r.model })
		if r.id == current then
			resolved = r.model
		end
	end
	local found = false
	for _, o in options do
		found = found or o.id == current
	end
	if not found then
		table.insert(options, 1, { id = current, label = current, detail = i18n.t("head.current") })
	end
	local short = if resolved then string.match(resolved, "([^/]+)$") else nil
	local now = os.time()
	local notices: { string } = {}
	if native.unavailable then table.insert(notices, i18n.t("follow.unavailable")) end
	if not feed_fresh then
		table.insert(notices, if inventory
			then i18n.t("notice.no_feed_inventory")
			else i18n.t("notice.no_feed"))
	end
	local link = extension.state()
	if link.state == "ours" then
		local outdated = 0
		for _, s in sessions do
			if board.outdated(s, now) then outdated += 1 end
		end
		if outdated > 0 then
			table.insert(notices, i18n.t("notice.restart", { count = outdated, version = board.VERSION }))
		end
	end
	if link.state == "failed" or link.state == "unlinked" then
		table.insert(notices, release.omp_status(link))
	end
	return {
		model = current,
		model_label = if short and cx.cols >= NARROW_COLS then i18n.t("head.resolved_model", { role = current, model = short }) else current,
		model_options = options,
		wide = cx.cols >= NARROW_COLS,
		notices = notices,
		offer = release.offer(update.info()),
		bundled = link.state == "ours",
		home = HOME,
		now = now,
	}
end

-- Group names and fallback session titles are resolved while loading. Tern
-- renders the open blocks itself after this event, using the refreshed model.
tern.on("locale", function()
	load()
	offer_widget()
end)

tern.block.define("board", {
	font = "sans",
	init = function(cx: BlockCx, _args: { string }, saved: any): BlockState
		local s: { [string]: any } = if type(saved) == "table" then saved else {}
		local collapsed: { [string]: boolean } = {}
		for _, g in board.GROUPS do
			collapsed[g.id] = not g.open
		end
		for k, v in (if type(s.collapsed) == "table" then s.collapsed else {}) do
			collapsed[tostring(k)] = v == true
		end
		local open: { [string]: boolean } = {}
		for k, v in (if type(s.open) == "table" then s.open else {}) do
			open[tostring(k)] = v == true
		end
		local state: BlockState = {
			mode = "board",
			collapsed = collapsed,
			open = open,
			model_menu = false,
			confirm = nil,
			set = settings.new(),
		}
		blocks[cx.pane] = { state = state, cx = cx }
		pcall(load)
		return state
	end,
	unmount = function(_state: BlockState, cx: BlockCx)
		blocks[cx.pane] = nil
	end,
	title = function(state: BlockState): string?
		return if state.mode == "settings" and ui_prefs.settings_view == "page" then i18n.t("view.settings_title") else view.title(model)
	end,
	view = function(state: BlockState, cx: BlockCx): BlockView
		local dock: Node? = if state.confirm then view.confirm(state.confirm) else nil
		local board_view = function(): Node
			return view.main(model, head_info(cx, state), state, board_settings())
		end
		if state.mode == "settings" then
			load_open_keys()
			ui_prefs.card_px, ui_prefs.card_mode = width.read(tern.kv.get)
			ui_prefs.machine = machine
			local page = settings.view(cfg, models, state.set, DIR, update.info(), os.time(), ui_prefs)
			if ui_prefs.settings_view == "window" then
				-- In the layer, Tern draws the page as a settings window over the board.
				return { main = board_view(), layer = tern.ui.col({ page }), dock = dock }
			end
			return { main = tern.ui.col({ page }), dock = dock }
		end
		return { main = board_view(), dock = dock }
	end,
	event = on_event,
	key = function(state: BlockState, key: Key, cx: BlockCx): boolean?
		if state.confirm then
			if key.name == "escape" then
				state.confirm = nil
			elseif key.name == "enter" then
				run_confirm(state, cx)
			end
			return nil
		end
		if state.mode == "settings" then
			local out = settings.key(state.set, key)
			if out.kind == "close" then
				state.mode = "board"
			elseif out.kind == "apply" then
				apply_setting(cx, state, out.row, out.value)
			end
			return nil
		end
		return false
	end,
	save = function(state: BlockState): any
		local open: { [string]: boolean } = {}
		for k, v in state.open do
			if v then
				open[k] = true
			end
		end
		return { collapsed = state.collapsed, open = if next(open) == nil then tern.json.null else open }
	end,
})

update.on_change(render_all)
extension.on_change(render_all)
update.start()

-- A config.json from before 0.5.0 spells out the built-in names in English: drop them now, not only once a
-- board opens, so backends stop copying them into state files.
do
	local c, dropped = config.read(read_json(CONFIG_FILE, MAX_CONFIG_BYTES))
	if c and dropped then
		cfg = c
		save_config(true)
	end
end

-- The board's own language, when the user picked one.
do
	local ok, tag = pcall(tern.kv.get, "language")
	i18n.set_language(if ok then tag else nil)
end
load_ui_prefs()

-- A window opening this host's board asks how this host's settings say to. Older Tern versions have no
-- messages between the halves; the window then uses its own machine's setting.
pcall(function()
	tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
		if type(ev.data) ~= "table" then return nil end
		local op = ev.data.op
		if op == "open_how" or op == "summary" or op == "widget" or op == "locate" or op == "visited" then
			return widget_message(ev, ui_prefs.open_how)
		end
		return nil
	end)
end)

pcall(function()
	local argv = if WINDOWS then { "hostname.exe" } else { "uname", "-n" }
	tern.process.run(argv, { timeout_ms = 5000 }, function(r: ProcessResult)
		local name = string.match(r.stdout, "^%s*(%S+)")
		if r.status == 0 and name then
			machine = name
			if tern.chrome then
				tern.chrome.refresh()
			end
		end
	end)
end)

-- Reads before offering: after a reload Tern keeps the old widget on screen until this one renders.
loop()
offer_widget()
