--!strict
-- Tests for agents.luau and board.with_agents under the plain `luau` CLI:
-- luau tests/agents.test.luau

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

local function raw(pane: number, state: string, extra: { [string]: any }?): agents.Raw
	local e: { [string]: any } = extra or {}
	return { pane = pane, state = state, cwd = e.cwd or "/w/p" .. pane, title = e.title, last_message = e.message }
end

local function activity(m: agents.Memory, pane: number): string?
	return agents.activity(m[tostring(pane)])
end

do
	local m: agents.Memory = {}
	agents.observe(m, { raw(1, "idle"), raw(2, "working"), raw(3, "waiting_input") }, nil, T)
	check("first sight reports no turn", activity(m, 1) == "idle")
	check("working", activity(m, 2) == "working")
	check("waiting_input needs you", activity(m, 3) == "waiting")

	agents.observe(m, { raw(1, "idle"), raw(2, "idle"), raw(3, "waiting_input") }, nil, T + 5)
	check("a turn that ended unfocused is done", activity(m, 2) == "done")
	check("since moves with the state", m["2"].since == T + 5)

	agents.see(m, 2)
	check("focusing it makes it idle", activity(m, 2) == "idle")

	agents.observe(m, { raw(2, "working") }, nil, T + 6)
	agents.observe(m, { raw(2, "idle") }, 2, T + 7)
	check("a turn that ends while focused is seen", activity(m, 2) == "idle")
	check("panes no longer listed are forgotten", m["1"] == nil and m["3"] == nil)

	agents.observe(m, { raw(2, "exited") }, nil, T + 8)
	check("exited has no activity", activity(m, 2) == nil)
end

do
	local m: agents.Memory = {}
	agents.observe(m, { raw(5, "working") }, nil, T)
	agents.finished(m, 5, "failed", nil, T + 1)
	agents.observe(m, { raw(5, "idle") }, nil, T + 2)
	check("a failed turn is held until idle", m["5"].turn == "failed" and activity(m, 5) == "done")
end

do
	local long = string.rep("é", 200)
	local m: agents.Memory = {}
	agents.observe(m, { raw(7, "idle", { message = "\n  first line  \nsecond line" }), raw(8, "idle", { message = long }) }, nil, T)
	check("only the first line of a reply is kept", m["7"].message == "first line")
	check("a long line is cut by characters", utf8.len(m["8"].message :: string) == agents.HEADLINE_CHARS)
	local decoded = agents.decode({ schema = agents.SCHEMA, at = T, agents = { { pane = 9, state = "idle", since = T, message = "a\nb" } } })
	check("decode keeps only the headline too", decoded["9"].message == "a")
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
	agents.observe(m, { raw(1, "working"), raw(2, "waiting_input", { message = "Pick A or B?", title = "B" }), raw(3, "idle"), raw(4, "idle") }, nil, T)
	local list = board.with_agents({ s }, agents.rows(m), { [2] = "omp-b", [4] = "omp-a" }, T)
	local by: { [string]: board.Session } = {}
	for _, x in list do
		by[x.id] = x
	end
	check("a pane with a state file is not listed twice", #list == 3, tostring(#list))
	check("an omp agent is keyed by its session id", by["omp-b"] ~= nil and by["omp-b"].kind == "agent")
	check("a waiting agent carries its question", by["omp-b"].question == "Pick A or B?")
	check("another agent is keyed by pane and has no omp id", by["pane:3"] ~= nil and by["pane:3"].omp_id == nil)
	check("a state file wins over an agent with its session id", by["omp-a"].kind == "board")
	local model = board.build(list, { archived = {}, seen = {} }, { keep_exited = true, idle_after_s = 1800 }, T)
	check("agents group by their state", model.counts.need == 1 and model.counts.idle == 2, tostring(model.counts.need))
end

if failures > 0 then
	error(failures .. " failed")
end
print("all passed")
