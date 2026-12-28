--!strict
-- Tests for board.luau under the plain `luau` CLI: luau tests/board.test.luau

require("./i18n_stub")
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

local NOW = board.epoch("2026-11-17T08:00:00.000Z") :: number

local function iso(seconds_ago: number): string
	return os.date("!%Y-%m-%dT%H:%M:%S.000Z", NOW - seconds_ago) :: string
end

local function raw(id: string, opts: { [string]: any }): { [string]: any }
	local tracking = opts.tracking ~= false
	return {
		schema = "omp-session-board/session@2",
		sessionId = id,
		sessionFile = opts.file,
		title = opts.title or id,
		cwd = "/home/u/work/" .. id,
		tern = { pane = opts.pane or 11 },
		tracking = tracking,
		live = opts.live ~= false,
		heartbeatAt = iso(opts.heartbeat_ago or 10),
		endedAt = if opts.ended_ago then iso(opts.ended_ago) else nil,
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
				{
					id = "waitingOnMe",
					label = "Waiting on me",
					method = "prompt",
					attention = true,
					status = opts.waiting_status or "fresh",
					text = opts.waiting or "none",
					attentionKind = opts.waiting_kind,
				},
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

-- parsing
check("parse rejects other schemas", board.parse({ schema = "omp-session-board/session@1", sessionId = "a" }) == nil)
local s = parse(raw("a", { decided = { { text = "选 A 不选 B", at = iso(5) } } }))
check("parse keeps items verbatim", s.columns[2].items ~= nil and (s.columns[2].items :: any)[1].text == "选 A 不选 B")
check("parse reads activity", parse(raw("w", { activity = "waiting", question = "A or B?" })).question == "A or B?")

-- groups from activity
check("waiting needs you", group_of(parse(raw("a", { activity = "waiting" }))) == "need")
check("working", group_of(parse(raw("a", { activity = "working" }))) == "working")
local failed, failureText, ask = board.group(parse(raw("a", { activity = "failed", waiting = "Pick one?", waiting_kind = "decide" })), prefs(), SETTINGS, NOW)
check("a failed run does not inherit a decision or become done", failed == "failed" and failureText == nil and ask == nil)
check("untracked runs can fail too", group_of(parse(raw("a", { activity = "failed", tracking = false }))) == "failed")
check("a fresh finished run is done", group_of(parse(raw("a", { activity = "done" }))) == "done")
check("a finished run you saw is idle", group_of(parse(raw("a", { activity = "done" })), prefs(nil, { a = iso(60) })) == "idle")
check("an old finished run is idle", group_of(parse(raw("a", { activity = "done", since_ago = 4000 }))) == "idle")
check("never ran is idle", group_of(parse(raw("a", { activity = "idle" }))) == "idle")
local function attention_of(waiting: string, kind: string?): (string?, string?)
	local _, a, ask = board.group(parse(raw("a", { activity = "done", waiting = waiting, waiting_kind = kind })), prefs(), SETTINGS, NOW)
	return a, ask
end
local function kind_group(kind: string?, waiting: string?): string?
	return group_of(parse(raw("a", { activity = "done", waiting = waiting or "Pick schema A or B?", waiting_kind = kind })))
end
check("a finished turn that leaves a choice is Decide", kind_group("decide") == "decide" and attention_of("Pick A or B?", "decide") == "Pick A or B?")
check("one that leaves only a step for you is To do", kind_group("act", "Run make deploy") == "act" and select(2, attention_of("Run it", "act")) == "act")
check("one the writer says leaves nothing is Done, whatever the text", kind_group("none", "需要你选") == "done")
check("an unclassified column (older backend) counts as Decide", kind_group(nil) == "decide")
check("so is an idle one you have seen", group_of(parse(raw("a", { activity = "done", waiting = "Pick A?", waiting_kind = "act" })), prefs(nil, { a = iso(60) })) == "act")
check("a working agent stays working whatever the column says", group_of(parse(raw("a", { activity = "working", waiting = "Pick A?" }))) == "working")
check("a blocking question is need you, not Decide", group_of(parse(raw("a", { activity = "waiting", question = "Approve?", waiting = "Pick A?" }))) == "need")
check("an untracked session has no Decide or To do", group_of(parse(raw("u", { tracking = false, activity = "done" }))) == "done")
check("an earlier run's question, not yet rewritten (stale), counts for nothing",
	group_of(parse(raw("a", { activity = "done", waiting = "Pick A?", waiting_kind = "decide", waiting_status = "stale" }))) == "done")
check("an earlier run's question after a writer failure counts for nothing",
	group_of(parse(raw("a", { activity = "idle", waiting = "Pick A?", waiting_status = "failed" }))) == "idle")
check("the writer's updated answer for this run counts again",
	group_of(parse(raw("a", { activity = "done", waiting = "Now pick B?", waiting_kind = "act", waiting_status = "fresh" }))) == "act")
check("an archived card keeps what it asks for its badge", select(3, board.group(parse(raw("h", { waiting = "Run it", waiting_kind = "act" })), prefs({ h = true }), SETTINGS, NOW)) == "act")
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
	parse(raw("error", { activity = "failed" })),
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
check("groups in order", table.concat(order, ",") == "need,decide,act,follow,working,failed,done,idle,exited,archived")
check("counts", m.counts.need == 1 and m.counts.working == 1 and m.counts.failed == 1 and m.counts.done == 2 and m.counts.idle == 1
	and m.counts.exited == 1 and m.counts.archived == 1 and m.total == 8)
check("failures have a distinct error group", m.groups[6].tone == "error" and m.groups[6].cards[1].session.id == "error")
check("done sorted newest first", m.groups[7].cards[1].session.id == "done-new")
check("need card carries the question", m.groups[1].cards[1].attention == "Approve?")
check("a crashed untracked file is marked for cleanup", #m.remove == 1 and m.remove[1] == "crashed")

-- retention of exited sessions
local DAY = 86400
local KEEP7: board.Settings = { keep_exited = true, idle_after_s = 1800, exited_keep_s = 7 * DAY }
local function removed(list: { board.Session }, p: board.Prefs?, st: board.Settings): { [string]: boolean }
	local out = {}
	for _, id in board.build(list, p or prefs(), st, NOW).remove do
		out[id] = true
	end
	return out
end
local exits = {
	parse(raw("old", { live = false, ended_ago = 8 * DAY, heartbeat_ago = 8 * DAY })),
	parse(raw("recent", { live = false, ended_ago = 6 * DAY, heartbeat_ago = 6 * DAY })),
	parse(raw("crashed-old", { heartbeat_ago = 8 * DAY })),
	parse(raw("hidden-old", { live = false, ended_ago = 8 * DAY, heartbeat_ago = 8 * DAY })),
	parse(raw("running", { activity = "idle", since_ago = 30 * DAY })),
}
local r = removed(exits, prefs({ ["hidden-old"] = true }), KEEP7)
check("an exit older than the retention is deleted", r.old == true)
check("a recent exit is kept", r.recent == nil)
check("a crash counts from its last heartbeat", r["crashed-old"] == true)
check("an archived exit is deleted too", r["hidden-old"] == true)
check("a running session is never deleted, however old", r.running == nil)
local kept = board.build(exits, prefs(), KEEP7, NOW)
check("a deleted session gets no card", kept.counts.exited == 1 and kept.groups[9].cards[1].session.id == "recent")
check("0 days keeps every exit", next(removed(exits, nil, SETTINGS)) == nil)
check("with Keep exited off a crash still goes after the retention",
	removed(exits, nil, { keep_exited = false, idle_after_s = 1800, exited_keep_s = 7 * DAY })["crashed-old"] == true)

-- an exited session omp cannot reopen
do
	local deleted = parse(raw("deleted", { live = false, ended_ago = 60 }))
	deleted.missing = true
	local kept_one = parse(raw("kept", { live = false, ended_ago = 60 }))
	local m2 = board.build({ deleted, kept_one }, prefs(), SETTINGS, NOW)
	check("an exited session whose omp file is gone gets no card and is removed, retention or not",
		m2.counts.exited == 1 and m2.groups[9].cards[1].session.id == "kept" and #m2.remove == 1 and m2.remove[1] == "deleted")
	local hidden = parse(raw("hidden-gone", { live = false, ended_ago = 60 }))
	hidden.missing = true
	check("archived ones too", board.build({ hidden }, prefs({ ["hidden-gone"] = true }), SETTINGS, NOW).remove[1] == "hidden-gone")
	check("parse keeps the omp session file", parse(raw("f", {})).session_file == nil
		and (board.parse({ schema = board.SCHEMA, sessionId = "g", sessionFile = "/s/g.jsonl" }) :: board.Session).session_file == "/s/g.jsonl")
end

-- Markdown that renders as meant
local md_cases: { { string } } = {
	{ "a closing ** after 。 before a letter", "- **a. 推荐（推荐）。**例如 `roster-task`", "- **a. 推荐（推荐）**。例如 `roster-task`" },
	{ "an opening ** before 「 after a letter", "例**「重点」**说明", "例「**重点**」说明" },
	{ "ASCII punctuation too", "**done.**Next", "**done**.Next" },
	{ "bold that already renders is left alone", "看**这里**吧，**ok** and **end。** then", "看**这里**吧，**ok** and **end。** then" },
	{ "code spans are left alone", "`**a。**b` and **c。**d", "`**a。**b` and **c**。d" },
	{ "fenced code is left alone", "```\n**a。**b\n```\n**c。**d", "```\n**a。**b\n```\n**c**。d" },
	{ "each line on its own", "- **a。**x\n- **b。**y", "- **a**。x\n- **b**。y" },
	{ "a lone punctuation mark stays bold", "x**。**y", "x**。**y" },
}
for _, case in md_cases do
	local got = board.markdown(case[2])
	check("markdown: " .. case[1], got == case[3], got)
end
check("plain drops bold and code marks", board.plain("**a.** use `x`") == "a. use x")

-- deleting only what stayed a candidate: after sleep every heartbeat is old
do
	-- The machine slept 8 days; at wake the board checks before the backend's next heartbeat.
	local asleep = parse(raw("asleep", { heartbeat_ago = 8 * DAY }))
	local candidates = board.build({ asleep }, prefs(), KEEP7, NOW).remove
	check("a session whose heartbeat is 8 days old qualifies", #candidates == 1)
	local watching: { [string]: number } = {}
	local slept_from = NOW - 8 * DAY
	check("the first check after a sleep deletes nothing", #board.due(watching, candidates, {}, NOW, slept_from) == 0)
	check("nor does one a minute later", #board.due(watching, candidates, {}, NOW + 60, NOW + 58) == 0)
	-- The backend wrote its heartbeat: the session no longer qualifies.
	check("a heartbeat back stops the watch", #board.due(watching, {}, {}, NOW + 62, NOW + 60) == 0 and next(watching) == nil)
	check("a session Tern shows in a pane is never deleted",
		#board.due(watching, candidates, { asleep = true }, NOW + 500, NOW + 498) == 0 and next(watching) == nil)
	-- A real crash: still a candidate after two minutes of checks every 2 s.
	local t = NOW + 1000
	board.due(watching, candidates, {}, t, t - 2)
	local due: { string } = {}
	for step = 1, 61 do
		due = board.due(watching, candidates, {}, t + step * 2, t + step * 2 - 2)
	end
	check("a crash is deleted after two minutes of checks", #due == 1 and due[1] == "asleep")
	board.due(watching, candidates, {}, t + 200, t + 198)
	check("a pause between checks starts the watch over", #board.due(watching, candidates, {}, t + 4000, t + 200) == 0)
end

-- sessions running another build of the extension
do
	board.VERSION = "0.4.0"
	local current = raw("current", {})
	current.backend = { kind = "omp", pid = 1, version = "0.4.0" }
	local older = raw("older", {})
	older.backend = { kind = "omp", pid = 2, version = "0.3.1" }
	local before = raw("before", {}) -- an extension before 0.4.0 writes no version
	local gone = raw("gone", { live = false, ended_ago = 60 })
	check("a session on this build is current", not board.outdated(parse(current), NOW))
	check("a session on another build is outdated", board.outdated(parse(older), NOW) and parse(older).backend_version == "0.3.1")
	check("a session whose extension names no version is outdated", board.outdated(parse(before), NOW))
	check("an exited session needs no restart", not board.outdated(parse(gone), NOW))
	-- An update from main keeps the version: a copy that knows its commit compares commits.
	board.COMMIT = "aaaa111"
	local same = raw("same", {})
	same.backend = { kind = "omp", pid = 3, version = "0.4.0", commit = "aaaa111" }
	local behind = raw("behind", {})
	behind.backend = { kind = "omp", pid = 4, version = "0.4.0", commit = "bbbb222" }
	check("the same commit is current", not board.outdated(parse(same), NOW))
	check("another commit of the same version is outdated", board.outdated(parse(behind), NOW))
	check("a session that names no commit is outdated once the copy knows its own", board.outdated(parse(current), NOW))
	check("build labels", board.build_label("0.4.0", "bbbb2223333") == "v0.4.0 (bbbb222)" and board.build_label(nil, "x") == "build.older")
	board.VERSION = "?"
	board.COMMIT = nil
end

do
	local old = parse(raw("old", { live = false, ended_ago = 20 }))
	local resumed = parse(raw("old", {}))
	local later = parse(raw("old", { live = false, ended_ago = 5 }))
	check("an untrack completion can remove only the same exited session",
		board.same_exit(old, table.clone(old), NOW) and not board.same_exit(old, nil, NOW)
			and not board.same_exit(old, resumed, NOW) and not board.same_exit(old, later, NOW))
end

-- helpers
check("short_path", board.short_path("/home/u/work/a", "/home/u") == "~/work/a" and board.short_path("/tmp", "/home/u") == "/tmp")
check("short_path keeps different home directories distinct", board.short_path("C:\\Users\\me2\\work", "C:\\Users\\me") == "C:\\Users\\me2\\work"
	and board.short_path("/home/u\\other", "/home/u") == "/home/u\\other"
	and board.short_path("C:\\Users\\me\\work", "C:\\Users\\me") == "~\\work")
check("shell_join plain", board.shell_join({ "omp", "--resume", "019a-b_c.d" }) == "omp --resume 019a-b_c.d")
check("shell_join quotes", board.shell_join({ "echo", "it's here" }) == "echo 'it'\\''s here'")

-- the widget
local function widget_key(s: board.Session, file: string, receipt: boolean?): string
	return navigation.key(s, file, 5, receipt == true)
end

local function sessions_in(states: { string }): { board.Session }
	local out = {}
	for i, state in states do
		table.insert(out, parse(raw("f" .. i, {
			file = "/s/t_f" .. i .. ".jsonl",
			activity = if state == "decide" then "idle" else state,
			waiting = if state == "decide" then "Pick A or B" else nil,
			waiting_kind = if state == "decide" then "decide" else nil,
		})))
	end
	return out
end

local function summary_of(states: { string }, machine: string?)
	local settings = { keep_exited = true, idle_after_s = 1800 }
	return board.summary(board.build(sessions_in(states), { archived = {}, seen = {} }, settings, NOW), machine)
end

local w = summary_of({ "waiting", "decide", "decide", "working" }, "devbox")
check("the widget counts need you, decide and working in that order", w.text == table.concat({
	"widget.count(count=1, group=groups.need.legend)",
	"widget.count(count=2, group=groups.decide.legend)",
	"widget.count(count=1, group=groups.working.legend)",
}, " · "), w.text)
check("need you colors the widget over decide", w.tone == "error")
check("its card names the machine first", string.match(w.title, "^[^\n]+") == "widget.machine(name=devbox)", w.title)
w = summary_of({ "decide" })
check("zeros are left out of the widget", w.text == "widget.count(count=1, group=groups.decide.legend)", w.text)
check("decide colors the widget", w.tone == "warn")
w = summary_of({ "idle" })
check("nothing to say leaves the icon alone", w.text == "" and w.tone == nil)
check("its card still lists the zeros and the idle one", string.find(w.title, "widget.line(count=0, group=groups.need.title)", 1, true) ~= nil
	and string.find(w.title, "widget.line(count=1, group=groups.idle.title)", 1, true) ~= nil, w.title)

do
	local action = parse(raw("abc", { waiting = "Review the build\nnot the whole column", waiting_kind = "act", pane = 8, file = "/s/t_abc.jsonl" }))
	local other = parse(raw("def", { waiting = "Hand over", waiting_kind = "act" }))
	local seen = prefs(nil, { abc = action.since })
	local two = board.build({ action, other }, seen, SETTINGS, NOW)
	local w2 = board.summary(two, nil)
	check("two manual steps alone stay visible even after a visit",
		w2.text == "widget.count(count=2, group=groups.act.legend)" and w2.tone == "warn", w2.text)
	local one = board.build({ action, parse(raw("def", {})) }, seen, SETTINGS, NOW)
	check("resolving one handoff leaves the other", board.summary(one, nil).text == "widget.count(count=1, group=groups.act.legend)")
	local list = sessions_in({ "waiting", "waiting", "waiting", "waiting", "waiting", "waiting", "decide" })
	table.insert(list, action)
	table.insert(list, parse(raw("ddd", { waiting = "Hidden", waiting_kind = "act" })))
	local active = board.build(list, prefs({ ddd = true }), SETTINGS, NOW)
	local rows = board.widget_card(active, "devbox", { [8] = "Release › 2 · QA" }, { [8] = "/s/t_abc.jsonl" }, widget_key, NOW)
	local buttons, titles = 0, {} :: { [string]: boolean }
	local target = ""
	for _, row in rows do
		if row.text then titles[row.text] = true end
		if row.actions then
			buttons += 1
			if row.id == "abc" then target = row.actions[1].id end
		end
	end
	check("a busy card reserves a decision and a handoff", buttons == 6 and titles["Pick A or B"] and titles["Review the build"])
	local next_turn = table.clone(action)
	next_turn.turn += 1
	check("a turn change invalidates an old action even with the same timestamp", target ~= widget_key(next_turn, "/s/t_abc.jsonl"))
	check("a different file cannot reuse an action", target ~= widget_key(action, "/copy/t_abc.jsonl"))
	check("show the sidebar location, not hidden sessions", titles["Release › 2 · QA"] and not titles.Hidden)
	local reused = false
	for _, row in board.widget_card(one, nil, { [8] = "Reused" }, { [8] = "/other/t_abc.jsonl" }, widget_key, NOW) do
		if row.text == "Reused" then reused = true end
	end
	check("a reassigned pane does not lend its location to the old session", not reused)

	local running = parse(raw("bbb", { activity = "working", waiting = "Previous approval", waiting_kind = "decide" }))
	local outside = parse(raw("ccc", { activity = "waiting", question = "Choose a build", file = "/s/t_ccc.jsonl" }))
	outside.pane = nil
	local mixed = board.build({ running, outside }, prefs(), SETTINGS, NOW)
	local stale, actionable, question = false, false, false
	for _, row in board.widget_card(mixed, nil, {}, {}, widget_key, NOW) do
		if row.text == "Previous approval" then stale = true end
		if row.text == "ccc" and row.actions then actionable = true end
		if row.text == "Choose a build" then question = true end
	end
	check("a running turn does not ask about a previous decision", not stale)
	check("an external session keeps its question without a dead Go button", question and not actionable)
	outside.pane = 8
	outside.session_file = nil
	check("an in-memory session cannot inherit another file", navigation.file(outside, { [8] = "/s/t_ccc.jsonl" }) == nil)
	local standalone = board.with_agents({}, {
		{ pane = 8, state = "waiting_input", since = NOW, alert = false, message = "Previous private reply" },
	}, { [8] = "ccc" }, NOW, true)
	local waiting = board.build(standalone, prefs(), SETTINGS, NOW)
	local previous, hint, go = false, false, false
	for _, row in board.widget_card(waiting, nil, {}, { [8] = "/s/t_ccc.jsonl" }, widget_key, NOW) do
		if row.text == "Previous private reply" then previous = true end
		if row.text == "session.waiting_for_you" then hint = true end
		if row.id == "ccc" and row.actions then go = true end
	end
	check("a Tern-only agent has a generic prompt, not the last reply", hint and not previous and go)
	local original = widget_key(standalone[1], "/s/t_ccc.jsonl")
	standalone[1].pane = 9
	check("agent previews cannot follow an old file into another pane", original ~= widget_key(standalone[1], "/s/t_ccc.jsonl"))
	local done = table.clone(running)
	done.activity = "done"
	check("a completion in the same second cannot reuse a working action",
		widget_key(done, "/s/t_bbb.jsonl") ~= widget_key(running, "/s/t_bbb.jsonl"))
	local idle = table.clone(done)
	idle.activity = "idle"
	local reply = widget_key(done, "/s/t_bbb.jsonl")
	check("a focus-cleared alert can confirm the same reply but cannot start an old action",
		widget_key(idle, "/s/t_bbb.jsonl", true) == reply and widget_key(idle, "/s/t_bbb.jsonl") ~= reply)
	idle.turn += 1
	check("a different idle turn cannot acknowledge the old reply", widget_key(idle, "/s/t_bbb.jsonl", true) ~= reply)
end

do
	local list = sessions_in({ "waiting", "waiting", "waiting", "waiting", "waiting", "waiting", "waiting", "working", "done", "idle" })
	local crowded = board.build(list, prefs(), SETTINGS, NOW)
	local more: { [string]: string } = {}
	local previews = 0
	local rows = board.widget_card(crowded, "devbox", {}, {}, widget_key, NOW, 8)
	for _, row in rows do
		if row.heading and row.actions then
			local button = row.actions[1]
			if button.id == "open" and row.id then more[row.id] = button.label end
		elseif row.actions then
			previews += 1
		end
	end
	check("partial and fully hidden groups open the board on the same connection", #rows <= 32 and previews == 6
		and more["group-need:8"] == "widget.more(count=1)" and more["group-working:8"] == "widget.more(count=1)"
		and more["group-done:8"] == "widget.more(count=1)" and more["group-idle:8"] == "widget.more(count=1)")
	local plain = board.widget_card(crowded, nil, {}, {}, widget_key, NOW)
	check("a window without overflow actions gets the hidden count, not a dead button",
		plain[1].label == "widget.preview(hidden=1, total=7)" and plain[1].actions == nil)

	local title = "QQ: 调研社区探针与收集器部署方案"
	local work = parse(raw("abc", { activity = "working", title = title, file = "/s/t_abc.jsonl" }))
	local single = board.build({ work }, prefs(), SETTINGS, NOW)
	local preview = board.widget_card(single, nil, {}, {}, widget_key, NOW, 9)
	check("title gets the available width beside age and Go", preview[2].text == title and preview[2].tone == "accent"
		and preview[2].label == "time.ago(age=ago:60)" and preview[2].actions ~= nil and preview[1].actions == nil)
end

if failures > 0 then
	error(failures .. " test(s) failed")
end
print("all passed")
