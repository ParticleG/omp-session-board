--!strict
require("./i18n_stub")
local wake = require("../wake")
local navigation = require("../navigation")
local agents = require("../agents")

local b: navigation.Binding = { id = "abc-de", file = "/sessions/x_abc-de.jsonl", pane = 3, tab = 7, client = 9, window = "", cli = false }
local function scenario(mode: string, expected: boolean, count: number)
	local pane: any = { pane = 3, omp_session_file = b.file, hibernated = true, pid = nil }
	local block: any = { id = 3, live = true, hibernated = true }
	local tab: any = { id = 7, number = 1, blocks = { block } }
	local tree: any = { panes = { pane }, sessions = { { name = "Home", tabs = { tab } } },
		clients = { { kind = "remote", window = "", conn = 9 } } }
	local _, tabs = agents.locations(tree)
	assert(tabs[3] == 7)
	local binding = table.clone(b)
	if mode == "shared board" or mode == "shared split" then
		tree.clients[2] = { kind = "window", window = "", conn = 10 }
		binding.cli = mode == "shared board"
		if not binding.cli then tab.blocks[2] = { id = 8, live = true } end
	elseif mode == "duplicate" then
		tree.panes[2] = { pane = 8, omp_session_file = b.file }
	elseif mode == "foreign" then
		pane.omp_session_file = "/other/x_abc-de.jsonl"
	elseif mode == "awake" then
		pane.hibernated, block.hibernated = false, false
	end
	local ms, calls, completions = 0, 0, 0
	local valid = true
	local nextCheck: (() -> ())? = nil
	wake.start(binding, {
		now = function() return ms end,
		current = function() return valid end,
		delay = function(n, check)
			ms += n
			nextCheck = check
		end,
		run = function(args, reply)
			if args[1] == "inspect" then reply(tree); return end
			assert(args[1] == "wake" and args[2] == "3", "never resume in a new tab")
			calls += 1
			reply(if mode == "refused" then nil else { block = 3 })
		end,
	}, function(ok, shared)
		completions += 1
		assert(ok == expected, mode)
		if ok then assert(not pane.hibernated and ms >= 6000, "acceptance is not readiness") end
		if mode == "shared board" or mode == "shared split" then assert(shared) end
	end)
	while nextCheck do
		assert(completions == 0 and ms < 43000, mode)
		local fn = nextCheck
		nextCheck = nil
		if ms >= 6000 and mode ~= "timeout" then
			pane.hibernated, block.hibernated = false, false
			if mode == "moved" then tab.id = 6
			elseif mode == "replaced" then pane.omp_session_file = "/other/x_abc-de.jsonl"
			elseif mode == "reconnected" then tree.clients[1].conn = 12
			elseif mode == "cancelled" then valid = false
			elseif mode == "different pane" then pane.pane, block.id = 4, 4
			elseif mode == "mixed" then block.hibernated = true
			elseif mode == "shell" then pane.pid, pane.working = 5889, false end
		end
		fn()
	end
	assert(completions == 1 and calls == count, mode)
end
for _, mode in { "shared board", "shared split", "foreign", "duplicate", "awake" } do scenario(mode, false, 0) end
for _, mode in { "refused", "timeout", "cancelled", "different pane", "moved", "reconnected", "replaced", "mixed" } do scenario(mode, false, 1) end
scenario("remote", true, 1)
scenario("shell", true, 1)
print("wake: passed")
