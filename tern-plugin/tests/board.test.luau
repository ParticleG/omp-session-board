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
	local tracking = opts.tracking ~= false
	return {
		schema = "omp-session-board/session@2",
		sessionId = id,
		title = opts.title or id,
		cwd = "/home/u/work/" .. id,
		tern = { pane = opts.pane or 11 },
		tracking = tracking,
		live = opts.live ~= false,
		heartbeatAt = iso(opts.heartbeat_ago or 10),
		activity = {
			state = opts.activity or "idle",
			since = iso(opts.since_ago or 60),
			message = opts.message,
			question = opts.question,
		},
		turn = 2,
		resume = { argv = { "omp", "--resume", id }, cwd = "/home/u/work/" .. id },
		preset = if tracking then { id = "status", name = "Status card" } else nil,
		columns = if tracking
			then ({
				{ id = "goal", label = "Goal", method = "prompt", status = "fresh", text = "Ship " .. id, height = 3 },
				{ id = "decided", label = "Decided", method = "raw", status = "fresh", items = opts.decided or {}, height = 4 },
				{ id = "waitingOnMe", label = "Waiting on me", method = "prompt", attention = true, status = opts.waiting_status or "fresh", text = opts.waiting or "none" },
			} :: { any })
			else {},
		writer = { state = "idle", model = "@smol" },
	}
end

local function parse(r: { [string]: any }): board.Session
	return board.parse(r) :: board.Session
end

local function prefs(archived: { [string]: boolean }?, seen: { [string]: string }?): board.Prefs
	return { archived = archived or {}, seen = seen or {} }
end

local SETTINGS: board.Settings = { keep_exited = true, idle_after_s = 1800 }

local function group_of(s: board.Session, p: board.Prefs?, st: board.Settings?): string?
	local g = board.group(s, p or prefs(), st or SETTINGS, NOW)
	return g
end

-- time helpers
check("epoch reads UTC", board.epoch("1970-01-02T00:00:01Z") == 86401)
check("epoch leap year", board.epoch("2024-02-29T00:00:00Z") == 1709164800)
check("epoch rejects junk", board.epoch("yesterday") == nil)
check("age units", board.age(3) == "now" and board.age(42) == "42s" and board.age(300) == "5m" and board.age(7200) == "2h")

-- parsing
check("parse rejects other schemas", board.parse({ schema = "omp-session-board/session@1", sessionId = "a" }) == nil)
local s = parse(raw("a", { decided = { { text = "选 A 不选 B", at = iso(5) } } }))
check("parse keeps items verbatim", s.columns[2].items ~= nil and (s.columns[2].items :: any)[1].text == "选 A 不选 B")
check("parse reads activity", parse(raw("w", { activity = "waiting", question = "A or B?" })).question == "A or B?")

-- groups from activity
check("waiting needs you", group_of(parse(raw("a", { activity = "waiting" }))) == "need")
check("working", group_of(parse(raw("a", { activity = "working" }))) == "working")
check("a fresh finished run is done", group_of(parse(raw("a", { activity = "done" }))) == "done")
check("a finished run you saw is idle", group_of(parse(raw("a", { activity = "done" })), prefs(nil, { a = iso(60) })) == "idle")
check("an old finished run is idle", group_of(parse(raw("a", { activity = "done", since_ago = 4000 }))) == "idle")
check("never ran is idle", group_of(parse(raw("a", { activity = "idle" }))) == "idle")
local function attention_of(waiting: string): string?
	local _, a = board.group(parse(raw("a", { activity = "done", waiting = waiting })), prefs(), SETTINGS, NOW)
	return a
end
check("a finished turn that left something for you is your turn", group_of(parse(raw("a", { activity = "done", waiting = "Pick schema A or B?" }))) == "turn"
	and attention_of("Pick schema A or B?") == "Pick schema A or B?")
check("so is an idle one you have seen", group_of(parse(raw("a", { activity = "done", waiting = "Pick A?" })), prefs(nil, { a = iso(60) })) == "turn")
check("a working agent stays working whatever the column says", group_of(parse(raw("a", { activity = "working", waiting = "Pick A?" }))) == "working")
check("a blocking question is need you, not your turn", group_of(parse(raw("a", { activity = "waiting", question = "Approve?", waiting = "Pick A?" }))) == "need")
check("an untracked session has no your turn", group_of(parse(raw("u", { tracking = false, activity = "done" }))) == "done")
check("an earlier run's question, not yet rewritten (stale), is not your turn",
	group_of(parse(raw("a", { activity = "done", waiting = "Pick A?", waiting_status = "stale" }))) == "done")
check("an earlier run's question after a writer failure is not your turn",
	group_of(parse(raw("a", { activity = "idle", waiting = "Pick A?", waiting_status = "failed" }))) == "idle")
check("the writer's updated answer for this run is your turn again",
	group_of(parse(raw("a", { activity = "done", waiting = "Now pick B?", waiting_status = "fresh" }))) == "turn")
for _, none in { "None.", "none", "无", "无。", "none，无待答问题。启用需你操作：推送", "none（无待决问题）", "None — the agent asked nothing", "无待决问题；实际验证需由你在测试环境操作", "Nothing." } do
	check("“" .. none .. "” says none", attention_of(none) == nil)
end
for _, some in { "需要你选：先装现成插件试用", "无法继续：需要你的 token", "Nobody answered: pick A or B", "没有阻塞项。代理留下两点待你决定" } do
	check("“" .. some .. "” asks something", attention_of(some) == some)
end
check("untracked sessions use activity only", group_of(parse(raw("u", { tracking = false, activity = "working" }))) == "working")

-- exited and archived
check("a clean exit of a tracked session is exited", group_of(parse(raw("x", { live = false }))) == "exited")
check("a stale heartbeat is exited", group_of(parse(raw("x", { heartbeat_ago = 600 }))) == "exited")
check("exited sessions are hidden when not kept", group_of(parse(raw("x", { live = false })), nil, { keep_exited = false, idle_after_s = 1800 }) == nil)
check("an exited untracked session is not shown", group_of(parse(raw("u", { tracking = false, live = false }))) == nil)
check("hidden goes to archived, live or exited", group_of(parse(raw("a", { activity = "working" })), prefs({ a = true })) == "archived"
	and group_of(parse(raw("x", { live = false })), prefs({ x = true })) == "archived")

-- build: order, counts, stale cleanup
local sessions = {
	parse(raw("idle-1", { activity = "idle", since_ago = 500 })),
	parse(raw("asks", { activity = "waiting", question = "Approve?" })),
	parse(raw("busy", { activity = "working" })),
	parse(raw("done-old", { activity = "done", since_ago = 900 })),
	parse(raw("done-new", { activity = "done", since_ago = 30 })),
	parse(raw("gone", { live = false })),
	parse(raw("hidden", { activity = "working" })),
	parse(raw("crashed", { tracking = false, heartbeat_ago = 3600 })),
}
local m = board.build(sessions, prefs({ hidden = true }), SETTINGS, NOW)
local order = {}
for _, g in m.groups do
	table.insert(order, g.id)
end
check("groups in order", table.concat(order, ",") == "need,turn,working,done,idle,exited,archived")
check("counts", m.counts.need == 1 and m.counts.working == 1 and m.counts.done == 2 and m.counts.idle == 1
	and m.counts.exited == 1 and m.counts.archived == 1 and m.total == 7)
check("done sorted newest first", m.groups[4].cards[1].session.id == "done-new")
check("need card carries the question", m.groups[1].cards[1].attention == "Approve?")
check("a crashed untracked file is marked for cleanup", #m.stale_untracked == 1 and m.stale_untracked[1] == "crashed")

-- helpers
check("short_path", board.short_path("/home/u/work/a", "/home/u") == "~/work/a" and board.short_path("/tmp", "/home/u") == "/tmp")
check("shell_join plain", board.shell_join({ "omp", "--resume", "019a-b_c.d" }) == "omp --resume 019a-b_c.d")
check("shell_join quotes", board.shell_join({ "echo", "it's here" }) == "echo 'it'\\''s here'")

if failures > 0 then
	error(failures .. " test(s) failed")
end
print("all passed")
