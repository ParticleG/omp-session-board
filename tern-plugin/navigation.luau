--!strict
-- Focus only a pane listed by this Window, never an ID from the daemon.
local board = require("./board")
local navigation = {}

local function belongs(path: any, id: string): boolean
	return type(path) == "string" and string.match(path, "_(%x[%x%-]*)%.jsonl$") == id
end

function navigation.file(s: board.Session, files: { [number]: string }): string?
	local file = if s.pane then files[s.pane] else nil
	if not file or not s.omp_id or #s.omp_id > 64 or s.since == "" or not belongs(file, s.omp_id) then return nil end
	if s.kind == "board" and file ~= s.session_file then return nil end
	return file
end

-- The connection changes on reconnect, even when the window key does not.
-- Clearing an inbox alert may turn done into idle between focus and its receipt.
function navigation.key(s: board.Session, file: string, client: number, receipt: boolean): string
	local activity = if receipt and s.kind == "board" and s.activity == "idle" then "done" else s.activity
	return table.concat({ tostring(client), file, if s.kind == "agent" then tostring(s.pane) else "board",
		activity, tostring(s.turn), s.since, s.source_since or "", s.source_activity or "", s.started_at or "", tostring(s.backend_pid) }, "\0")
end

-- The merged pane may be inferred. Only an independently reported pane
-- from the same live backend can vouch for a fileless remote window.
function navigation.matches(s: board.Session, source: board.Session?, now: number): (boolean, number?)
	if not source or source.id ~= s.id or source.session_file ~= s.session_file
		or source.started_at ~= s.started_at or source.backend_pid ~= s.backend_pid
		or source.turn ~= s.turn or source.since ~= s.source_since or source.activity ~= s.source_activity
		or board.exited(source, now) then return false, nil end
	local pid = source.backend_pid
	local verified = source.pane == s.pane and source.started_at and source.started_at ~= "" and pid and pid > 0
	return true, if verified then source.pane else nil
end

function navigation.unread(s: board.Session, seen: string?, receipt: boolean): boolean
	return s.kind == "board" and s.source_activity == "done" and s.since == s.source_since and seen ~= s.since
		and (s.activity == "done" or (receipt and s.activity == "idle"))
end

function navigation.target(tree: any, id: string, file: string, client: number, window: string): (number?, boolean, number?)
	if type(tree) ~= "table" or type(tree.panes) ~= "table" or type(tree.sessions) ~= "table"
		or type(tree.clients) ~= "table" then return nil, false, nil end
	local connected, shared = false, false
	for _, c in tree.clients do
		if (c.kind == "window" or c.kind == "remote") and c.window == window then
			if c.conn == client then connected = true else shared = true end
		end
	end
	if not connected then return nil, false, nil end
	local found: number? = nil
	for _, p in tree.panes do
		if type(p) ~= "table" or type(p.pane) ~= "number" then return nil, false, nil end
		if type(p.exited) ~= "number" and belongs(p.omp_session_file, id) then
			if found or p.hibernated or p.omp_session_file ~= file then return nil, false, nil end
			found = p.pane
		end
	end
	if found then
		-- Even an unrelated ID on that same pane makes this inventory ambiguous.
		local matches = 0
		for _, p in tree.panes do
			if p.pane == found then matches += 1 end
		end
		if matches ~= 1 then return nil, false, nil end
		local target: any = nil
		for _, session in tree.sessions do
			for _, tab in session.tabs do
				for _, block in tab.blocks do
					if block.id == found then
						if target or not block.live or block.hibernated then return nil, false, nil end
						target = tab
					end
				end
			end
		end
		if target then
			-- Tern shares split focus, even when only the requesting window changes tabs.
			if shared and #target.blocks > 1 then return nil, true, nil end
			return found, shared, target.id
		end
	end
	return nil, false, nil
end

-- Tern 1.0.4 plugins/ops/mod.rs, lua_id/app_id: a remote Lua ID contains
-- a host slot, connection block and place. Compare existing IDs only; never
-- round a daemon number or discard high bits to make a match.
local function windowId(host: ManagedHost, native: any): number?
	if type(native) ~= "number" or native <= 0 or native >= 2^53 or native % 1 ~= 0 then return nil end
	if host.kind == "local" then return native end
	local slot = host.id
	local place = native % 2^32
	if slot < 1 or slot >= 64 or slot % 1 ~= 0 or place >= 2^20 then return nil end
	return 2^52 + slot * 2^46 + math.floor(native / 2^32) * 2^20 + place
end

function navigation.samePlace(opaque: number, host: ManagedHost, native: number): boolean
	return opaque == windowId(host, native)
end

-- Remember only fileless remote agents present when the user clicked.
-- Do not turn a lost file or an intervening shell command into permission.
export type Fileless = { [number]: number }
function navigation.fileless(cx: WindowCx, host: ManagedHost, id: string): Fileless?
	if host.kind ~= "remote" then return nil end
	local candidates: Fileless? = nil
	for _, agent in cx.agents:list() do
		local a: any = agent
		if a.host ~= host.id or a.alive ~= true or a.state == "exited" then continue end
		if belongs(a.omp_session_file, id) then return nil end
		if (a.omp_session_file == nil or a.omp_session_file == "") and not a.parked and not a.floating
			and table.find(host.panes, a.pane) then
			local tab = cx.session:tab_of(a.pane)
			if tab then
				local tabs: Fileless = candidates or {}
				tabs[a.pane] = tab
				candidates = tabs
			end
		end
	end
	return candidates
end

-- Open and Go are competing focus requests. An answer may arrive after a
-- newer request, even on the same connection and with the same window key.
function navigation.requests(open: (WindowCx, () -> boolean) -> ())
	local serial = 0
	local candidates: Fileless? = nil
	local function begin(files: Fileless?): number
		serial += 1
		candidates = files
		return serial
	end
	local function take(request: number): (boolean, Fileless?)
		if serial ~= request then return false, nil end
		local files = candidates
		begin(nil)
		return true, files
	end
	local function invalidate(ev: { pane: number })
		if candidates then candidates[ev.pane] = nil end
	end
	local function show(cx: WindowCx)
		local request = begin(nil)
		open(cx, function() return serial == request end)
	end
	return { open = show, begin = begin, take = take, invalidate = invalidate }
end

-- A remote Window can miss the file announcement when omp -r runs in an
-- existing shell. Only a freshly verified backend can supply the tab witness.
-- A conflicting file (including the right file on another pane) always wins
-- over an apparently matching pair of IDs.
function navigation.window_target(cx: WindowCx, host: ManagedHost, id: string, reply: any, digest: (string) -> string, candidates: Fileless?): (number?, number?)
	local expected = windowId(host, reply.pane)
	if not expected then return nil, nil end
	local list = cx.agents:list()
	local witnessed = host.kind == "remote" and reply.tab ~= nil
	local found: number? = nil
	local missing = false
	for _, agent in list do
		local a: any = agent
		local path = a.omp_session_file
		local named = a.state ~= "exited" and a.alive ~= false and belongs(path, id)
		local bound = a.pane == expected
		local member = if named or bound then table.find(host.panes, a.pane) else nil
		if member then
			if found or not bound or a.state == "exited" or a.alive == false or (a.host ~= nil and a.host ~= host.id)
				or table.find(host.panes, a.pane, member + 1) then return nil, nil end
			if named then
				if digest(path) ~= reply.file then return nil, nil end
			else
				if not witnessed or (path ~= nil and path ~= "") or a.host ~= host.id or a.alive ~= true
					or a.parked or a.floating then return nil, nil end
				missing = true
			end
			found = a.pane
		end
	end
	if not found then return nil, nil end
	local matches = 0
	for _, a in list do
		if a.pane == found then matches += 1 end
	end
	if matches ~= 1 then return nil, nil end
	local tab = cx.session:tab_of(found)
	if not tab or (missing and (not candidates or candidates[found] ~= tab or tab ~= windowId(host, reply.tab))) then
		return nil, nil
	end
	return found, tab
end

function navigation.single(layout: TabLayout?, pane: number): boolean
	return layout ~= nil and layout.root.pane == pane and #layout.floats == 0
end

return navigation
