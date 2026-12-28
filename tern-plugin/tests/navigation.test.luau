--!strict
require("./i18n_stub")
local agents = require("../agents")
local board = require("../board")
local guard = require("../guard")
local nav = require("../navigation")
local id, file = "ab-cd", "C:\\Work\\notes_ab-cd.jsonl"
local when = "2026-11-08T16:54:16.000Z"
local now = board.epoch(when) :: number
local s = board.parse({ schema = board.SCHEMA, live = true, sessionId = id, turn = 1,
	sessionFile = file, startedAt = when, backend = { pid = 123 }, heartbeatAt = when, activity = { state = "done", since = when } }) :: board.Session
s.pane = 3
local tree: any = { panes = { { pane = 3, omp_session_file = file } }, clients = { { kind = "remote", window = "", conn = 5 } },
	sessions = { { tabs = { { blocks = { { id = 3, live = true }, { id = 11, live = true } } } } } } }
local function target(): number? return (nav.target(tree, id, file, 5, "")) end
assert(target() == 3 and not nav.target(tree, id, file, 6, ""))
tree.panes[2] = { pane = 3, omp_session_file = "conflict_123.jsonl" }
assert(not target(), "a conflicting record must not authorize CLI focus")
tree.panes[2] = nil
tree.clients[2] = { kind = "window", window = "", conn = 9 }
local pane, shared = nav.target(tree, id, file, 5, "")
assert(not pane and shared)
tree.clients[2].window = "2"
assert(target() == 3)
tree.clients[2].window = ""
table.remove(tree.sessions[1].tabs[1].blocks)
assert(target() == 3 and not nav.target(tree, id, file, 5, "", true))
tree.sessions[1].tabs[1].id = 42
local single, isShared, tab = nav.target(tree, id, file, 5, "")
assert(single == 3 and isShared and tab == 42)
tree.sessions[1].tabs[2] = { id = 43, blocks = { { id = 3, live = true } } }
assert(not target(), "two tabs claiming the same pane cannot identify the destination")
tree.sessions[1].tabs[2] = nil
local layout: any = { root = { pane = 77 }, floats = {} }
assert(nav.single(layout, 77))
layout.root = { split = "right", { pane = 77 }, { pane = 78 } }
assert(not nav.single(layout, 77), "a shared tab split in transit must not acquire focus")
tree.panes[1].hibernated = true
assert(not target())
tree.panes[1].hibernated = false
tree.panes[2] = { pane = 8, omp_session_file = file }
assert(not target())
tree.panes[2].hibernated = true
do
	local _, _, retained = agents.from_inspect(tree, now)
	local files, owners = agents.inventory(tree, retained)
	assert(retained[8] == id and owners[8].sleeping and not owners[3].sleeping and files[8] == file)
	assert(target() == 3 and not nav.target(tree, id, file, 5, "", true), "shared CLI focus is still forbidden")
	tree.clients[2].window = "2"
	assert(nav.target(tree, id, file, 5, "", true) == 3, "a sleeping sibling does not compete for Go")
	tree.clients[2].window = ""
	tree.panes[2].pane = 3
	assert(not target(), "conflicting records for the same pane remain ambiguous even when one is asleep")
	tree.panes[2].pane = 8
end
tree.panes[2].hibernated = false
tree.panes[2].exited = 0
assert(target() == 3)
tree.panes[1].omp_session_file = "elsewhere_ab-cd.jsonl"
assert(not target() and not nav.file(s, { [3] = tree.panes[1].omp_session_file }))
local function digest(p: string): string return "hash:" .. p end
local remotePane = 2^52 + 2^46 + 3
local windowRows: any = { { pane = remotePane, state = "idle", omp_session_file = file }, { pane = 3, state = "idle", omp_session_file = file } }
local windowTab: number? = 4
local cx: any = { agents = { list = function() return windowRows end }, session = { tab_of = function() return windowTab end } }
local remote: any = { id = 1, kind = "remote", panes = { remotePane } }
local reply: any = { pane = 3, file = digest(file) }
local function resolve(): number?
	return (nav.window_target(cx, remote, id, reply, digest, nav.fileless(cx, remote, id)))
end
assert(resolve() == remotePane)
local here: any = { id = 0, kind = "local", panes = { 3 } }
assert(nav.window_target(cx, here, id, reply, digest, nil) == 3)
reply.pane = 4
assert(not nav.window_target(cx, here, id, reply, digest, nil), "a stale local filename cannot acknowledge pane 4")
assert(not resolve(), "a stale remote filename without a tab witness cannot acknowledge pane 4")
for _, bad in { 3 + 2^20, 2^53, 3.5, -3 } do
	reply.pane = bad
	assert(not resolve(), "a named agent cannot bypass an unrepresentable daemon ID")
end
reply.pane = 3
remote.panes[2] = 3
assert(not resolve())
windowRows[2].state = "exited"
assert(resolve() == remotePane, "an exited sibling is not a second live resume")
remote.panes[2] = nil
reply.file = digest("other")
assert(not resolve())
reply.file = digest(file)
windowRows[2] = { pane = remotePane, state = "idle", omp_session_file = "conflict_123.jsonl" }
assert(not resolve())

-- Tern 1.0.4: the same pane and tab as seen in daemon inspect and on a
-- remote client. Another fileless agent and an identical local ID are not it.
local opaque = 4573971932512278
local resumed: any = { pane = opaque, host = 1, alive = true, state = "idle" }
windowRows = { resumed, { pane = opaque + 10, host = 1, alive = true, state = "idle" },
	{ pane = 3, host = 0, state = "idle", omp_session_file = file } }
remote.panes = { opaque, opaque + 10 }
reply.pane = 14585708937238
windowTab = 4573971932512279
assert(not resolve(), "no backend witness, no fileless jump")
reply.tab = 14585708937239
assert(resolve() == opaque)
local clicked = nav.fileless(cx, remote, id)
assert(clicked and clicked[opaque] == windowTab)
clicked[opaque] = nil
assert(not nav.window_target(cx, remote, id, reply, digest, clicked), "a replacement must not inherit the click")
resumed.omp_session_file = file
local named = nav.fileless(cx, remote, id)
resumed.omp_session_file = nil
assert(not nav.window_target(cx, remote, id, reply, digest, named), "the file was lost in transit")
windowTab = opaque + 2
assert(not resolve(), "tab replaced in transit")
local moved = nav.fileless(cx, remote, id)
windowTab = opaque + 1
assert(not nav.window_target(cx, remote, id, reply, digest, moved), "the tab must match the click and the daemon")
remote.kind = "local"
assert(not resolve(), "the exception is only for a remote Window")
remote.kind = "remote"
for _, path in { "wrong_ab-cd.jsonl", "changed_be-ef.jsonl", "unrecognized" } do
	resumed.omp_session_file = path
	assert(not resolve(), "no fallback over a conflicting file")
end
resumed.omp_session_file = nil
windowRows[2].omp_session_file = file
assert(not resolve(), "a stale matching file on a different pane cannot take the jump")
windowRows[2].omp_session_file = nil
remote.panes[3] = opaque
assert(not resolve(), "duplicate host membership")
remote.panes[3] = nil
for k, v in { alive = false, state = "exited", host = 2, parked = true, floating = true } do
	local old = resumed[k]
	resumed[k] = v
	assert(not resolve(), k)
	resumed[k] = old
end
for _, bad in { 14585708937239, 14585708937238 + 2^20, 14585708937238 + 2^58, 14585708937238.5, -1 } do
	reply.pane = bad
	assert(not resolve(), "wrong or lossy daemon ID")
end
local key = nav.key(s, file, 5, false)
assert(nav.unread(s, nil, false) and not nav.unread(s, when, true))
local cleared = table.clone(s)
cleared.activity = "idle"
assert(nav.key(cleared, file, 5, true) == key and nav.key(cleared, file, 5, false) ~= key)
assert(nav.unread(cleared, nil, true) and not nav.unread(cleared, nil, false))
assert(nav.key(s, file, 6, true) ~= key and nav.matches(cleared, s, now))
for _, field in { "backend_pid", "started_at", "source_activity" } do
	local resumedSession: any = table.clone(s)
	resumedSession[field] = if field == "backend_pid" then 124 else "changed"
	assert(nav.key(resumedSession, file, 5, false) ~= key, field)
	if field == "source_activity" then resumedSession.activity = "idle" end
	assert(not nav.matches(s, resumedSession, now), field)
end
assert(not nav.matches(s, s, now + board.HEARTBEAT_STALE_S + 1))
local nextTurn = table.clone(s)
nextTurn.turn += 1
assert(not nav.matches(s, nextTurn, now) and nav.key(nextTurn, file, 5, true) ~= key)
nextTurn.turn, nextTurn.activity = s.turn, "working"
assert(not nav.matches(s, nextTurn, now))
local memory = table.clone(s)
memory.session_file = nil
assert(not nav.file(memory, { [3] = file }))

-- A file can arrive after inspect was started, or while a previous answer
-- still calls this pane a shell. In neither case is pane:3 another session.
local rows: { agents.Row } = { { pane = 3, state = "idle", alert = false, since = now } }
local shell: board.OmpOf = { [3] = false }
local prior = guard.evidence({ s }, rows, now)
local noFeed = guard.evidence({ s }, nil, now)
local provisional, refresh = guard.align(shell, {}, noFeed, prior, digest)
local hidden = board.with_agents({ s }, rows, provisional, now, true)
assert(refresh and #hidden == 1 and hidden[1].id == id and not hidden[1].pane and not board.can_prune(rows, provisional),
	"a late fileless row cannot expose an archived session as pane:3")
local stillShell = guard.align(shell, {}, prior, prior, digest)
assert(not board.resolved(rows, stillShell), "a second shell observation is still not two agents")
local inactive: { { pane: number, omp_session_file: string, exited: number?, hibernated: boolean? } } = {
	{ pane = 4, omp_session_file = file, exited = 0 },
	{ pane = 4, omp_session_file = file, hibernated = true },
}
for _, other in inactive do
	local staleTree = { panes = { { pane = 3 }, other } }
	local _, _, retained = agents.from_inspect(staleTree, now)
	local paths, owners = agents.inventory(staleTree, retained)
	local seen = guard.align(retained, paths, prior, prior, digest, owners)
	if other.hibernated then assert(seen[4] == id and owners[4].sleeping) end
	local merged = board.with_agents({ s }, rows, seen, now, true, nil, nil, owners)
	assert(#merged == 1 and merged[1].id == id and not board.can_prune(rows, seen),
		"an exited or sleeping owner cannot expose a resumed session under pane:3")
	if other.hibernated then
		assert(merged[1].pane == 4 and merged[1].lifecycle == "sleeping")
	else
		assert(not merged[1].pane)
	end
end
local inMemory = guard.evidence({ memory }, rows, now)
local stable, retry = guard.align(shell, {}, inMemory, inMemory, digest)
local once = board.with_agents({ memory }, rows, stable, now, true)
assert(not retry and board.can_prune(rows, stable), "in-memory sessions settle without a file announcement")
assert(#once == 1 and once[1].id == id and not once[1].pane, "no duplicate or stale Go for an in-memory session")
local pendingFile, reread = guard.align(stable, {}, inMemory, prior, digest)
assert(reread and not board.can_prune(rows, pendingFile), "a new file-backed claim invalidates the shell classification")
local movedElsewhere = guard.align({ [3] = false, [4] = id }, { [4] = file }, prior, prior, digest)
assert(movedElsewhere[3] == false, "a different program in the old pane still gets its own card")
rows[1].file_digest = digest(file)
local current = guard.evidence({ s }, rows, now)
for _, before in { prior, current } do
	local ids = guard.align(shell, {}, before, current, digest)
	local early = board.with_agents({ s }, rows, ids, now, true)
	assert(#early == 1 and early[1].id == id and not board.can_prune(rows, ids))
end
local ids: board.OmpOf = { [3] = id }
local files = { [3] = file }
local stale, changed = guard.align(ids, files, prior, current, digest)
assert(changed and board.resolved(rows, stale), "a late matching digest confirms the inspected file")
local saved = table.clone(s)
saved.pane = 1
local fresh = guard.evidence({ saved }, rows, now)
local old = guard.evidence({ saved }, nil, now)
local known: board.OmpOf = { [1] = false, [3] = id }
local confirmed = guard.align(known, files, old, fresh, digest)
assert(board.with_agents({ saved }, rows, confirmed, now, true)[1].pane == 3, "do not return to the stale saved pane")
local unresolved = guard.align(known, {}, old, fresh, digest)
assert(not board.with_agents({ saved }, rows, unresolved, now, true)[1].pane, "never target the program now occupying pane 1")
local conflict = guard.align(ids, { [3] = "other_ab-cd.jsonl" }, current, current, digest)
assert(not board.resolved(rows, conflict))
local aligned = guard.align(ids, files, current, current, digest)
local settled = board.with_agents({ s }, rows, aligned, now, true, { [3] = "Default › 2" })
assert(settled[1].location == "Default › 2")
assert(#settled == 1 and board.can_prune(rows, aligned) and nav.file(settled[1], files) == file)
do
local paths: { agents.Row } = { { pane = 3, state = "idle", alert = false, since = now, cwd = "/work/a\\b" } }
assert(board.with_agents({}, paths, shell, now, true, nil, false)[1].title == "a\\b")
assert(board.with_agents({}, paths, shell, now, true, nil, true)[1].title == "b")
end
print("all passed")
