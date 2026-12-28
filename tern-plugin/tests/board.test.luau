--!strict
-- Tests for board.luau under the plain `luau` CLI: luau tests/board.test.luau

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
					coversTurn = opts.covers or 2,
					updatedAt = iso(10),
					text = opts.waiting or "none",
					attentionKind = opts.waiting_kind,
				},
			} :: { any })
			else {},
		writer = { state = opts.writer_state or "idle", coveredTurn = opts.covered or 2, model = "@smol" },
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
do
	local r = raw("restarted", {})
	r.startedAt = "2026-11-17T07:59:59.987Z"
	r.backend = { pid = 42 }
	local compact = board.parse(r, true) :: board.Session
	check("a compact snapshot keeps the exact backend instance for confirmation",
		compact.started_at == r.startedAt and compact.backend_pid == 42)
end

-- groups from activity
check("waiting needs you", group_of(parse(raw("a", { activity = "waiting" }))) == "need")
check("working", group_of(parse(raw("a", { activity = "working" }))) == "working")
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
do
	local cases: { { [string]: any } } = { { covers = 1 }, { covered = 1 }, { writer_state = "failed" }, { writer_state = "running" } }
	for _, state in cases do
		state.activity = "done"
		state.waiting = "Already answered?"
		local r = raw("a", state)
		local full = parse(r)
		local compact = board.parse(r, true) :: board.Session
		check("a stale writer never supplies a decision", group_of(full) == "done" and group_of(compact) == "done"
			and full.columns[3].text == "Already answered?")
	end
	local r = raw("a", { activity = "done", waiting = "Choose a destination" })
	local compact = board.parse(r, true) :: board.Session
	check("closed and open boards agree without retaining unrelated columns", group_of(compact) == "decide"
		and group_of(parse(r)) == "decide" and #compact.columns == 1)
	check("a state id cannot be a path", board.parse(raw("../elsewhere", {})) == nil)
end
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
	parse(raw("done-old", { activity = "done", since_ago = 900 })),
	parse(raw("done-new", { activity = "done", since_ago = 30 })),
	parse(raw("gone", { live = false })),
	parse(raw("hidden", { activity = "working" })),
	parse(raw("crashed", { tracking = false, heartbeat_ago = 3600 })),
}
local m = board.build(sessions, prefs({ hidden = true }), SETTINGS, NOW)
local function first(model: board.Model, id: string): board.Card
	for _, group in model.groups do
		if group.id == id then return group.cards[1] end
	end
	error("missing group " .. id)
end
check("counts", m.counts.need == 1 and m.counts.working == 1 and m.counts.done == 2 and m.counts.idle == 1
	and m.counts.exited == 1 and m.counts.archived == 1 and m.total == 7)
check("done sorted newest first", first(m, "done").session.id == "done-new")
check("need card carries the question", first(m, "need").attention == "Approve?")
check("a crashed untracked file is marked for cleanup", #m.remove == 1 and m.remove[1] == "crashed")

do
	local running = parse(raw("running", { activity = "working", waiting = "Deploy it", waiting_kind = "act" }))
	local recent = parse(raw("recent", { activity = "done", waiting = "Pick one", waiting_kind = "decide" }))
	local empty = parse(raw("empty", { waiting = "Not a task", waiting_kind = "none" }))
	local p = prefs({ hidden = true })
	local list = { running, recent, empty, parse(raw("hidden", { activity = "waiting" })),
		parse(raw("old", { live = false, waiting = "Approve?" })) }
	local model = board.build(list, p, SETTINGS, NOW)
	local busy = first(model, "working")
	check("a legacy step and a running session both count", busy.tasks[1].status == "act"
		and busy.run == "working" and model.counts.working == 1 and model.counts.action == 2)
	check("legacy none covers the live session without inventing success",
		model.counts.analyzed == 3 and #first(model, "idle").tasks == 0 and recent.tracking_mode == nil)
	check("a decision need not consume the new reply", first(model, "decide").run == "done")
	p.seen.recent = recent.since
	local seen = board.build(list, p, SETTINGS, NOW)
	check("reading clears only the reply", first(seen, "decide").run == "idle" and seen.counts.action == 2)
	local task = busy.tasks[1]
	check("legacy actions retain the Writer goal without inventing a delivery or duplicating the next step as proof",
		task.goal == "Ship running" and #task.delivered == 0 and task.evidence == "")
	p.taskMarks = { running = { [task.id] = board.task_mark(busy, task.id, task.revision, "resolve", NOW) :: board.TaskMark } }
	local resolved = board.build(list, p, SETTINGS, NOW)
	check("resolving a legacy step clears that action alone", resolved.counts.action == 1
		and first(resolved, "working").ask == nil and first(resolved, "working").tasks[1].manual == true)
	local bad = raw("invalidated", { waiting = "Old question?" })
	bad.writer.invalidatedThrough = bad.turn
	check("interruption invalidates old requests even at the same turn", group_of(parse(bad)) == "idle")
end

do
	local r = raw("unfinished", { activity = "done" })
	r.trackingMode = "actions"
	r.tasks = { version = 1, updatedAt = iso(10), items = {
		{ id = "ship", title = "Ship", status = "continue", owner = "agent", next = "Test",
			goal = "Release", delivered = {}, remaining = { "Test" }, evidence = "", updatedAt = iso(10) },
	} }
	local p = prefs()
	local model = board.build({ parse(r) }, p, SETTINGS, NOW)
	check("unfinished work groups the session without consuming its reply or requesting action",
		model.counts["continue"] == 1 and model.counts.done == 0 and model.counts.action == 0
			and first(model, "continue").run == "done" and not first(model, "continue").attention)
	p.seen.unfinished = r.activity.since
	r.trackingMode = "full"
	local seen = board.build({ board.parse(r, true) :: board.Session }, p, SETTINGS, NOW)
	check("reading the reply keeps unfinished work in the compact model",
		seen.counts["continue"] == 1 and first(seen, "continue").run == "idle")
	local groups: { [string]: string } = { idle = "continue", waiting = "need", failed = "failed", working = "working" }
	for state, expected in groups do
		r.activity.state = state
		check("unfinished work during " .. state, group_of(parse(r)) == expected)
	end
	r.activity.state = "idle"
	local review = table.clone(r.tasks.items[1])
	review.id, review.status, review.owner = "review", "review", "me"
	table.insert(r.tasks.items, review)
	check("a pending review takes priority over unfinished work", group_of(parse(r)) == "act")
end

-- Two panes can resume the same session with or without a backend.
do
	local ids: board.OmpOf = { [1] = "shared", [2] = "shared" }
	local waiting: agents.Row = { pane = 1, state = "waiting_input", alert = false, since = NOW - 10, message = "Previous response", error = "Approve?" }
	local busy: agents.Row = { pane = 2, state = "working", alert = false, since = NOW }
	local done: agents.Row = { pane = 1, state = "idle", alert = true, since = NOW - 5 }
	local idle: agents.Row = { pane = 2, state = "idle", alert = false, since = NOW }
	local list = board.with_agents({}, { waiting, busy }, ids, NOW, true)
	local model = board.build(list, prefs(), SETTINGS, NOW)
	check("concurrent resumes count once and keep the outstanding question",
		model.total == 1 and model.counts.need == 1 and list[1].id == "shared"
			and list[1].question == "Approve?" and list[1].pane == nil)
	check("a reversed feed picks the same question", board.with_agents({}, { busy, waiting }, ids, NOW, true)[1].question == "Approve?")
	check("working outranks done; done outranks idle", board.with_agents({}, { done, busy }, ids, NOW, true)[1].activity == "working"
		and board.with_agents({}, { done, idle }, ids, NOW, true)[1].activity == "done")
	check("a partial feed cannot make an ambiguous target unique", board.with_agents({}, { waiting }, ids, NOW, true)[1].pane == nil)
	local backend = parse(raw("shared", { activity = "working", pane = 2 }))
	local merged = board.with_agents({ backend }, { waiting, busy }, ids, NOW, true)
	check("a state file keeps one card, the question and no ambiguous target",
		#merged == 1 and merged[1].kind == "board" and merged[1].question == "Approve?" and merged[1].pane == nil)
	check("inventory alone can rule out a saved target", board.with_agents({ backend }, {}, ids, NOW, true)[1].pane == nil)
	local detached = board.with_agents({ backend }, {}, {}, NOW, true)[1]
	check("a detached backend stays visible without a misleading saved destination",
		detached.live and detached.id == "shared" and not detached.pane and not detached.location and backend.pane == 2)
end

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
check("a deleted session gets no card", kept.counts.exited == 1 and first(kept, "exited").session.id == "recent")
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
		m2.counts.exited == 1 and first(m2, "exited").session.id == "kept" and #m2.remove == 1 and m2.remove[1] == "deleted")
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

-- helpers
check("short_path", board.short_path("/home/u/work/a", "/home/u") == "~/work/a" and board.short_path("/tmp", "/home/u") == "/tmp")
check("shell_join plain", board.shell_join({ "omp", "--resume", "019a-b_c.d" }) == "omp --resume 019a-b_c.d")
check("shell_join quotes", board.shell_join({ "echo", "it's here" }) == "echo 'it'\\''s here'")

if failures > 0 then
	error(failures .. " test(s) failed")
end
print("all passed")
