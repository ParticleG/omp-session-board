--!strict
-- The board canvas: the model from `board.luau` as tern.ui nodes.

local board = require("./board")

local ui = tern.ui

local view = {}

local STATUS_TONE: { [string]: string } = {
	fresh = "success",
	stale = "warning",
	failed = "error",
	pending = "muted",
}

local CARD_STATE: { [string]: { text: string, tone: string } } = {
	live = { text = "live", tone = "success" },
	exited = { text = "exited", tone = "muted" },
	off = { text = "tracking off", tone = "muted" },
}

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

local function first_line(text: string, max: number): string
	local line = string.match(text, "^[^\n]*") or text
	if #line > max then
		return string.sub(line, 1, max) .. "…"
	end
	return if line ~= text then line .. " …" else line
end

local function buttons(c: board.Card): { Node }
	local out: { Node } = {}
	if c.can_focus then
		table.insert(out, ui.button("Go", { icon = "arrow-right", size = "sm", variant = "quiet", key = "go", actions = { click = "focus=" .. c.id } }))
	end
	if c.can_resume then
		table.insert(out, ui.button("Resume", { icon = "play", size = "sm", variant = "primary", key = "resume", actions = { click = "resume=" .. c.id } }))
	end
	if c.archived then
		table.insert(out, ui.button("Show", { icon = "eye", size = "sm", key = "show", actions = { click = "show=" .. c.id } }))
		table.insert(out, ui.button("Delete", { icon = "trash", size = "sm", variant = "danger", key = "delete", actions = { click = "delete=" .. c.id } }))
	else
		table.insert(out, ui.button("Hide", { icon = "eye-off", size = "sm", variant = "quiet", key = "hide", actions = { click = "hide=" .. c.id } }))
	end
	return out
end

local function columns(c: board.Card): Node
	local items = {}
	for _, col in c.columns do
		local meta = col.status
		if col.age then
			meta ..= " · " .. col.age
		end
		table.insert(items, {
			{ ui.span(col.label, "strong") },
			{ ui.span(col.text), ui.span("  " .. meta, if col.status == "fresh" then "muted" else (STATUS_TONE[col.status] or "muted")) },
		})
	end
	return with(ui.kv(items), { key = "cols" })
end

local function decided(c: board.Card): Node?
	if #c.decided == 0 then
		return nil
	end
	local items = {}
	for i = #c.decided, 1, -1 do
		local d = c.decided[i]
		table.insert(items, { label = first_line(d.text, 160), detail = string.sub(d.at, 1, 16), icon = "chat" })
	end
	local head = "Decided (your words)"
	if c.decided_more > 0 then
		head ..= " · +" .. c.decided_more .. " earlier"
	end
	return with(ui.section(head, { ui.list(items) }), { key = "decided", collapsible = true })
end

local function done(c: board.Card): Node?
	local items: { any } = {}
	for _, cm in c.commits do
		table.insert(items, { label = cm.subject, detail = string.sub(cm.sha, 1, 8), icon = "git-commit" })
	end
	for _, f in c.files do
		table.insert(items, { label = f.path, value = f.status, icon = "file" })
	end
	if #items == 0 and c.done_error == nil then
		return nil
	end
	local head = "Done"
	if c.done_error then
		head ..= " · " .. c.done_error
	elseif c.done_more > 0 then
		head ..= " · +" .. c.done_more .. " more"
	end
	return with(ui.section(head, if #items > 0 then { ui.list(items) } else {}), { key = "done", collapsible = true })
end

local function session_card(c: board.Card): Node
	local state = CARD_STATE[c.status]
	local children: { Node } = {
		with(ui.row(buttons(c)), { key = "actions" }),
		columns(c),
	}
	local d = decided(c)
	if d then
		table.insert(children, d)
	end
	local dn = done(c)
	if dn then
		table.insert(children, dn)
	end
	if c.writer_error and c.writer == "failed" then
		table.insert(children, with(ui.text({ ui.span("Writer failed: " .. first_line(c.writer_error, 200), "error") }), { key = "werr" }))
	end
	local head = { ui.span(c.title, "strong") }
	local meta = state.text .. " · turn " .. c.turn
	if c.needs_you then
		meta = "needs you · " .. meta
	end
	return with(ui.card(head, children, { meta = meta, icon = if c.needs_you then "bell" else "terminal" }), {
		key = "s-" .. c.id,
		tone = if c.needs_you then "warning" else state.tone,
		collapsible = true,
	})
end

function view.main(model: board.Model): Node
	local children: { Node } = {}
	if #model.active == 0 then
		table.insert(children, with(ui.text({
			ui.span("No tracked sessions. ", "muted"),
			ui.span("Run /board in an omp session to track it.", "muted"),
		}), { key = "empty" }))
	end
	for _, c in model.active do
		table.insert(children, session_card(c))
	end
	if model.hidden_exited > 0 then
		table.insert(children, with(ui.text({ ui.span(model.hidden_exited .. " exited sessions hidden (Session Board: keep exited sessions)", "muted") }), { key = "hidden" }))
	end
	if #model.archived > 0 then
		local archived: { Node } = {}
		for _, c in model.archived do
			table.insert(archived, session_card(c))
		end
		table.insert(children, with(ui.section("Archived · " .. #model.archived, archived), {
			key = "archive",
			collapsible = true,
			collapsed = true,
		}))
	end
	return with(ui.col(children), { role = "session-board" })
end

function view.title(model: board.Model): string
	if model.counts.needs_you > 0 then
		return string.format("Session Board · %d need you", model.counts.needs_you)
	end
	return string.format("Session Board · %d live", model.counts.live)
end

return view
