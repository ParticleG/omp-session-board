--!strict
-- Session Board, window half: a palette command and key that open the board
-- block, and a status line count of sessions waiting on you. The board
-- itself is the host half's block (host.luau), so it works in every window,
-- including remote clients that do not have this plugin installed; there it
-- opens from the palette's block list.

local KIND = tern.plugin.id .. ".board"
local OPEN = "plugin." .. tern.plugin.id .. ".open"

local need = 0

local function open(cx: WindowCx)
	for _, p in cx.session:panes() do
		if (p :: any).block == KIND or (p :: any).kind == KIND then
			cx.layout:focus(p.pane)
			return
		end
	end
	if cx:new_block(KIND, nil, "beside", { focus = false, dir = "right", ratio = 0.4 }) == nil then
		cx:toast("error", "Session Board did not open", "The plugin's board block is not ready on this host.")
	end
end

tern.command({ id = "open", title = "Session Board", icon = "layout", keys = { "ctrl+alt+shift+b" }, run = open })

-- The board block writes what it shows; the count comes from there.
local function poll()
	tern.timer(3000, poll)
	local ok, raw = pcall(function()
		return tern.json.decode(tern.fs.read(tern.plugin.data .. "/rendered.json", 4 * 1024 * 1024))
	end)
	local n = 0
	if ok and type(raw) == "table" and type(raw.groups) == "table" and type(raw.groups.need) == "table" then
		n = #raw.groups.need
	end
	if n ~= need then
		need = n
		tern.chrome.refresh()
	end
end
tern.timer(500, poll)

tern.chrome.status(function(_pane: StatusPaneInfo): { StatusSegment }?
	if need == 0 then
		return nil
	end
	return { { text = need .. " need you", icon = "bell", tone = "warning", command = OPEN } }
end)
