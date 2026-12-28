--!strict
-- Tests for agents.luau and board.with_agents under the plain `luau` CLI:
-- luau tests/agents.test.luau

require("./i18n_stub")
local agents = require("../agents")
local board = require("../board")
local navigation = require("../navigation")

local failures = 0
local function check(name: string, cond: boolean, detail: string?)
	if cond then
		print("ok   " .. name)
	else
		failures += 1
		print("FAIL " .. name .. (if detail then ": " .. detail else ""))
	end
end

local T = 1_000_000

local function raw(pane: number, state: string, extra: { [string]: any }?): agents.Raw
	local e: { [string]: any } = extra or {}
	return { pane = pane, state = state, alert = e.alert == true, cwd = e.cwd or "/w/p" .. pane, title = e.title, last_message = e.message }
end

local function activity(m: agents.Memory, pane: number): string?
	return agents.activity(m[tostring(pane)])
end

do
	local m: agents.Memory = {}
	agents.observe(m, { raw(1, "idle"), raw(2, "working"), raw(3, "waiting_input"), raw(4, "idle", { alert = true }) }, T)
	check("idle without Tern's unseen mark is idle", activity(m, 1) == "idle")
	check("working", activity(m, 2) == "working")
	check("waiting_input needs you", activity(m, 3) == "waiting")
	check("idle with Tern's unseen mark is done", activity(m, 4) == "done")

	agents.observe(m, { raw(2, "idle", { alert = true }), raw(4, "idle") }, T + 5)
	check("a finished turn Tern marks unseen is done", activity(m, 2) == "done")
	check("since moves with the state", m["2"].since == T + 5)
	check("once Tern clears the mark it is idle, since kept", activity(m, 4) == "idle" and m["4"].since == T)
	check("panes no longer listed are forgotten", m["1"] == nil and m["3"] == nil)

	agents.observe(m, { raw(2, "exited") }, T + 8)
	check("exited has no activity", activity(m, 2) == nil)
end

do
	local m: agents.Memory = {}
	agents.observe(m, { raw(5, "idle"), raw(6, "working") }, T, { [5] = T - 600 })
	check("a known start time is used on first sight", m["5"].since == T - 600 and m["6"].since == T)
end

do
	local tree: { panes: { { [string]: any } } } = {
		panes = {
			{ pane = 1, working = true, quiet_ms = 0, exited = false, title = "A", cwd = "/w/a", omp_session_file = "/s/2026-11-18T08-38-28-366Z_01a1edce-b10e.jsonl" },
			{ pane = 2, working = false, quiet_ms = 120000, title = "B", omp_session_file = "/s/x_01a1aaaa-0000.jsonl" },
			{ pane = 3, working = true, title = "shell" },
			{ pane = 4, working = false, exited = 0, omp_session_file = "/s/x_01a1bbbb-0000.jsonl" },
		},
	}
	-- JSON null decodes to a sentinel, not nil: `exited = false` stands in for it here.
	local list, quiet, omp_of = agents.from_inspect(tree, T)
	check("the daemon fallback lists live omp panes only", #list == 2 and list[1].pane == 1 and list[2].pane == 2, tostring(#list))
	check("the daemon says working or idle", list[1].state == "working" and list[2].state == "idle")
	check("an idle pane started when it went quiet", quiet[2] == T - 120)
	check("omp ids come from the session file name", omp_of[1] == "01a1edce-b10e" and omp_of[3] == false and omp_of[4] == "01a1bbbb-0000")
	local m: agents.Memory = {}
	agents.observe(m, list, T, quiet)
	check("the fallback has no need-you or done", activity(m, 1) == "working" and activity(m, 2) == "idle")
end

do
	local long = string.rep("é", 200)
	local m: agents.Memory = {}
	agents.observe(m, { raw(7, "idle", { message = "\n  first line  \nsecond line" }), raw(8, "idle", { message = long }) }, T)
	check("only the first line of a reply is kept", m["7"].message == "first line")
	check("a long line is cut by characters", utf8.len(m["8"].message :: string) == agents.HEADLINE_CHARS)
	local decoded = agents.decode({ schema = agents.SCHEMA, at = T, agents = { { pane = 9, state = "idle", since = T, message = "a\nb", alert = true } } })
	check("decode keeps only the headline too", decoded["9"].message == "a" and decoded["9"].alert == true)
	check("decode refuses other schemas", next(agents.decode({ schema = "x", agents = {} })) == nil)
end

do
	local file = {
		schema = "omp-session-board/session@2",
		sessionId = "omp-a",
		title = "A",
		cwd = "/w/a",
		tern = { pane = 1 },
		tracking = true,
		live = true,
		heartbeatAt = os.date("!%Y-%m-%dT%H:%M:%S.000Z", T) :: string,
		activity = { state = "idle", since = os.date("!%Y-%m-%dT%H:%M:%S.000Z", T) :: string },
	}
	local s = board.parse(file) :: board.Session
	local m: agents.Memory = {}
	-- omp-a's state file saved pane 1, but after a restart it runs in pane 4 and
	-- pane 1 is another agent (inspect: false).
	agents.observe(m, { raw(1, "working"), raw(2, "waiting_input", { message = "Pick A or B?", title = "B" }), raw(3, "idle"), raw(4, "idle", { alert = true }) }, T)
	local list = board.with_agents({ s }, agents.rows(m), { [1] = false, [2] = "omp-b", [3] = false, [4] = "omp-a" }, T, true)
	local by: { [string]: board.Session } = {}
	for _, x in list do
		by[x.id] = x
	end
	check("a session with a state file is not listed twice", #list == 4, tostring(#list))
	check("an omp agent is keyed by its session id", by["omp-b"] ~= nil and by["omp-b"].kind == "agent")
	check("a waiting agent carries its question", by["omp-b"].question == "Pick A or B?")
	check("another agent is keyed by pane and has no omp id", by["pane:3"] ~= nil and by["pane:3"].omp_id == nil)
	check("a state file wins over an agent with its session id", by["omp-a"].kind == "board")
	check("a stale saved pane: the state file follows its session id", by["omp-a"].pane == 4 and by["omp-a"].activity == "done")
	check("a stale saved pane: the agent now there keeps its own card", by["pane:1"] ~= nil and by["pane:1"].pane == 1 and by["pane:1"].activity == "working")
	check("the daemon fallback still fixes the pane, not the state", board.with_agents({ s }, agents.rows(m), { [4] = "omp-a" }, T, false)[1].pane == 4
		and board.with_agents({ s }, agents.rows(m), { [4] = "omp-a" }, T, false)[1].activity == "idle")
	local model = board.build(list, { archived = {}, seen = {} }, { keep_exited = true, idle_after_s = 1800 }, T)
	check("agents group by their state", model.counts.need == 1 and model.counts.working == 1 and model.counts.done == 1 and model.counts.idle == 1)
end

do
	-- A state file says done; Tern says the pane is idle with no unseen mark (the user looked).
	local iso = os.date("!%Y-%m-%dT%H:%M:%S.000Z", T - 60) :: string
	local file = {
		schema = "omp-session-board/session@2",
		sessionId = "omp-h",
		tern = { pane = 11 },
		tracking = true,
		live = true,
		heartbeatAt = iso,
		activity = { state = "done", since = iso },
	}
	local s = board.parse(file) :: board.Session
	local m: agents.Memory = {}
	agents.observe(m, { raw(11, "idle") }, T)
	local omp_of: board.OmpOf = { [11] = "omp-h" }
	local seen = board.with_agents({ s }, agents.rows(m), omp_of, T, true)[1]
	check("a window's Tern state wins over the state file", seen.activity == "idle")
	check("done turning idle when you look keeps the turn's end time", seen.since == iso and seen.since_s == T - 60)
	agents.observe(m, { raw(11, "working") }, T + 5)
	local again = board.with_agents({ s }, agents.rows(m), omp_of, T + 5, true)[1]
	check("a new run starts the time over", again.activity == "working" and again.since_s == T + 5)
	agents.observe(m, { raw(11, "idle") }, T + 6)
	check("the daemon fallback keeps the state file's", board.with_agents({ s }, agents.rows(m), omp_of, T, false)[1].activity == "done")
	check("the state file itself is left as it was", s.activity == "done")
	agents.observe(m, { raw(11, "idle", { alert = true }) }, T)
	check("an agreeing state keeps the state file's since", board.with_agents({ s }, agents.rows(m), omp_of, T, true)[1].since == iso)
	s.activity = "failed"
	s.pane = 3
	for _, alert in { true, false } do
		agents.observe(m, { raw(11, "idle", { alert = alert }) }, T)
		local failure = board.with_agents({ s }, agents.rows(m), omp_of, T, true)[1]
		check("failed runs survive the idle or done feed and still follow pane changes",
			failure.activity == "failed" and failure.since == iso and failure.pane == 11)
	end
	agents.observe(m, { raw(11, "working") }, T + 1)
	check("a new run takes over after a failure", board.with_agents({ s }, agents.rows(m), omp_of, T + 1, true)[1].activity == "working")
end

do
	-- Hide an omp agent, reload the plugin (nothing inspected yet), then inspect answers.
	local m: agents.Memory = {}
	agents.observe(m, { raw(6, "idle"), raw(7, "working") }, T)
	local rows = agents.rows(m)
	local p: board.Prefs = { archived = { ["omp-f"] = true }, seen = {} }
	local settings: board.Settings = { keep_exited = true, idle_after_s = 1800 }
	local before = board.with_agents({}, rows, {}, T, true)
	check("after a reload, panes not inspected yet get no card", #before == 0)
	check("ids are not settled before inspect answers", not board.resolved(rows, {}))
	check("one known pane is not enough", not board.resolved(rows, { [6] = "omp-f" }))
	local omp_of: board.OmpOf = { [6] = "omp-f", [7] = false }
	check("ids settle once every pane is known", board.resolved(rows, omp_of))
	local model = board.build(board.with_agents({}, rows, omp_of, T, true), p, settings, T)
	check("a hidden omp agent is still archived after the reload", model.counts.archived == 1 and model.groups[10].cards[1].session.id == "omp-f")
	check("another agent keeps its pane id", model.groups[5].cards[1].session.id == "pane:7")
end

do
	-- Hide a non-omp agent, let the window feed expire (daemon fallback: omp panes only), then restore it.
	local m: agents.Memory = {}
	agents.observe(m, { raw(8, "idle"), raw(9, "idle") }, T)
	local window_rows = agents.rows(m)
	local omp_of: board.OmpOf = { [8] = "omp-g", [9] = false }
	check("a settled window feed may prune", board.can_prune(window_rows, omp_of))
	check("the daemon fallback never prunes", not board.can_prune(nil, omp_of))
	local p: board.Prefs = { archived = { ["pane:9"] = true }, seen = {} }
	local model = board.build(board.with_agents({}, window_rows, omp_of, T, true), p, { keep_exited = true, idle_after_s = 1800 }, T)
	check("the restored non-omp agent is still archived", model.counts.archived == 1 and model.groups[10].cards[1].session.id == "pane:9")
end

do
	local panes: { { pane: number, title: string, omp_session_file: string, exited: number?, hibernated: boolean? } } = {
		{ pane = 8, title = "Build", omp_session_file = "/s/t_abc.jsonl", exited = 0 },
		{ pane = 9, title = "Build", omp_session_file = "/s/t_def.jsonl" },
		{ pane = 10, title = "Build", omp_session_file = "/s/t_abc.jsonl" },
	}
	local block = { id = 10, live = true, focused = true }
	local tab = { number = 4, name = "QA", shown = true, blocks = { block } }
	local session = { name = "Release", shown = false, tabs = { tab } }
	local clients = {
		{ conn = 6, window = "", kind = "window" },
		{ conn = 7, window = "", kind = "window" },
		{ conn = 8, window = "2", kind = "window" },
	}
	local tree = { panes = panes, sessions = { session }, clients = clients }
	local file = "/s/t_abc.jsonl"
	local function target(): number?
		return (navigation.target(tree, "abc", file, 6, ""))
	end
	check("Go follows the live session, ignoring the exited and same-name panes", target() == 10)
	check("preview gives the searchable sidebar name", agents.locations(tree)[10] == "Release › 4 · QA")
	check("a different window key cannot receive the visit", navigation.target(tree, "abc", file, 8, "") == nil)
	clients[1].conn = 9
	check("a reconnect or another client sharing the key is not the sender", target() == nil)
	clients[1].conn = 6
	table.insert(tab.blocks, { id = 9, live = true, focused = true })
	check("a shared split would move another client's focus", target() == nil)
	clients[2].kind = "remote"
	check("a remote viewer also shares the selected split", target() == nil)
	clients[2].kind = "cli"
	check("an inspector and a different window key do not block a split", target() == 10)
	clients[1].kind = "remote"
	check("an unshared remote connection can navigate", target() == 10)
	table.remove(tab.blocks)
	block.live = false
	check("a dead block cannot be visited", target() == nil)
	block.live = true
	check("a detached pane cannot be focused", navigation.target({ panes = panes, sessions = {}, clients = clients }, "abc", file, 6, "") == nil)
	panes[3].hibernated = true
	check("a frozen or waking pane still has a file but must not be visited", target() == nil)
	panes[3].hibernated = false
	panes[3].omp_session_file = "/other/t_abc.jsonl"
	check("same ID in another window's data directory cannot stand in for the target", target() == nil)
	panes[3].omp_session_file = file
	table.insert(panes, { pane = 11, title = "Build", omp_session_file = "/s/t_abc.jsonl" })
	check("two live owners are ambiguous", target() == nil)
end

do
	local m: agents.Memory = {}
	local agent = raw(10, "working")
	agent.file_digest = "first"
	agents.observe(m, { agent }, T)
	m = agents.decode({ schema = agents.SCHEMA, agents = agents.rows(m) })
	check("the title's file identity survives the feed", m["10"].file_digest == "first")
	agent.file_digest = "replacement"
	agents.observe(m, { agent }, T + 5)
	check("a new agent in the same pane starts its own activity", m["10"].since == T + 5)
	local line = string.rep("界", 40000)
	check("preview cuts a long UTF-8 title at a character boundary", agents.preview(line) == string.rep("界", 159) .. "…")
	check("preview does not scan through an unbounded whitespace run", agents.preview("A" .. string.rep(" ", 40000) .. "B") == "A")
end

do
	local rows: { agents.Row } = { { pane = 1, state = "idle", alert = false, since = T, cwd = "C:\\工作\\项目\\" } }
	local ids: board.OmpOf = { [1] = false }
	check("Windows agent titles use the last directory", board.with_agents({}, rows, ids, T, true, true)[1].title == "项目")
	rows[1].cwd = "/home/u/a\\b"
	check("POSIX agent titles keep literal backslashes", board.with_agents({}, rows, ids, T, true, false)[1].title == "a\\b")
end

if failures > 0 then
	error(failures .. " failed")
end
print("all passed")
