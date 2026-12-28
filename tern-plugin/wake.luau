--!strict
-- Tern acknowledges a wake before replacing the frozen surface. Only the
-- owning daemon can distinguish that acknowledgement from a usable pane.
local navigation = require("./navigation")
local wake = {}

export type Driver = {
	now: () -> number,
	delay: (number, () -> ()) -> (),
	run: ({ string }, (any) -> ()) -> (),
	current: () -> boolean,
}

function wake.start(b: navigation.Binding, driver: Driver, finish: (boolean, boolean) -> ())
	local deadline = driver.now() + 40000
	local requested = false
	local interval = 150
	local function current(): boolean
		return driver.now() < deadline and driver.current()
	end
	local function check()
		if not current() then finish(false, false); return end
		driver.run({ "inspect", "--json" }, function(tree)
			local pane, shared, _, sleeping = navigation.target(tree, b.id, b.file, b.client, b.window, b.cli, b)
			if not pane or not current() then finish(false, shared); return end
			if not sleeping then
				-- Another client waking it before our first check isn't our action.
				finish(requested, shared)
			elseif requested then
				driver.delay(interval, check)
				interval = math.min(1500, interval * 2)
			else
				requested = true
				driver.run({ "wake", tostring(pane), "--json" }, function(reply)
					if type(reply) ~= "table" or reply.block ~= pane or not current() then
						finish(false, false)
					else
						driver.delay(interval, check)
					end
				end)
			end
		end)
	end
	check()
end

return wake
