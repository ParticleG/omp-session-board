--!strict
-- Tests for i18n.luau's time helpers under the plain `luau` CLI: luau tests/i18n.test.luau

local i18n = require("./i18n_stub")

local failures = 0
local function check(name: string, cond: boolean)
	if cond then
		print("ok   " .. name)
	else
		failures += 1
		print("FAIL " .. name)
	end
end

local NOW = 1000000
check("a duration under 5 s is now", i18n.age(4, NOW) == "time.now")
check("a duration under a minute counts whole seconds", i18n.age(5, NOW) == "time.seconds(count=5)"
	and i18n.age(59.9, NOW) == "time.seconds(count=59)")
check("a minute and longer is Tern's compact age", i18n.age(60, NOW) == "ago:60" and i18n.age(7200, NOW) == "ago:7200")
check("under a minute ago is just now", i18n.ago(NOW - 59, NOW) == "time.just_now")
check("a minute ago and older reads as an age ago", i18n.ago(NOW - 60, NOW) == "time.ago(age=ago:60)")

if failures > 0 then
	error(failures .. " test(s) failed")
end
print("all passed")
