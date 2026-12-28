--!strict
require("./i18n_stub")
local snapshot = require("../snapshot")
local board = require("../board")
local guard = require("../guard")

local cache: snapshot.Cache = {}
local now = 100
local names = { ".a.rev", "a.json", ".b.json.tmp" }
local rev = "first"
local state = "working"
local reads = 0
local function read(name: string, _limit: number): any
	if name == "s/.a.rev" then
		return rev
	end
	assert(name == "s/a.json")
	reads += 1
	return { schema = board.SCHEMA, sessionId = "a", activity = { state = state }, columns = { { id = "goal", text = "ship" } } }
end
local function sample(compact: boolean): board.Session
	local list = snapshot.collect(cache, "s", names, now, compact, read)
	return list[1]
end
assert(sample(true).activity == "working" and #sample(true).columns == 0 and reads == 1, "idle polls skip unchanged detail files")
state, rev = "waiting", "second"
assert(sample(true).activity == "waiting" and reads == 2, "waits propagate with no board open")
assert(sample(false).columns[1].text == "ship" and reads == 3, "opening upgrades the compact projection")
state = "done"
local actual = snapshot.read("s", "a", true, read)
assert(actual and actual.activity == "done", "destructive decisions cannot trust a still-current hint")
now += 31
assert(sample(false).activity == "done", "a crash between state and revision publication cannot leave a stuck count")
local gone = snapshot.collect(cache, "s", { ".a.rev" }, now, true, read)
assert(#gone == 0 and cache.a == nil, "a hint alone never restores a deleted state")
names = { "a.json" }
state = "idle"
assert(sample(true).activity == "idle")
state = "working"
assert(sample(true).activity == "working", "legacy writers need no hints")
local invalid, present, partial = snapshot.collect(cache, "s", names, now, true, function(_path, _limit)
	return { schema = board.SCHEMA, sessionId = "other" }
end)
assert(#invalid == 0 and partial and present.a and not present.other, "a filename mismatch is not another session or an authoritative zero")
local exited = board.parse({ schema = board.SCHEMA, sessionId = "a", tracking = true, live = false, backend = { pid = 1 } })
assert(exited)
local approved = guard.exited({ exited }, now)
local resumed = table.clone(exited)
resumed.backend_pid, resumed.live, resumed.heartbeat = 2, true, now
assert(not guard.same(approved, (guard.exited({ resumed }, now))), "Delete must not become Stop when a session resumes")
resumed.live = false
assert(not guard.same(approved, (guard.exited({ resumed }, now))), "an intervening restart needs a fresh confirmation")
resumed.id = "b"
assert(not guard.same(approved, (guard.exited({ exited, resumed }, now))), "do not add a later exit to bulk deletion")
assert(guard.same(approved, (guard.exited({ exited }, now + 3))))
local ids: board.OmpOf = { [10] = "a", [11] = "b" }
local prior: guard.Evidence = { [10] = { session = "a" }, [11] = { session = "b" } }
local changed: guard.Evidence = { [10] = { session = "c" }, [11] = { session = "b" } }
local aligned, invalidated = guard.align(ids, {}, prior, changed, nil)
assert(invalidated and aligned[10] == nil and aligned[11] == "b", "a reused pane cannot publish under the old id")
assert(guard.running({ [10] = "a", [11] = "a" }).a, "an ambiguous pane target is still running for retention purposes")

print("all passed")
