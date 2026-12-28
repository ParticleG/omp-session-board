--!strict
-- Tests for agents.luau and board.with_agents under the plain `luau` CLI:
-- luau tests/agents.test.luau

require("./i18n_stub")
local agents = require("../agents")
local board = require("../board")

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

local function group_of(model: board.Model, id: string): string?
	for _, group in model.groups do
		for _, card in group.cards do
			if card.session.id == id then return group.id end
		end
	end
	return nil
end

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

	agents.observe(m, { raw(4, "idle", { alert = true }) }, T + 7)
	check("an unseen turn entirely between samples has a new stamp", m["4"].since == T + 7)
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
	check("only live panes supply session identities", omp_of[1] == "01a1edce-b10e" and omp_of[3] == false and omp_of[4] == nil)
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
end

do
	local feeds: agents.Feeds = {}
	local first, second = {}, {}
	agents.observe(first, { raw(4, "idle"), raw(5, "working") }, T)
	agents.observe(second, { raw(5, "waiting_input"), raw(6, "working") }, T + 1)
	agents.receive(feeds, "", agents.rows(first), T)
	agents.receive(feeds, "other", agents.rows(second), T + 1)
	agents.receive(feeds, "", agents.rows(first), T + 2)
	local merged = agents.merge(feeds, T + 2) :: { agents.Row }
	check("overlap keeps the latest state, not a stale heartbeat", #merged == 3
		and merged[1].pane == 4 and merged[2].state == "waiting_input" and merged[3].pane == 6)
	agents.receive(feeds, "", {}, T + 3)
	local left = agents.merge(feeds, T + 3) :: { agents.Row }
	check("empty report cannot remove another window's rows", #left == 2 and left[1].pane == 5)
	local empty = agents.merge(feeds, T + agents.STALE_S + 2)
	check("only the stale window expires", empty ~= nil and #empty == 0)
	check("no reporting window differs from zero agents", agents.merge(feeds, T + agents.STALE_S + 4) == nil)
	local _, _, ids = agents.from_inspect({ panes = { { pane = 4, exited = 0, omp_session_file = "old_abcd.jsonl" } } }, T)
	check("an exited shell is not a target", ids[4] == nil)
end

do
	local list, _, ids, valid = agents.from_inspect({ panes = {
		{ pane = 5, omp_session_file = "first_abcd.jsonl" },
		{ pane = 5, omp_session_file = "second_cdef.jsonl" },
		{ pane = -1, omp_session_file = "bad_abcd.jsonl" },
		{ pane = 1.5, omp_session_file = "bad_cdef.jsonl" },
	} }, T)
	check("invalid and contradictory pane evidence cannot create a card or target",
		not valid and #list == 0 and not next(ids))
	local _, _, _, empty = agents.from_inspect({ panes = {} }, T)
	local _, _, _, missing = agents.from_inspect({}, T)
	check("an empty inspection proves absence; a missing inventory does not", empty and not missing)
	local panes: { { [string]: any } } = {
		{ pane = 1, omp_session_file = "" }, { pane = 2, omp_session_file = false }, { pane = 3, exited = 0 },
	}
	local _, _, known, complete = agents.from_inspect({ panes = panes }, T)
	check("non-omp and exited panes do not invalidate inspection",
		complete and known[1] == false and known[2] == false and known[3] == nil)
	local _, _, unknown, trusted = agents.from_inspect({ panes = { { pane = 8, omp_session_file = "broken.jsonl" } } }, T)
	check("a malformed session path cannot prove a pane is non-omp", not trusted and unknown[8] == nil)
end

do
	local feeds: agents.Feeds = {}
	local stamps: agents.Memory = {}
	local first: agents.Memory = {}
	local second: agents.Memory = {}
	local ids: board.OmpOf = { [4] = "omp-a" }
	local function sample(key: string, window: agents.Memory, now: number): board.Session
		agents.receive(feeds, key, agents.rows(window), now)
		local rows = agents.merge(feeds, now) :: { agents.Row }
		local stable = agents.stabilize(stamps, rows, ids, now)
		return board.with_agents({}, stable, ids, now, true)[1]
	end
	agents.observe(first, { raw(4, "idle", { alert = true }) }, T)
	local done = sample("first", first, T)
	local prefs: board.Prefs = { archived = {}, seen = { [done.id] = done.since } }
	local settings: board.Settings = { keep_exited = true, idle_after_s = 1800 }
	agents.observe(second, { raw(4, "idle", { alert = true, title = "Updated" }) }, T + 5)
	local joined = sample("second", second, T + 5)
	check("a new window cannot reset the age or unread status of a finished turn",
		joined.since_s == T and joined.title == "Updated" and board.group(joined, prefs, settings, T + 5) == "idle")
	check("stabilizing does not change the source used to order reports", feeds.second.rows[1].since == T + 5)
	agents.observe(second, { raw(4, "working") }, T + 6)
	check("a real transition gets a new stamp", sample("second", second, T + 6).since_s == T + 6)
	agents.observe(second, { raw(4, "idle", { alert = true }) }, T + 8)
	local finished = sample("second", second, T + 8)
	check("the next finished turn is unread", finished.since_s == T + 8 and board.group(finished, prefs, settings, T + 8) == "done")
	ids[4] = "omp-b"
	local switched = sample("second", second, T + 9)
	check("an unchanged pane state cannot date a different session", switched.id == "omp-b" and switched.since_s == T + 9)
	agents.stabilize(stamps, {}, ids, T + 10)
	agents.observe(first, {}, T + 10)
	agents.observe(first, { raw(4, "idle", { alert = true }) }, T + 11)
	check("a returning session does not inherit a stamp across a gap", sample("first", first, T + 11).since_s == T + 11)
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
	check("a prior reply is not a current approval", by["omp-b"].question == "session.waiting_for_you")
	check("another agent is keyed by pane and has no omp id", by["pane:3"] ~= nil and by["pane:3"].omp_id == nil)
	check("a state file wins over an agent with its session id", by["omp-a"].kind == "board")
	check("a stale saved pane: the state file follows its session id", by["omp-a"].pane == 4 and by["omp-a"].activity == "done")
	local addresses = agents.locations({ sessions = {
		{ name = "Default", tabs = { { number = 1, name = "Meeting", blocks = { { id = 1 } } } } },
		{ name = "AstrBot Child", tabs = { { number = 3, name = "Meeting", blocks = { { id = 4 }, { id = 2 } } } } },
	} })
	local bound = board.with_agents({ s }, {}, { [1] = false, [4] = s.id }, T, true, addresses)[1]
	check("a renamed tab in another session is found even between agent reports",
		bound.pane == 4 and bound.location == "AstrBot Child › 3 · Meeting" and addresses[2] == bound.location)
	local moved = agents.locations({ sessions = { { name = "Inbox", tabs = { { number = 2, blocks = { { id = 4 } } } } } } })
	check("moving the tab updates the address without changing the cached file",
		board.with_agents({ s }, {}, { [4] = s.id }, T, true, moved)[1].location == "Inbox › 2" and not s.location and s.pane == 1)
	local conflicts: { [string]: board.OmpOf } = { replaced = { [1] = false }, ambiguous = { [1] = s.id, [4] = s.id } }
	for kind, ids in conflicts do
		local missing = board.with_agents({ s }, agents.rows(m), ids, T, true, addresses)[1]
		check(kind .. " binding supplies neither address nor jump", not missing.location and not missing.pane)
	end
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
	s.activity = "working"
	check("a quiet background run does not finish early", board.with_agents({ s }, agents.rows(m), omp_of, T, true)[1].activity == "working")
	s.activity = "waiting"
	s.question = "Approve?"
	local blocked = board.with_agents({ s }, agents.rows(m), omp_of, T, true)[1]
	check("an outstanding approval wins over an idle pane", blocked.activity == "waiting" and blocked.question == "Approve?")
	s.activity, s.question, s.message = "failed", nil, "Run stopped with an error"
	local failed = board.with_agents({ s }, agents.rows(m), omp_of, T, true)[1]
	check("unread alerts cannot turn an execution failure into a reply", failed.activity == "failed")
	local request = raw(11, "waiting_input")
	request.delivery_error = "Cannot deliver prompt"
	agents.observe(m, { request }, T + 7)
	local waiting = board.with_agents({ s }, agents.rows(m), omp_of, T + 7, true)[1]
	check("a delivery error cannot replace a run failure with a question", waiting.activity == "failed" and waiting.question == nil)
	local queued = raw(11, "working")
	queued.busy = false
	agents.observe(m, { queued }, T + 7)
	check("a pending prompt is not a running turn", activity(m, 11) == "idle")
	queued.busy = true
	agents.observe(m, { queued }, T + 8)
	check("the actual turn starts later", activity(m, 11) == "working" and m["11"].since == T + 8)
	agents.observe(m, { raw(11, "working") }, T + 8)
	check("a new run clears the error", board.with_agents({ s }, agents.rows(m), omp_of, T + 8, true)[1].activity == "working")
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
	agents.observe(m, { raw(6, "idle"), raw(7, "exited") }, T + 1)
	check("exited panes are not required for coverage or preference pruning",
		board.can_prune(agents.rows(m), { [6] = "omp-f" }))
	local omp_of: board.OmpOf = { [6] = "omp-f", [7] = false }
	check("ids settle once every pane is known", board.resolved(rows, omp_of))
	local model = board.build(board.with_agents({}, rows, omp_of, T, true), p, settings, T)
	check("a hidden omp agent is still archived after the reload", model.counts.archived == 1 and group_of(model, "omp-f") == "archived")
	check("another agent keeps its pane id", group_of(model, "pane:7") == "working")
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
	check("the restored non-omp agent is still archived", model.counts.archived == 1 and group_of(model, "pane:9") == "archived")
end

if failures > 0 then
	error(failures .. " failed")
end
print("all passed")
