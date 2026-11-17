--!strict
-- Tests for board.luau under the plain `luau` CLI: luau tests/board.test.luau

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

local NOW = board.epoch("2026-11-17T08:00:00.000Z") :: number

local function iso(seconds_ago: number): string
	return os.date("!%Y-%m-%dT%H:%M:%S.000Z", NOW - seconds_ago) :: string
end

local function raw(id: string, opts: { [string]: any }): { [string]: any }
	return {
		schema = "omp-session-board/session@1",
		sessionId = id,
		title = opts.title or id,
		cwd = "/work/" .. id,
		tern = { pane = opts.pane },
		tracking = opts.tracking ~= false,
		live = opts.live ~= false,
		heartbeatAt = iso(opts.heartbeat_ago or 10),
		turn = 2,
		resume = { argv = { "omp", "--resume", id }, cwd = "/work/" .. id },
		decided = { items = opts.decided or {}, dropped = 0 },
		done = { commits = {}, files = {} },
		columns = {
			goal = { text = "Ship " .. id, status = "fresh", updatedAt = iso(30) },
			inProgress = { status = "stale" },
			waitingOnMe = { text = opts.waiting or "none", status = "fresh" },
			next = { status = "pending" },
		},
		writer = { state = "idle", model = "@smol" },
	}
end

local function prefs(archived: { [string]: boolean }?, keep_exited: boolean?): board.Prefs
	return { archived = archived or {}, removing = {}, keep_exited = keep_exited ~= false }
end

local function parse(r: { [string]: any }): board.Session
	return board.parse(r) :: board.Session
end

-- epoch / age
check("epoch reads UTC", board.epoch("1970-01-02T00:00:01Z") == 86401)
check("epoch leap year", board.epoch("2024-02-29T00:00:00Z") == 1709164800)
check("epoch rejects junk", board.epoch("yesterday") == nil)
check("age units", board.age(3) == "now" and board.age(42) == "42s" and board.age(300) == "5m" and board.age(7200) == "2h")

-- parse
check("parse rejects other schemas", board.parse({ schema = "x", sessionId = "a" }) == nil)
local s = parse(raw("a", { decided = { { at = iso(5), text = "选 A 不选 B" } } }))
check("parse keeps decided text verbatim", s.decided[1].text == "选 A 不选 B")
check("parse defaults missing column text to nil", s.columns.inProgress.text == nil and s.columns.inProgress.status == "stale")

-- status
check("fresh heartbeat is live", board.status(s, NOW) == "live")
check("stale heartbeat is exited", board.status(parse(raw("b", { heartbeat_ago = 600 })), NOW) == "exited")
check("clean exit is exited", board.status(parse(raw("c", { live = false })), NOW) == "exited")
check("tracking off", board.status(parse(raw("d", { tracking = false })), NOW) == "off")

-- needs_you
check("none does not need you", not board.needs_you(parse(raw("e", { waiting = "None." }))))
check("chinese none does not need you", not board.needs_you(parse(raw("e2", { waiting = "无" }))))
check("a question needs you", board.needs_you(parse(raw("f", { waiting = "Pick schema A or B?" }))))

-- build: ordering, archive, exited retention
local sessions = {
	parse(raw("idle-live", {})),
	parse(raw("asks", { waiting = "Approve the migration?", pane = 4 })),
	parse(raw("gone", { live = false })),
	parse(raw("parked", {})),
}
local model = board.build(sessions, prefs({ parked = true }), NOW)
check("needs-you first, exited last", model.active[1].id == "asks" and model.active[2].id == "idle-live" and model.active[3].id == "gone")
check("archived cards move to the archive", #model.archived == 1 and model.archived[1].id == "parked" and model.archived[1].archived)
check("counts", model.counts.live == 3 and model.counts.exited == 1 and model.counts.needs_you == 1)
check("live card with a pane can be focused", model.active[1].can_focus and not model.active[1].can_resume)
check("exited card can be resumed", model.active[3].can_resume and not model.active[3].can_focus)
check("columns keep their status", model.active[2].columns[2].status == "stale" and model.active[2].columns[2].text == "—")

local hidden = board.build(sessions, prefs({}, false), NOW)
check("exited sessions hidden when not kept", #hidden.active == 3 and hidden.hidden_exited == 1)

local removing = board.build(sessions, { archived = {}, removing = { asks = true }, keep_exited = true }, NOW)
check("sessions being removed are not shown", #removing.active == 3 and removing.counts.needs_you == 0)

-- decided shows the newest few
local many = {}
for i = 1, 5 do
	table.insert(many, { at = iso(100 - i), text = "msg " .. i })
end
local card = board.build({ parse(raw("m", { decided = many })) }, prefs(), NOW).active[1]
check("decided shows the newest 3", #card.decided == 3 and card.decided[3].text == "msg 5" and card.decided_more == 2)

-- shell_join
check("shell_join plain", board.shell_join({ "omp", "--resume", "019a-b_c.d" }) == "omp --resume 019a-b_c.d")
check("shell_join quotes", board.shell_join({ "echo", "it's here" }) == "echo 'it'\\''s here'")

if failures > 0 then
	error(failures .. " test(s) failed")
end
print("all passed")
