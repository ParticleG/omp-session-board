--!strict
-- One projection per host. Standard widgets, attached windows and board blocks
-- read it; only an open board runs maintenance or requests full column data.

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
local reminders = require("./reminders")
local settings = require("./settings")
local snapshot = require("./snapshot")
local summary = require("./summary")
local update = require("./update")
local view = require("./view")
local wake = require("./wake")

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
local BACKGROUND_MS = 5000
local MAX_CONFIG_BYTES = 1024 * 1024

local WINDOWS = tern.runtime.os == "windows"
local HOME = tern.getenv("HOME") or tern.getenv("USERPROFILE")

local function root(): string
	local explicit = tern.getenv("OMP_SESSION_BOARD_DIR")
	if explicit and explicit ~= "" then
		return explicit
	end
	local xdg = tern.getenv("XDG_STATE_HOME")
	if xdg and xdg ~= "" then return xdg .. "/omp-session-board" end
	local home = HOME
	local profile_dir = if WINDOWS then tern.getenv("USERPROFILE") else nil
	if profile_dir and profile_dir ~= "" and (not home or home == ""
		or not tern.fs.exists(home .. "/.local/state/omp-session-board/v1")) then
		home = profile_dir
	end
	return (home or "") .. "/.local/state/omp-session-board"
end

local DIR = root() .. "/v1"
local SESSIONS = DIR .. "/sessions"
local CONTROL = DIR .. "/control"
local CONFIG_FILE = DIR .. "/config.json"
local MODELS_FILE = DIR .. "/models.json"
local EXPORT = tern.plugin.data .. "/rendered.json"
-- No stale identity survives a missed inspection, even with a fresh agent feed.
local INSPECT_EVERY_S = 15

type Details = { selected: string?, lease: string?, expanded: { [string]: string } }
type BlockState = {
	mode: string,
	collapsed: { [string]: boolean },
	details: { [string]: Details },
	confirm: view.Confirm?,
	set: settings.State,
}

-- ---- shared data, refreshed by the tick ----

local sessions: { board.Session } = {}
local cfg: config.Config? = nil
local models: settings.Models = { roles = {}, models = {} }
local model: board.Model = board.build({}, { archived = {}, seen = {} }, { keep_exited = true, idle_after_s = 1800 }, 0)
local exported = ""
local feeds: agents.Feeds = {}
local feed_fresh = false
local cache: snapshot.Cache = {}
local source = tern.getenv("HOSTNAME") or tern.getenv("COMPUTERNAME") or ""
local partial = true
local overview: any = nil
local alerts = reminders.new()
local widget: WidgetView? = nil
local published_at = 0
-- What each agent pane runs, from `tern inspect`: its omp session id, or false.
local omp_of: board.OmpOf = {}
-- The daemon's last `tern inspect` answer: its omp panes, and when each last printed.
local inventory: { list: { agents.Raw }, quiet: { [number]: number }, locations: agents.Locations,
	files: { [number]: string }, owners: agents.Owners, tabs: { [number]: number },
	at: number, evidence: guard.Evidence }? = nil
local waking: { [string]: navigation.Binding } = {}
local transitions: agents.Memory = {}
local cleanup_pending = false
local board_epoch = 0
-- The fallback's own record of when each pane's state started.
local daemon_memory: agents.Memory = {}
local inspected_at = 0
local inspecting = false
-- Deletion candidates and when the board first saw each qualify (board.due),
-- and the time of the previous check.
local watching: { [string]: number } = {}
local last_check: number? = nil
local refresh: () -> ()
local save_config: (boolean?) -> ()
local writing, dirty = false, false
local save_state: string? = nil
local blocks: { [number]: { state: BlockState, cx: BlockCx } } = {}

local function read_json(path: string, max: number): any
	local ok, value = pcall(function()
		local text = tern.fs.read(path, max)
		local raw = tern.json.decode(text)
		-- Tern omits null object members. Only absence permits legacy defaults.
		if path == CONFIG_FILE and type(raw) == "table" and string.find(text, ":%s*null") then
			local probe = tern.json.decode((string.gsub(text, ":%s*null", ":false")))
			if raw.trackingMode == nil and probe.trackingMode == false then raw.trackingMode = false end
			if raw.commandShell == nil and probe.commandShell == false then raw.commandShell = tern.json.null end
		end
		return raw
	end)
	return if ok then value else nil
end

local function prefs(): (board.Prefs, boolean)
	local ok, raw = pcall(tern.kv.get, "prefs")
	local p: { [string]: any } = if ok and type(raw) == "table" then raw else {}
	local archived: { [string]: boolean } = {}
	local seen: { [string]: string } = {}
	for k, v in (if type(p.archived) == "table" then p.archived else {}) do
		if v == true then
			archived[tostring(k)] = true
		end
	end
	for k, v in (if type(p.seen) == "table" then p.seen else {}) do
		if type(v) == "string" then
			seen[tostring(k)] = v
		end
	end
	local taskMarks: { [string]: { [string]: board.TaskMark } } = {}
	if type(p.taskMarks) == "table" then
		for id, marks in p.taskMarks do
			if type(id) == "string" and type(marks) == "table" then taskMarks[id] = marks end
		end
	end
	-- An absent preference is normal; an unreadable archive cannot authorize
	-- classification of sessions that may have been hidden.
	local known = ok and (raw == nil or type(raw) == "table")
		and (p.archived == nil or p.archived == tern.json.null or type(p.archived) == "table")
	if type(p.archived) == "table" then
		for _, value in p.archived do
			if type(value) ~= "boolean" then known = false; break end
		end
	end
	return { archived = archived, seen = seen, taskMarks = taskMarks, unavailable = not known }, known
end

local function save_prefs(p: board.Prefs)
	if p.unavailable then return end
	local function obj(t: { [string]: any }): any
		return if next(t) == nil then tern.json.null else t
	end
	tern.kv.set("prefs", { archived = obj(p.archived), seen = obj(p.seen), taskMarks = obj(p.taskMarks or {}) })
end

-- Store a disposition and the task revision only, never a copy of its text.
-- A fresh revision or opting out invalidates a mark even with no board open.
local function reconcile_marks(p: board.Prefs, list: { board.Session }, now: number)
	local all = p.taskMarks
	if not all or not next(all) then return end
	local changed = false
	for _, session in list do
		local marks = all[session.id]
		if not marks or session.kind ~= "board" then continue end
		if not session.tracking or session.analysis == "analyzed" then
			for id, mark in marks do
				local valid = false
				if type(mark) == "table" and (mark.action ~= "later" or (type(mark.untilAt) == "number" and mark.untilAt > now)) then
					-- A native mark survives a cold cache, a relay turn and a
					-- resume. It cannot match a Writer's timestamp revision.
					valid = not session.tracking and id == "native" and #session.tasks == 0
						and type(mark.revision) == "string" and string.sub(mark.revision, 1, 7) == "native:"
					for _, task in session.tasks do
						if id == task.id and mark.revision == task.revision then
							valid = true
							break
						end
					end
				end
				if not valid then
					marks[id] = nil
					changed = true
				end
			end
			if not next(marks) then all[session.id] = nil end
		end
	end
	if changed then save_prefs(p) end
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

-- Deletes a session's state file and the writer's conversation. Only for a
-- session no backend runs for: a live one would write them again.
local function remove_files(id: string)
	pcall(tern.fs.remove, SESSIONS .. "/" .. id .. ".json")
	pcall(tern.fs.remove, SESSIONS .. "/." .. id .. ".rev")
	cache[id] = nil
	pcall(tern.fs.remove, DIR .. "/writers/" .. id .. ".jsonl")
end

-- A client may disconnect without sending a last event. Reuse the daemon's
-- regular inventory rather than polling each inspector or persisting leases.
local function retire_clients(clients: any)
	if not next(blocks) or type(clients) ~= "table" then return end
	local live: { [string]: boolean } = {}
	for _, client in clients do
		if type(client) == "table" and type(client.conn) == "number" then live["client:" .. client.conn] = true end
	end
	if not next(live) then return end
	for _, block in blocks do
		for key in block.state.details do
			if string.sub(key, 1, 7) == "client:" and not live[key] then block.state.details[key] = nil end
		end
	end
end

-- Each action that can start a second process or remove history needs a
-- *new* inventory. A transport error is distinct from a host with no agents.
local function inspect(done: (board.OmpOf?, { agents.Raw }?, { [number]: number }?, any) -> ())
	local argv = { "tern", "inspect", "--json" }
	local ok = pcall(tern.process.run, argv, { timeout_ms = 4000 }, function(r: ProcessResult)
		local decoded, tree = pcall(tern.json.decode, r.stdout)
		if r.status == 0 and decoded then
			local list, quiet, ids, valid = agents.from_inspect(tree, os.time())
			if valid then
				retire_clients(tree.clients)
				done(ids, list, quiet, tree)
				return
			end
		end
		done(nil, nil, nil, nil)
	end)
	if not ok then done(nil, nil, nil, nil) end
end

local function inspect_panes(rows: { agents.Row }?, list: { board.Session }, now: number)
	local old = inventory
	local evidence = guard.evidence(list, rows, now)
	local changed = false
	if old then
		if now < old.at or now - old.at > INSPECT_EVERY_S then
			inventory = nil
			omp_of = {}
		else
			omp_of, changed = guard.align(omp_of, old.files, old.evidence, evidence, tern.sha256, old.owners)
		end
	end
	-- An empty feed on startup can still have sleeping panes without snapshots.
	local wait = if changed then 1 elseif rows and board.resolved(rows, omp_of) and inventory then INSPECT_EVERY_S else 5
	if inspecting or (now >= inspected_at and now - inspected_at < wait) then return end
	inspected_at, inspecting = now, true
	inspect(function(ids, observed, quiet, tree)
		inspecting = false
		if ids and observed and quiet and tree then
			local files, owners = agents.inventory(tree, ids)
			local locations, tabs = agents.locations(tree)
			omp_of = ids
			inventory = { list = observed, quiet = quiet, locations = locations, tabs = tabs,
				files = files, owners = owners, at = os.time(), evidence = evidence }
		else
			omp_of, inventory = {}, nil
		end
		refresh()
	end)
end

local function load_models()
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
end

local function identify_missing(s: board.Session, now: number)
	local file = s.session_file
	s.missing = s.tracking and board.exited(s, now) and (not file or not tern.fs.exists(file))
end

local function cleanup(due: { string })
	if cleanup_pending or not next(due) then return end
	local epoch = board_epoch
	cleanup_pending = true
	inspect(function(ids)
		cleanup_pending = false
		local now = os.time()
		if not ids or epoch ~= board_epoch or not next(blocks) or not last_check or now - last_check > board.WATCH_GAP_S then
			last_check = nil
			return
		end
		local running = guard.running(ids)
		local current = {}
		for _, id in due do
			if watching[id] and not running[id] then
				local s = snapshot.read(SESSIONS, id, true, read_json)
				if s then
					identify_missing(s, now)
					table.insert(current, s)
				end
			end
			watching[id], cache[id] = nil, nil
		end
		for _, id in board.build(current, prefs(), board_settings(), now).remove do
			remove_files(id)
		end
	end)
end

local function maintain(p: board.Prefs, present: { [string]: boolean }?, rows: { agents.Row }?, now: number)
	-- Forget prefs of cards that are gone: a session whose file is gone, an agent
	-- the window feed no longer lists (see board.can_prune).
	local pruned = false
	if present and inventory and not partial and board.can_prune(rows, omp_of) then
		local known = present :: { [string]: boolean }
		for _, s in sessions do
			known[s.id] = true
		end
		-- Another window can be between its last report and a reconnect.
		for pane, id in omp_of do
			known[if type(id) == "string" then id else "pane:" .. pane] = true
		end
		for _, map in { p.archived :: { [string]: any }, p.seen :: { [string]: any }, p.taskMarks :: { [string]: any } } do
			for id in map do
				if not known[id] and not (map == p.taskMarks and followups.marked(map[id], now)) then
					map[id] = nil
					pruned = true
				end
			end
		end
	end
	if pruned then
		save_prefs(p)
	end
	-- A missing or stale inventory cannot prove that a candidate isn't running.
	if not inventory or now - inventory.at > INSPECT_EVERY_S then
		last_check = nil
		return
	end
	-- Crashed untracked sessions, and tracked ones exited past the retention,
	-- once they have qualified for a while; never one Tern shows in a pane.
	local due = board.due(watching, model.remove, guard.running(omp_of), now, last_check)
	last_check = now
	cleanup(due)
end

local native = followups.new()
local ui_prefs: settings.Ui
-- Per-host provisioning for a local installation. An explicit user choice in
-- the settings always wins. No credentials or caller-supplied command strings.
local profile = read_json(tern.plugin.data .. "/semantic.json", 4096)
local default_semantic = type(profile) == "table" and profile.enabled == true
local interactive_zsh = type(profile) == "table" and profile.interactiveZsh == true

local sequence = 0
local function token(): string
	sequence += 1
	return tostring(math.floor(tern.now())) .. "-" .. sequence
end

-- Process children can outlive this Host VM. Invalidate the previous permit
-- on reload and the current one on unload, opt-out or a generation change.
local LEASE = tern.plugin.data .. "/semantic.lease"
local function revoke()
	if not pcall(tern.fs.write, LEASE, "null") then
		tern.log.warn("session-board: could not revoke the active model request")
	end
end
if tern.fs.exists(LEASE) then revoke() end

local function helper(input: any, timeout: number, done: (any) -> ())
	local install = tern.getenv("BUN_INSTALL") or (HOME and HOME .. "/.bun")
	local exe = if WINDOWS then "bun.exe" else "bun"
	if install and tern.fs.exists(install .. "/bin/" .. exe) then exe = install .. "/bin/" .. exe end
	local dir = tern.plugin.dir
	local ok = pcall(tern.process.run, { exe, "--no-env-file", "--no-install", dir .. "/omp-extension/src/native-scan.ts" },
		{ cwd = dir, stdin = tern.json.encode(input), timeout_ms = timeout }, function(r: ProcessResult)
			local decoded, rows = pcall(tern.json.decode, r.stdout)
			done(if r.status == 0 and decoded and type(rows) == "table" then rows else nil)
		end)
	if not ok then done(nil) end
end

local function sync_followups(p: board.Prefs, now: number, archive_known: boolean)
	local opts, worker = nil, nil
	if archive_known and ui_prefs.native and ui_prefs.semantic then
		-- The catalog is only a cache invalidation hint. The worker resolves
		-- the current role independently before using a provider.
		local selected = "@smol"
		for _, role in models.roles do
			if role.id == "@smol" then selected = role.model; break end
		end
		opts = { dir = tern.plugin.data, state = DIR, interactiveZsh = interactive_zsh }
		worker = {
			model = selected, cancel = revoke,
			run = function(jobs: { followups.Job }, done: ({ string }?) -> ())
				local permit = tostring(os.time()) .. ":" .. token()
				if not pcall(tern.fs.write, LEASE, tern.json.encode(permit)) then done(nil); return end
				helper({ requests = jobs, semantic = opts, permit = permit }, 65000, function(ids)
					revoke()
					done(ids)
				end)
			end,
		}
	end
	followups.sync(native, sessions, p, archive_known and ui_prefs.native == true, now, function(requests, done)
		helper({ requests = requests, state = DIR, semantic = opts }, 8000, done)
	end, worker)
end

local function drop_closed()
	if not next(blocks) then return end
	local live: { [number]: boolean } = {}
	for _, pane in tern.pane.list() do live[pane.pane] = true end
	for id in blocks do
		if not live[id] then blocks[id] = nil end
	end
	if not next(blocks) then
		board_epoch += 1
		last_check = nil
	end
end

local function load()
	drop_closed()
	local now = os.time()
	local open = next(blocks) ~= nil
	local exists = tern.fs.exists(SESSIONS)
	local list, present, incomplete = snapshot.collect(cache, SESSIONS,
		if exists then tern.fs.list(SESSIONS) else {}, now, not open, read_json)
	if open then
		for _, s in list do identify_missing(s, now) end
	end
	if open or (ui_prefs.native and ui_prefs.semantic) then load_models() end
	local rows = agents.merge(feeds, now)
	feed_fresh = rows ~= nil
	inspect_panes(rows, list, now)
	local inv = inventory
	if rows then
		rows = agents.stabilize(transitions, rows, omp_of, now)
	elseif inv then
		agents.observe(daemon_memory, inv.list, now, inv.quiet)
		rows = agents.rows(daemon_memory)
	end
	partial = incomplete or not feed_fresh or (rows ~= nil and not board.resolved(rows, omp_of))
	if inv then
		for pane, owner in inv.owners do
			local id = omp_of[pane]
			local pending = if type(id) == "string" then waking[id] else nil
			owner.waking = pending ~= nil and pending.pane == pane and pending.file == owner.file
		end
	else
		-- Do not turn a failed or still-pending inspection into evidence of exit.
		for i, s in list do
			if s.session_file and board.exited(s, now) then
				list[i] = board.unavailable(s, "unknown")
				partial = true
			end
		end
	end
	sessions = if rows then board.with_agents(list, rows, omp_of, now, feed_fresh,
		if inv then inv.locations else nil, WINDOWS, if inv then inv.owners else nil) else list
	local dropped = false
	if not writing then
		cfg, dropped = config.read(read_json(CONFIG_FILE, MAX_CONFIG_BYTES))
	end
	local p, archive_known = prefs()
	sync_followups(p, now, archive_known)
	ui_prefs.native_unavailable = native.unavailable
	if open then reconcile_marks(p, sessions, now) end
	model = board.build(sessions, p, board_settings(), now)
	local c = cfg
	local unreadable = nil
	if incomplete then
		unreadable = table.clone(present)
		for _, session in list do unreadable[session.id] = nil end
	end
	reminders.observe(alerts, model, now, c ~= nil and c.notifyForeground, c ~= nil and c.notifyBackground, unreadable)
	if open then
		if dropped then save_config(true) end
		maintain(p, if exists then present else nil, if feed_fresh then rows else nil, now)
	end
	overview = summary.build(model, now, source, partial)
	widget = summary.native(overview)
	published_at = now
end

-- What the board shows, as plain data, for scripts that compare it with the state files.
local function export()
	local groups = {}
	local now = os.time()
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
				lifecycle = s.lifecycle,
				attention = if c.group == "follow" then tern.json.null else c.attention or tern.json.null,
				ask = c.ask or tern.json.null,
				turn = s.turn,
				columns = cols,
				restart = extension.state().state == "ours" and board.outdated(s, now),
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

local function collect()
	local ok = xpcall(load, function(err)
		tern.log.error("session-board refresh failed:", err)
	end)
	if not ok then
		overview, widget, partial, last_check = nil, nil, true, nil
	elseif next(blocks) then
		pcall(export)
	end
end

refresh = function()
	collect()
	tern.chrome.refresh()
	render_all()
end

-- Start once, not once per window. A collapsed/closed board is not a lease on
-- the toolbar. Schedule first so an individual failed refresh cannot stop it.
local function loop()
	tern.timer(if next(blocks) then TICK_MS else BACKGROUND_MS, loop)
	refresh()
end

-- ---- writing to the board folder ----

-- Writes `value` as JSON to `path` atomically: a dot-named sibling renamed into place.
local function write_json(path: string, value: any, after: (boolean) -> ())
	local dir = string.match(path, "^(.*)/[^/]+$") or "."
	local name = string.match(path, "([^/]+)$") or path
	local tmp = dir .. "/." .. name .. "." .. token() .. ".tmp"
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
		after(ok)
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

local function request(cx: BlockCx, id: string, action: string, mode: string?, after: ((boolean) -> ())?)
	write_json(CONTROL .. "/" .. id .. ".json", {
		schema = "omp-session-board/control@1",
		-- A pre-upgrade process must reject an actions-only request even if
		-- it consumes a control left by a newer process after a switch.
		action = if mode == "actions" then "track-actions" else action,
		mode = if mode == "full" then mode else nil,
		at = os.date("!%Y-%m-%dT%H:%M:%S.000Z"),
	}, function(saved)
		if not saved and blocks[cx.pane] then cx:toast("error", i18n.t("toast.control_failed", { title = id })) end
		if after then after(saved) end
	end)
end

-- A second edit can arrive while mv is still in flight. Never let an older
-- rename win, or reload the previous bytes over the latest in-memory edits.
save_config = function(migration: boolean?)
	local c = cfg
	if not c then return end
	if writing then
		dirty = true
		return
	end
	writing, save_state = true, "saving"
	local ok, reason = pcall(function()
		write_json(CONFIG_FILE, config.encode(c, tern.json.array), function(saved)
			writing = false
			if dirty then
				dirty = false
				save_config()
			else
				save_state = if saved then "saved" else "failed"
				if saved or not migration then refresh() end
			end
		end)
	end)
	if not ok then
		writing, save_state = false, "failed"
		tern.log.error("session-board: writing settings failed:", reason)
	end
end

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

-- A host process has no implicit pane. Always address the caller's window,
-- including the empty key of the first window.
local function tern_cli(args: { string }, done: (ProcessResult) -> (), window: string, timeout: number?)
	local argv = { "tern" }
	for _, a in args do
		table.insert(argv, a)
	end
	local pos = table.find(argv, "--") or (#argv + 1)
	table.insert(argv, pos, "--window")
	table.insert(argv, pos + 1, window)
	local ok, err = pcall(function()
		tern.process.run(argv, { timeout_ms = timeout or 10000 }, done)
	end)
	if not ok then
		done({ status = -1, stdout = "", stderr = tostring(err), timed_out = false })
	end
end

local function destination(s: board.Session): string?
	local inv = inventory
	if not inv or not s.location or not s.pane or omp_of[s.pane] ~= s.id then return nil end
	local owner = inv.owners[s.pane]
	if not owner or owner.sleeping ~= (s.lifecycle == "sleeping") or (s.lifecycle and not owner.sleeping) then return nil end
	local file = navigation.file(s, inv.files)
	if file and s.kind == "agent" and feed_fresh and s.file_digest ~= tern.sha256(file)
		and not (owner.sleeping and not s.file_digest) then return nil end
	return file
end

local function wake_key(s: board.Session, client: number?): string?
	if s.lifecycle ~= "sleeping" or not s.pane then return nil end
	local file = destination(s)
	local tab = if inventory then inventory.tabs[s.pane] else nil
	if not file or not tab then return nil end
	return tern.sha256(table.concat({ "wake", tostring(client), s.id, file, tostring(s.pane), tostring(tab) }, "\0"))
end

-- Only copy actionable rows, never mutate the projection shared by clients.
local function for_client(data: any, client: number, canWake: boolean): any
	local result = table.clone(data)
	result.rows = table.clone(data.rows)
	for i, row in data.rows do
		if row.go then
			local s = find(row.id)
			local file = if s then destination(s) else nil
			if s and file then
				local bound = table.clone(row)
				if row.wake then
					bound.key = if canWake then wake_key(s, client) else nil
				elseif not s.lifecycle then
					bound.key = tern.sha256(navigation.key(s, file, client, false))
				end
				result.rows[i] = bound
			end
		end
	end
	return result
end

local function verify(id: string, key: string, client: number, window: string, receipt: boolean, cli: boolean,
	done: (board.Session?, string?, number?, boolean, number?) -> ())
	local function current(): (board.Session?, string?)
		local s = find(id)
		if not s or s.lifecycle or board.exited(s, os.time()) or (not cli and prefs().archived[id]) then return nil, nil end
		local file = destination(s)
		if not file or tern.sha256(navigation.key(s, file, client, receipt)) ~= key then return nil, nil end
		return s, file
	end
	local _, file = current()
	if not file then done(nil, nil, nil, false, nil); return end
	tern_cli({ "inspect", "--json" }, function(r)
		local ok, tree = pcall(tern.json.decode, r.stdout)
		local pane, shared, tab = navigation.target(if ok and r.status == 0 then tree else nil, id, file, client, window, cli)
		local s, path = current()
		if not pane or not s or path ~= file or (s.kind == "agent" and s.pane ~= pane) then
			local blocked = pane == nil and shared
			if not blocked then inspected_at = 0 end
			done(nil, nil, nil, blocked, nil)
			return
		end
		local witness: number? = nil
		if s.kind == "board" then
			local source = snapshot.read(SESSIONS, id, true, read_json)
			if not source or not navigation.matches(s, source, os.time()) then
				done(nil, nil, nil, false, nil)
				return
			end
			-- The merged card's pane is inferred. Require independent agreement
			-- from the live backend before authorizing a fileless remote view.
			if source.pane == pane and s.pane == pane and source.started_at and source.started_at ~= ""
				and source.backend_pid and source.backend_pid > 0 then
				witness = tab
			end
		end
		done(s, file, pane, shared, witness)
	end, window, 4000)
end

-- Across all boards, only the latest Go from each connection may take focus.
local pending_go: { [number]: string } = {}

local function awaken(s: board.Session, key: string, client: number, window: string, cli: boolean,
	current: () -> boolean, done: (navigation.Binding?, boolean) -> ())
	local file = destination(s)
	local pane = s.pane
	local tab = if inventory and pane then inventory.tabs[pane] else nil
	if not file or not pane or not tab or waking[s.id] or (not cli and prefs().archived[s.id])
		or wake_key(s, if cli then nil else client) ~= key then
		done(nil, false)
		return
	end
	local binding: navigation.Binding = { id = s.id, file = file, pane = pane, tab = tab,
		client = client, window = window, cli = cli }
	waking[s.id] = binding
	refresh()
	wake.start(binding, {
		now = tern.now,
		delay = function(ms, nextCheck) tern.timer(ms, nextCheck) end,
		current = current,
		run = function(args, reply)
			tern_cli(args, function(r)
				local ok, answer = pcall(tern.json.decode, r.stdout)
				reply(if r.status == 0 and ok then answer else nil)
			end, window, 4000)
		end,
	}, function(ok, shared)
		waking[s.id] = nil
		inspected_at = 0
		cache[s.id] = nil
		done(if ok then binding else nil, shared)
		refresh()
	end)
end

-- The block has no layout API. CLI focus broadcasts to all clients with
-- this key, so use it only for an unshared window and never as a read receipt.
local function go(s: board.Session, client: number?, window: string, wakeKey: string?, current: () -> boolean, done: (boolean, string?) -> ())
	if not client then done(false, i18n.t("toast.target_changed")); return end
	local file = destination(s)
	if not file then
		pending_go[client] = nil
		done(false, i18n.t("toast.target_changed"))
		return
	end
	local request = token()
	pending_go[client] = request
	local function active(): boolean
		return pending_go[client] == request and current()
	end
	local function focus(pane: number?, shared: boolean)
		if not active() then return end
		if not pane then
			pending_go[client] = nil
			done(false, i18n.t(if shared then "widget.shared_window" elseif wakeKey then "widget.wake_failed" else "toast.target_changed"))
			return
		end
		tern_cli({ "focus", tostring(pane), "--json" }, function(result)
			if pending_go[client] ~= request then return end
			pending_go[client] = nil
			local decoded, answer = pcall(tern.json.decode, result.stdout)
			done(result.status == 0 and decoded and type(answer) == "table" and answer.block == pane)
		end, window, 4000)
	end
	if wakeKey then
		awaken(s, wakeKey, client, window, true, active, function(binding, shared)
			focus(if binding then binding.pane else nil, shared)
		end)
	else
		local key = tern.sha256(navigation.key(s, file, client, false))
		verify(s.id, key, client, window, false, true, function(_, _, pane, shared) focus(pane, shared) end)
	end
end

-- Opens a tab in the board's own Tern session running the session's resume command.
local function resume(cx: BlockCx, s: board.Session, window: string)
	local now = os.time()
	if not board.exited(s, now) or not s.tracking then
		toast(cx, "error", i18n.t("toast.target_changed"))
		return
	end
	local generation = guard.generation(s, now)
	if #s.resume_argv == 0 then
		toast(cx, "error", i18n.t("toast.no_resume", { title = s.title }))
		return
	end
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
		if r.status ~= 0 or not target then
			toast(cx, "error", i18n.t("toast.target_changed"))
			return
		end
		inspect(function(ids)
			local at = os.time()
			local fresh = snapshot.read(SESSIONS, s.id, true, read_json)
			if not ids or guard.running(ids)[s.id] or not fresh or guard.generation(fresh, at) ~= generation
				or not board.exited(fresh, at) or not fresh.session_file or not tern.fs.exists(fresh.session_file) then
				toast(cx, "error", i18n.t("toast.target_changed"))
				return
			end
			local args = { "new", "tab", target :: string, "--cwd", fresh.resume_cwd, "--" }
			for _, a in fresh.resume_argv do table.insert(args, a) end
			tern_cli(args, function(r2)
				if r2.status ~= 0 then
					toast(cx, "error", i18n.t("toast.resume_failed", { title = s.title }), (string.gsub(r2.stderr, "%s+$", "")))
				else
					local p = prefs()
					p.archived[s.id] = nil
					save_prefs(p)
					toast(cx, "success", i18n.t("toast.resuming", { title = s.title }), i18n.t("toast.new_tab", { target = target }))
					refresh()
				end
			end, window)
		end)
	end, window)
end

local function release_key(p: release.Pending): string
	return p.ref .. ":" .. (p.sha or p.label)
end

local pending_delete = false
tern.on("unload", function(cx: EffectCx)
	followups.clear(native)
	if dirty then cx:toast("warning", i18n.t("toast.unsaved_settings")) end
	if pending_delete then cx:toast("warning", i18n.t("toast.interrupted_keep_off")) end
end)

local function run_confirm(c: view.Confirm, cx: BlockCx)
	local function changed()
		toast(cx, "error", i18n.t("toast.action_changed"))
		refresh()
	end
	if c.act == "update" then
		local info = update.info()
		local p = info.pending
		if p and not info.installing and not info.checkout and release_key(p) == c.value then
			update.install()
		else
			changed()
		end
		return
	end
	local expected = c.targets
	if not expected then return end
	if c.act == "stop" then
		local s = snapshot.read(SESSIONS, c.value, true, read_json)
		local now = os.time()
		local shown = find(c.value)
		if not shown or shown.lifecycle or not s or board.exited(s, now) or guard.generation(s, now) ~= expected[s.id] then
			changed()
			return
		end
		request(cx, s.id, "untrack", nil, nil)
		return
	end

	-- Reject the entire batch if even one target changed. Never reinterpret
	-- a deletion as a request to stop a newly resumed session.
	local function apply(ids: board.OmpOf?)
		if not ids then
			changed()
			return
		end
		local now = os.time()
		local running = guard.running(ids)
		local all = c.act == "keep_off"
		local list: { board.Session } = {}
		if all then
			local fresh, _, incomplete = snapshot.collect({}, SESSIONS,
				if tern.fs.exists(SESSIONS) then tern.fs.list(SESSIONS) else {}, now, true, read_json)
			if incomplete or not cfg or not cfg.keepExited then
				changed()
				return
			end
			list = fresh
		else
			local s = snapshot.read(SESSIONS, c.value, true, read_json)
			if s then table.insert(list, s) end
		end
		local actual = guard.exited(list, now)
		if all then
			for id in running do actual[id] = nil end
		end
		if not guard.same(expected, actual) then
			changed()
			return
		end
		for id in expected do
			if running[id] then
				changed()
				return
			end
		end
		if pending_delete then return end
		pending_delete = true
		-- One atomic publication at a time. Never delete history after a failed
		-- request, or after the session has resumed while the move was pending.
		local function publish(id: string?)
			if not id then
				pending_delete = false
				if all and cfg then
					config.apply(cfg, "keepExited", false)
					save_config()
				end
				refresh()
				return
			end
			local target = id
			local function unchanged(): boolean
				local s = snapshot.read(SESSIONS, target, true, read_json)
				local at = os.time()
				if s and board.exited(s, at) and guard.generation(s, at) == expected[target] then return true end
				pending_delete = false
				changed()
				return false
			end
			if not unchanged() then return end
			request(cx, target, "untrack", nil, function(saved)
				if not saved then pending_delete = false; refresh(); return end
				if not unchanged() then return end
				remove_files(target)
				local p = prefs()
				p.archived[target], p.seen[target] = nil, nil
				if p.taskMarks then p.taskMarks[target] = nil end
				save_prefs(p)
				publish((next(expected, target)))
			end)
		end
		publish((next(expected)))
	end
	inspect(apply)
end

-- How the board and its settings open (settings.Ui), kept in tern.kv for both halves.
local UI_DEFAULTS: settings.Ui = { settings_view = "page", open_how = "beside" }
local UI_VALUES: { [string]: { [string]: boolean } } = {
	settings_view = { page = true, window = true },
	open_how = { beside = true, glimpse = true },
}
ui_prefs = table.clone(UI_DEFAULTS)

local function load_ui_prefs()
	local saved, enabled = pcall(tern.kv.get, "native_follow")
	ui_prefs.native = saved and enabled ~= false
	local loaded, choice = pcall(tern.kv.get, "semantic_follow")
	ui_prefs.semantic = loaded and (if choice == nil then default_semantic else choice == true)
	ui_prefs.semantic_default = default_semantic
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
	if row == "cardWidth" or row == "cardCustom" then
		local key = if row == "cardWidth" then "card_width" else "card_custom"
		tern.kv.set(key, value)
		render_all()
		return
	end
	if row == "native" or row == "semantic" then
		local enabled = if row == "native" then value ~= false elseif value == nil then default_semantic else value == true
		local saved = pcall(function()
			if row == "native" then
				tern.kv.set("native_follow", enabled)
			else
				tern.kv.set("semantic_follow", value)
			end
		end)
		if not saved then
			toast(cx, "error", i18n.t("toast.follow_save_failed"))
			if enabled then return end
		end
		if row == "native" then ui_prefs.native = enabled else ui_prefs.semantic = enabled end
		followups.clear(native)
		refresh()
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
		local targets, n = guard.exited(sessions, os.time())
		state.confirm = {
			token = token(), act = "keep_off",
			value = "", targets = targets,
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
			trackingMode = "full",
			notifyForeground = false,
			notifyBackground = false,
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

local function board_action(state: BlockState, act: string, value: string?, cx: BlockCx, window: string, client: number?, anchor: string?)
	if act == "settings" then
		state.mode = "settings"
		if value == "tracking" then state.set.page = "tracking" end
		return
	elseif act == "model" and value then
		apply_setting(cx, state, "model", value)
		return
	elseif act == "update" then
		local info = update.info()
		local p = info.pending
		if p and not info.installing and not info.checkout then
			state.confirm = {
				token = token(), act = "update",
				value = release_key(p),
				labels = function()
					return i18n.t("confirm.update_title", { version = p.label }),
						i18n.t("confirm.update_body", { installed = release.installed(info) }), i18n.t("head.update")
				end,
			}
		end
		return
	end
	local s = if value then find(value) else nil
	if not s then
		return
	end
	local passive = act == "hide" or act == "show" or (act == "wake" and s.lifecycle == "sleeping")
	if s.lifecycle and not passive then
		toast(cx, "warning", i18n.t("toast.target_changed"))
		return
	end
	if act == "go" or act == "wake" then
		if act == "wake" and (not anchor or s.lifecycle ~= "sleeping") then
			toast(cx, "warning", i18n.t("toast.target_changed"))
			return
		end
		go(s, client, window, if act == "wake" then anchor else nil, function()
			return blocks[cx.pane] ~= nil and blocks[cx.pane].state == state and state.mode == "board"
		end, function(ok, detail)
			if not ok then
				toast(cx, "error", i18n.t("toast.go_failed", { title = s.title }), detail)
			end
		end)
		return
	elseif act == "resume" then
		resume(cx, s, window)
		return
	elseif act == "hide" or act == "show" then
		local p = prefs()
		if act == "hide" then
			p.archived[s.id] = true
		else
			p.archived[s.id] = nil
		end
		save_prefs(p)
	elseif act == "track" or act == "track-actions" or act == "track-full" or act == "retry" then
		local id = s.omp_id
		-- Never turn an unscoped click into consent using the current default.
		local mode = if act == "track-actions" then "actions" elseif act == "track-full" then "full" else nil
		if not id then
			toast(cx, "error", i18n.t("toast.only_omp"))
		elseif board.exited(s, os.time()) then
			toast(cx, "error", i18n.t("toast.target_changed"))
		elseif act == "retry" then
			if not s.tracking or s.writer_state ~= "failed" then
				toast(cx, "error", i18n.t("toast.target_changed"))
			elseif not s.tracking_mode then
				toast(cx, "warning", i18n.t("toast.upgrade_mode"), i18n.t("toast.restart_body"))
			else request(cx, id, "retry", nil, nil) end
		elseif s.tracking then
			toast(cx, "error", i18n.t("toast.target_changed"))
		elseif not s.tracking_mode and mode == "actions" then
			-- Older extensions would silently treat an actions-only request as full tracking.
			toast(cx, "warning", i18n.t("toast.upgrade_mode"), i18n.t("toast.restart_body"))
		elseif not mode then
			toast(cx, "info", i18n.t("toast.choose_scope"))
		else
			request(cx, id, "track", mode, function(saved)
				if not saved or not blocks[cx.pane] then return end
				if s.kind ~= "agent" then
					toast(cx, "info", i18n.t("toast.tracking", { title = s.title }), i18n.t("toast.tracking_body"))
				elseif extension.state().state == "ours" then
					toast(cx, "info", i18n.t("toast.track_on_restart", { title = s.title }), i18n.t("toast.restart_body"))
				else
					toast(cx, "info", i18n.t("toast.track_pending", { title = s.title }), release.omp_status(extension.state()))
				end
			end)
		end
	elseif act == "stop" or act == "delete" then
		local now = os.time()
		if not s.tracking or (act == "delete") ~= board.exited(s, now) then
			toast(cx, "error", i18n.t("toast.target_changed"))
			return
		end
		local title = s.title
		state.confirm = {
			token = token(), act = act :: string, value = s.id,
			targets = { [s.id] = guard.generation(s, now) },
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

-- A row lease isn't authorization to change a task that the Writer or a
-- second client has since updated. Compare both the source and the overlay.
local function set_task(value: string, action: string): boolean
	local id, since, task, revision = string.match(value, "^([^\n]+)\n([^\n]*)\n([^\n]+)\n([^\n]+)$")
	if not id or not task or not revision then return false end
	local s = find(id)
	if not s or s.since ~= since then return false end
	local p, known = prefs()
	if not known or p.archived[id] then return false end
	local fresh = snapshot.read(SESSIONS, s.id, true, read_json)
	local now = os.time()
	if s.lifecycle == "sleeping" and not s.tracking then
		-- Only a local disposition on this exact answer. A synthetic sleeper
		-- has no backend snapshot to reload and may never receive a control.
		local inv, pane = inventory, s.pane
		if not inv or now - inv.at > INSPECT_EVERY_S or not pane or omp_of[pane] ~= s.id
			or not s.native_eligible or not ui_prefs.native or task ~= "native"
			or tern.fs.exists(CONTROL .. "/" .. id .. ".json") then return false end
		local owner = inv.owners[pane]
		if not owner or not owner.sleeping or owner.waking or owner.file ~= s.session_file then return false end
		if s.kind == "agent" then
			if fresh or tern.fs.exists(SESSIONS .. "/" .. s.id .. ".json") then return false end
			local synthetic = table.clone(s)
			synthetic.tasks = {}
			fresh = synthetic
		elseif fresh and fresh.session_file == s.session_file and board.exited(fresh, now) then
			fresh = board.unavailable(fresh, "sleeping", pane)
		else
			return false
		end
	elseif s.lifecycle then
		if not s.tracking or not fresh or fresh.session_file ~= s.session_file then return false end
		fresh = board.unavailable(fresh, s.lifecycle)
	end
	if not fresh or guard.generation(fresh, now) ~= guard.generation(s, now) then return false end
	if not s.tracking then
		if fresh.since ~= since or not s.tasks[1] or not s.tasks[1].nativeKind then return false end
		fresh = followups.project(native, fresh, now)
	end
	local marks = p.taskMarks :: { [string]: { [string]: board.TaskMark } }
	local live = board.build({ fresh }, p, board_settings(), now)
	for _, group in live.groups do
		local card = group.cards[1]
		if not card then continue end
		local mark = board.task_mark(card, task, revision, action, now)
		if not mark then return false end
		if task == "native" and not s.tracking then
			followups.remember(marks, id, mark, now)
		else
			if not marks[id] then marks[id] = {} end
			marks[id][task] = mark
		end
		save_prefs(p)
		return true
	end
	return false
end

-- A consent to show one draft cannot release the next one, or survive
-- a transition between native hints and ordinary session details.
local function lease(s: board.Session): string
	local task = s.tasks[1]
	return if task and task.nativeKind then task.revision else ""
end

local function on_event(state: BlockState, ev: UiEvent, cx: BlockCx)
	local key, act, value = ev.key, ev.ev, ev.value
	local window = ev.window or ""
	if type(key) ~= "string" or type(value) ~= "string" then
		return
	end
	local client = if ev.client then "client:" .. ev.client else "window:" .. window
	if key == "board" and act == "release" then
		local d = state.details[client]
		if d then d.selected = nil end
		return
	end
	local confirmation = state.confirm
	if confirmation then
		if key == "board" and value == confirmation.token and (act == "confirm" or act == "cancel") then
			state.confirm = nil
			if act == "confirm" then run_confirm(confirmation, cx) end
		end
		return
	end
	if state.mode == "settings" then
		if string.sub(key, 1, 5) ~= "pref-" then
			return
		end
		local out = settings.event(state.set, cfg, ev)
		if out.kind == "close" then
			state.mode = "board"
		elseif out.kind == "apply" then
			if out.row == "u:install" then
				board_action(state, "update", nil, cx, window)
			else
				apply_setting(cx, state, out.row, out.value)
			end
		end
	elseif key == "board" then
		if act == "fold" or act == "unfold" then
			if state.collapsed[value] ~= nil then
				state.collapsed[value] = act == "fold"
			end
		elseif act == "settings" or act == "model" or act == "update" then
			board_action(state, act, value, cx, window)
		elseif string.sub(act, 1, 5) == "task-" then
			if not set_task(value, string.sub(act, 6)) then toast(cx, "warning", i18n.t("toast.action_changed")) end
			refresh()
		else
			local id, since, anchor = string.match(value, "^([^\n]+)\n([^\n]*)\n?(.*)$")
			local s = if id then find(id) else nil
			local reading = act == "collapse" or act == "expand" or act == "select"
			if not s or (reading and act ~= "collapse" and anchor ~= lease(s))
				or ((not reading or anchor ~= "") and s.since ~= since) then
				toast(cx, "error", i18n.t("toast.target_changed"))
				return
			end
			if reading then
				local d: Details = state.details[client] or { expanded = {} }
				state.details[client] = d
				if act == "collapse" then d.expanded[s.id] = nil
				elseif act == "expand" then d.expanded[s.id] = anchor :: string
				else d.selected, d.lease = s.id, anchor end
				if act ~= "collapse" and s.since == since and s.activity == "done" then
					mark_seen(s)
					refresh()
				end
			else
				board_action(state, act, s.id, cx, window, ev.client, anchor)
			end
		end
	end
end

local function head_info(): view.HeadInfo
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
	if not feed_fresh then
		table.insert(notices, if inventory
			then i18n.t("notice.no_feed_inventory")
			else i18n.t("notice.no_feed"))
	end
	if not overview then
		table.insert(notices, i18n.t("notice.unavailable"))
	elseif partial and feed_fresh then
		table.insert(notices, i18n.t("notice.partial"))
	end
	local link = extension.state()
	if link.state == "ours" then
		local outdated = 0
		for _, s in sessions do
			if board.outdated(s, now) then outdated += 1 end
		end
		if outdated > 0 then table.insert(notices, i18n.t("notice.restart", { count = outdated })) end
	end
	if link.state == "failed" or link.state == "unlinked" then
		table.insert(notices, release.omp_status(link))
	end
	return {
		source = source,
		bundled = link.state == "ours",
		model = current,
		model_label = if short then i18n.t("head.resolved_model", { role = current, model = short }) else current,
		model_options = options,
		notices = notices,
		offer = release.offer(update.info()),
		home = HOME,
		destination = destination,
		wakeKey = function(s) return wake_key(s, nil) end,
		now = now,
	}
end

local function register_widget()
	tern.chrome.widget("board", {
		name = i18n.t("window.board"),
		description = i18n.t("window.description"),
		icon = "kanban",
		render = function()
			return widget or { text = source .. " —", tone = "muted", title = i18n.t("notice.unavailable") }
		end,
	})
end

tern.on("locale", function()
	register_widget()
	refresh()
end)

-- A slot can reconnect between Window ticks. Include the daemon connection
-- and this Host instance even when no preview row has an action key.
local instance = tostring(os.time()) .. ":" .. tostring(tern.now()) .. ":" .. token()
local function route_for(client: number?, window: string?): string
	return tern.sha256(instance .. "\0" .. tostring(client) .. "\0" .. tostring(window))
end

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	local client = (ev :: any).client
	if type(data) == "table" and data.op == "open_how" then return ui_prefs.open_how end
	if type(data) ~= "table" or data.version ~= navigation.VERSION then
		return { ok = false, version = navigation.VERSION }
	end
	local route = route_for(client, ev.window)
	if data.op ~= "summary" and data.op ~= "agents" and data.route ~= route then
		return { ok = false, version = navigation.VERSION }
	end
	if data.op == "ack" and type(data.claim) == "string" then
		reminders.ack(alerts, data.claim)
		return { ok = true }
	elseif data.op == "summary" then
		local age = os.time() - published_at
		local current_summary = if age >= 0 and age <= agents.STALE_S then overview else nil
		local editing = nil
		for pane, block in blocks do
			if block.state.mode == "settings" then
				editing = editing or tern.json.array()
				table.insert(editing, pane)
			end
		end
		return {
			version = navigation.VERSION, route = route, how = ui_prefs.open_how, editing = editing,
			data = if current_summary and type(client) == "number" and ev.window ~= nil
				then for_client(current_summary, client, data.wake == true) else current_summary,
			reminders = if current_summary and data.reminders == true and alerts.known then reminders.take(alerts, os.time(), token()) else nil,
		}
	end
	local key = ev.window or (if type(data.key) == "string" then data.key else "")
	if data.op == "agents" and type(data.agents) == "table" then
		agents.receive(feeds, key, data.agents, os.time())
		return { ok = true }
	elseif data.op == "wake" and type(client) == "number" and ev.window ~= nil
		and type(data.id) == "string" and type(data.key) == "string" then
		local s = find(data.id)
		if not s or s.lifecycle ~= "sleeping" then return false end
		local request = token()
		pending_go[client] = request
		awaken(s, data.key, client, ev.window, false, function()
			return pending_go[client] == request and not prefs().archived[data.id]
		end, function(binding, shared)
			if pending_go[client] == request then pending_go[client] = nil end
			if binding then
				ev:reply({ route = route, file = tern.sha256(binding.file), pane = binding.pane,
					tab = binding.tab, shared = shared, unread = false })
			else
				ev:reply(if shared then { blocked = true } else false)
			end
		end)
		return nil
	elseif (data.op == "locate" or data.op == "visited") and type(client) == "number"
		and ev.window ~= nil and type(data.id) == "string" and type(data.key) == "string" then
		local receipt = data.op == "visited"
		if not receipt then pending_go[client] = nil end
		verify(data.id, data.key, client, ev.window, receipt, false, function(s, file, pane, shared, tab)
			if not s or not file or not pane then
				ev:reply(if shared then { blocked = true } else false)
				return
			end
			local unread = navigation.unread(s, prefs().seen[s.id], receipt)
			if not receipt then
				ev:reply({ route = route, file = tern.sha256(file), pane = pane, tab = tab, unread = unread, shared = shared })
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
	return { ok = false }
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
		local state: BlockState = {
			mode = "board",
			collapsed = collapsed,
			details = {},
			confirm = nil,
			set = settings.new(),
		}
		blocks[cx.pane] = { state = state, cx = cx }
		collect()
		return state
	end,
	unmount = function(_state: BlockState, cx: BlockCx)
		blocks[cx.pane] = nil
		if not next(blocks) then
			board_epoch += 1
			last_check = nil
		end
	end,
	title = function(state: BlockState): string?
		return if state.mode == "settings" and ui_prefs.settings_view == "page" then i18n.t("view.settings_title") else view.title(model)
	end,
	model = function(state: BlockState, _cx: BlockCx): any
		-- The daemon publishes one model per pane. Keep one transient
		-- inspector per client, separate from explicit inline expansions.
		local open: { [string]: boolean } = {}
		for _, d in state.details do
			if d.selected then
				local s = find(d.selected)
				if s and d.lease == lease(s) then open[s.id] = true else d.selected = nil end
			end
			for id, anchor in d.expanded do
				local s = find(id)
				if s and anchor == lease(s) then open[id] = true else d.expanded[id] = nil end
			end
		end
		local page = view.main(model, head_info(), { collapsed = state.collapsed, open = open, initial = true }, board_settings())
		page.trackingMode = if cfg then cfg.trackingMode else "full"
		if state.mode == "settings" then
			load_open_keys()
			ui_prefs.card_px, ui_prefs.card_mode = width.read(tern.kv.get)
			ui_prefs.machine = source
			page.settings = settings.model(cfg, models, state.set, DIR, update.info(), os.time(), ui_prefs)
			page.settings.source, page.settings.saveState = source, save_state
			if overview then page.settings.analyzed, page.settings.total = overview.analyzed, overview.total end
			page.settingsMode = ui_prefs.settings_view
		end
		if state.confirm then
			local title, message, confirm = state.confirm.labels()
			page.confirm = { token = state.confirm.token, title = title, message = message, confirm = confirm, cancel = i18n.t("confirm.cancel") }
		end
		return page
	end,
	event = on_event,
	save = function(state: BlockState): any
		return { collapsed = state.collapsed }
	end,
})

update.on_change(render_all)
extension.on_change(render_all)
update.start()

-- The board's own language, when the user picked one.
do
	local ok, tag = pcall(tern.kv.get, "language")
	i18n.set_language(if ok then tag else nil)
end
load_ui_prefs()
loop()
register_widget()
if source == "" then
	local ok = pcall(tern.process.run, if WINDOWS then { "hostname.exe" } else { "hostname", "-s" }, { timeout_ms = 2000 }, function(r: ProcessResult)
		if r.status == 0 then
			source = string.match(r.stdout, "^%S+") or ""
			refresh()
		end
	end)
	if not ok then
		tern.log.warn("session-board: host name unavailable")
	end
end
