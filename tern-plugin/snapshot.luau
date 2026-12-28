--!strict
-- One cache per host, not per block. Older backends have no revision hints;
-- read those states directly. Reconcile periodically even with an unchanged hint
-- (an interrupted publication, a downgrade or an external writer).
local board = require("./board")

local snapshot = {}
local RECONCILE_S = 30
local MAX_STATE_BYTES = 4 * 1024 * 1024

type Entry = { session: board.Session, revision: string, at: number, compact: boolean }
export type Cache = { [string]: Entry }

-- Action checks must bypass revision hints: publication and replacement of a
-- backend are not atomic with a second, optional file.
function snapshot.read(dir: string, id: string, compact: boolean, read: (string, number) -> any): board.Session?
	local s = board.parse(read(dir .. "/" .. id .. ".json", MAX_STATE_BYTES), compact)
	return if s and s.id == id then s else nil
end

function snapshot.collect(cache: Cache, dir: string, names: { string }, now: number, compact: boolean,
	read: (string, number) -> any): ({ board.Session }, { [string]: boolean }, boolean)
	local present: { [string]: boolean } = {}
	local hints: { [string]: boolean } = {}
	for _, name in names do
		local hint = string.match(name, "^%.([%w_%-][%w_.%-]*)%.rev$")
		if hint then
			hints[hint] = true
		end
	end
	local list: { board.Session } = {}
	local partial = false
	for _, name in names do
		local id = string.match(name, "^([%w_%-][%w_.%-]*)%.json$")
		if not id then
			continue
		end
		present[id] = true
		local rev = if hints[id] then read(dir .. "/." .. id .. ".rev", 128) else nil
		local old = cache[id]
		local session: board.Session?
		if old and rev == old.revision and old.compact == compact and now >= old.at and now - old.at < RECONCILE_S then
			session = old.session
		else
			session = snapshot.read(dir, id, compact, read)
			if not session then
				-- Keep prefs for an unreadable file, but never associate it with a different id.
				cache[id] = nil
				partial = true
				continue
			end
			if type(rev) == "string" and rev ~= "" then
				cache[id] = { revision = rev, at = now, session = session, compact = compact }
			else
				cache[id] = nil
			end
		end
		table.insert(list, session :: board.Session)
	end
	for id in cache do
		if not present[id] then
			cache[id] = nil
		end
	end
	return list, present, partial
end

return snapshot
