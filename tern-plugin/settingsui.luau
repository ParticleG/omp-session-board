--!strict
-- One copy per pane UI instance. Keep native editors mounted while the
-- service refreshes; even reassigning an unchanged value can end composition.
local model: any = nil
local mode, page, query = "", "", ""
local requested: string? = nil
local drafts: { [string]: string } = {}
local submitted: { [string]: { value: string?, revision: number } } = {}
local rows: { [string]: any } = {}
local nodes: { [string]: any } = {}
local firstControl: string? = nil
local menu: any = nil
local confirming: { key: string, title: string }? = nil
local navIcons: { [string]: string } = {
	general = "sliders", tracking = "bell", writer = "sparkle", shortcuts = "terminal",
	preset = "kanban", order = "grid", updates = "download", about = "help",
}

local function options(c: any): { any }
	return if type(c.options) == "string" then model.catalogs[c.options] else c.options
end

local function selected(c: any): any
	if c.first and c.first.value == c.value then
		return c.first
	end
	for _, option in options(c) do
		if option.value == c.value then
			return option
		end
	end
	return nil
end

-- Tern menus have 64 slots. Use short ids, never a model selector or a
-- command as an id. Keep the original choices if an update arrives mid-menu.
local function openMenu(ui: PaneUI, key: string, offset: number)
	local list = menu.list
	local items: { any } = {}
	local picked: string? = nil
	if offset > 0 then
		table.insert(items, { id = "prev", label = model.words.previous })
	end
	for i = offset + 1, math.min(#list, offset + 62) do
		local option = list[i]
		local detail = option.detail
		local label = option.label
		if detail and detail ~= "" then
			label ..= " · " .. string.gsub(detail, "%s+", " ")
		end
		if #label > 128 then
			local at = utf8.offset(label, 0, 126) :: number
			label = string.sub(label, 1, at - 1) .. "…"
		end
		table.insert(items, { id = tostring(i), label = label })
		if option.value == menu.value then
			picked = tostring(i)
		end
	end
	if offset + 62 < #list then
		table.insert(items, { id = "next", label = model.words.next })
	end
	menu.offset = offset
	ui.menu(key, items, { select = picked })
end

local function focus(ui: PaneUI, key: string)
	ui.focus(key)
	ui.scroll_into_view(key, "nearest")
end

local function invalid(id: string, draft: string): string?
	local c = rows[id].control
	if c.k == "number" then
		local n = tonumber(draft)
		if not n or n % 1 ~= 0 or n < c.min or n > c.max then
			return model.words.range .. " " .. c.min .. "–" .. c.max
		end
	elseif id == "modelCustom" or string.match(id, "^presetName:") or string.match(id, ":label$") then
		if not string.find(draft, "%S") then
			return model.words.required
		end
	end
	return nil
end

local function value(ui: PaneUI, key: string, text: string)
	if nodes[key].value ~= text then
		-- Native edits don't change the VM's last field assignment. Reconcile
		-- the edited value first, or a reset to the same default is elided.
		if nodes[key].value then ui.field(key, nodes[key].value) end
		ui.field(key, text)
		nodes[key].value = text
	end
end

local function attr(ui: PaneUI, key: string, name: string, text: string?)
	local n = nodes[key]
	if n[name] ~= text then
		if text then
			ui.attr(key, name, text)
		else
			ui.unset(key, name)
		end
		n[name] = text
	end
end

-- A draft is unsent input. Cancel returns to the last submitted value,
-- not to a potentially older host snapshot.
local function committed(id: string): string
	local pending = submitted[id]
	return (pending and pending.value) or tostring(rows[id].control.value)
end

local function editState(ui: PaneUI, id: string)
	local draft = drafts[id]
	local problem = if draft then invalid(id, draft) else nil
	local show = draft ~= nil
	local actions = "pref-edit-" .. id
	if nodes[actions].show ~= show then
		ui.classes(actions, if show then "pref-edit" else "pref-hidden")
		nodes[actions].show = show
	end
	local errorKey = "pref-error-" .. id
	if nodes[errorKey].problem ~= problem then
		ui.text(errorKey, problem or "")
		nodes[errorKey].problem = problem
	end
	attr(ui, "pref-input-" .. id, "aria-invalid", if problem then "true" else nil)
	attr(ui, "pref-apply-" .. id, "disabled", if problem then "disabled" else nil)
	local c = rows[id].control
	if c.k == "number" then
		local n = tonumber(draft or committed(id)) or c.value
		attr(ui, "pref-less-" .. id, "disabled", if n <= c.min then "disabled" else nil)
		attr(ui, "pref-more-" .. id, "disabled", if n >= c.max then "disabled" else nil)
	end
end

local function matches(search: string, heading: string, section: any, row: any): boolean
	local copy = heading .. " " .. (section.hint or "") .. " " .. row.label .. " " .. (row.hint or "")
	if string.find(string.lower(copy), search, 1, true) then return true end
	if row.control.style == "radio" then
		for _, option in options(row.control) do
			if string.find(string.lower(option.label .. " " .. option.detail .. " " .. option.cost), search, 1, true) then return true end
		end
	end
	return false
end

local function paint(ui: PaneUI)
	local w = model.words
	local search = string.lower(query)
	local searching = search ~= ""
	local order: { string } = {}
	firstControl = nil
	table.clear(rows)

	-- The same keys identify a row in a page and in cross-page results. Only
	-- insert siblings when their order actually changes (add/move/filter).
	local function el(key: string, parent: string, tag: string, class: string?, text: string?): boolean
		local n = nodes[key]
		local fresh = not n
		if fresh then
			ui.el(key, parent, tag)
			n = { parent = parent }
			nodes[key] = n
		end
		n.live = true
		table.insert(order, key)
		if class and class ~= n.class then
			ui.classes(key, class)
			n.class = class
		end
		if text and text ~= n.text then
			ui.text(key, text)
			n.text = text
		end
		return fresh
	end

	local function icon(parent: string, name: string)
		local key = "pref-icon-" .. parent
		el(key, parent, "span", "pref-icon", nil)
		if nodes[key].icon ~= name then
			ui.icon(key, name)
			nodes[key].icon = name
		end
	end

	local function button(key: string, parent: string, label: string?, class: string, name: string?): boolean
		local fresh = el(key, parent, "button", class, label)
		if fresh then
			ui.bind(key, "click")
		end
		attr(ui, key, "aria-label", name)
		return fresh
	end

	local function editor(row: any, parent: string)
		local id, c = row.id, row.control
		local input = "pref-input-" .. id
		local num = c.k == "number"
		local multiline = string.match(id, ":prompt$") or string.match(id, ":command$")
		local group = "pref-values-" .. id
		el(group, parent, "div", if num then "pref-values" else "pref-entry", nil)
		if num then
			button("pref-less-" .. id, group, "−", "pref-step", w.decrease .. " · " .. row.label)
		end
		local class = if num then "pref-number" elseif c.mono then "pref-text pref-code" else "pref-text"
		if el(input, group, if multiline then "textarea" else "input", class, nil) then
			ui.bind(input, "input")
			ui.shortcut(input, "escape", "cancel")
			if multiline then
				ui.shortcut(input, "cmd+enter", "apply")
				ui.shortcut(input, "ctrl+enter", "apply")
			else
				ui.shortcut(input, "enter", "apply")
			end
		end
		attr(ui, input, "aria-label", row.label)
		attr(ui, input, "placeholder", c.placeholder)
		value(ui, input, drafts[id] or committed(id))
		if num then
			button("pref-more-" .. id, group, "+", "pref-step", w.increase .. " · " .. row.label)
			el("pref-unit-" .. id, group, "span", "pref-unit", c.unit)
		end
		local actions = "pref-edit-" .. id
		el(actions, parent, "div", nil, nil)
		el("pref-error-" .. id, actions, "span", "pref-error", nil)
		attr(ui, "pref-error-" .. id, "role", "status")
		button("pref-cancel-" .. id, actions, w.cancel, "pref-quiet", w.cancel .. " · " .. row.label)
		button("pref-apply-" .. id, actions, w.apply, "pref-apply", w.apply .. " · " .. row.label)
		editState(ui, id)
		firstControl = firstControl or input
	end

	local function radios(row: any, parent: string)
		local group = "pref-options-" .. row.id
		el(group, parent, "div", "pref-options", nil)
		attr(ui, group, "role", "radiogroup")
		attr(ui, group, "aria-label", row.label)
		for i, option in options(row.control) do
			local key = "pref-pick-" .. i .. "-" .. row.id
			local active = option.value == row.control.value
			if button(key, group, nil, "pref-option", nil) then
				ui.shortcut(key, "up", "prev")
				ui.shortcut(key, "left", "prev")
				ui.shortcut(key, "down", "next")
				ui.shortcut(key, "right", "next")
			end
			attr(ui, key, "role", "radio")
			attr(ui, key, "aria-checked", tostring(active))
			local copy = key .. "-copy"
			el(copy, key, "div", "pref-option-copy", nil)
			el(key .. "-label", copy, "span", "pref-label", option.label)
			el(key .. "-detail", copy, "span", "pref-hint", option.detail)
			el(key .. "-cost", key, "span", "pref-cost", option.cost)
			if active then firstControl = firstControl or key end
		end
	end

	local function drawRow(row: any, section: string)
		local id, c = row.id, row.control
		rows[id] = row
		local key, desc, controls = "pref-" .. id, "pref-desc-" .. id, "pref-controls-" .. id
		local class = if c.style == "radio" then "pref-modes" elseif c.k == "keys" and #c.keys == 0 then "pref-row pref-info" else "pref-row"
		el(key, section, "div", class, nil)
		el(desc, key, "div", "pref-copy", nil)
		el("pref-label-" .. id, desc, "div", "pref-label", row.label)
		if row.hint then
			el("pref-hint-" .. id, desc, "div", "pref-hint", row.hint)
		end
		if row.changed then
			local reset = w.reset .. " " .. row.defaultLabel
			button("pref-reset-" .. id, desc, reset, "pref-reset", row.label .. " · " .. reset)
		end
		if c.style == "radio" then
			radios(row, key)
			return
		elseif c.k == "keys" and #c.keys == 0 then
			return
		end
		el(controls, key, "div", "pref-controls", nil)
		local action = "pref-action-" .. id
		if c.k == "text" or c.k == "number" then
			editor(row, controls)
		elseif c.k == "keys" then
			for i, caps in c.keys do
				el("pref-key-" .. i .. "-" .. id, controls, "span", "pref-keycap", caps)
			end
		elseif c.k == "choice" and c.style == "segmented" then
			local seg = "pref-seg-" .. id
			el(seg, controls, "div", "pref-segment", nil)
			attr(ui, seg, "role", "group")
			attr(ui, seg, "aria-label", row.label)
			for i, option in options(c) do
				local part = "pref-pick-" .. i .. "-" .. id
				local active = c.value == option.value
				button(part, seg, option.label, if active then "pref-part pref-current" else "pref-part", nil)
				attr(ui, part, "aria-pressed", tostring(active))
				attr(ui, part, "title", option.detail)
				if active then
					firstControl = firstControl or part
				end
			end
		elseif c.k == "choice" then
			local choice = selected(c)
			local empty = not c.first and #options(c) == 0
			local label = if choice then choice.label elseif empty then w.noOptions elseif c.value ~= "" then c.value else w.choose
			if id == "analysisModel" then
				if choice and choice.detail and choice.detail ~= "" then label ..= " · " .. choice.detail end
				button(action, controls, nil, "pref-choice", row.label .. " · " .. label)
				icon(action, "sparkle")
				el("pref-analysis-model", action, "span", "pref-model", label)
			else
				button(action, controls, label, "pref-choice", row.label .. " · " .. label)
			end
			attr(ui, action, "aria-haspopup", "menu")
			attr(ui, action, "disabled", if empty then "disabled" else nil)
			if id ~= "analysisModel" and choice and choice.detail then
				el("pref-detail-" .. id, controls, "div", "pref-hint", choice.detail)
			end
			if not empty then
				firstControl = firstControl or action
			end
		elseif c.k == "switch" then
			button(action, controls, if c.on then w.on else w.off, "pref-switch", row.label)
			attr(ui, action, "role", "switch")
			attr(ui, action, "aria-checked", tostring(c.on))
			attr(ui, action, "disabled", if c.disabled then "disabled" else nil)
			if not c.disabled then firstControl = firstControl or action end
		elseif c.k == "move" then
			local group = "pref-moves-" .. id
			el(group, controls, "div", "pref-values", nil)
			local up, down = "pref-up-" .. id, "pref-down-" .. id
			button(up, group, w.moveUp, "pref-action", w.moveUp .. " · " .. row.label)
			button(down, group, w.moveDown, "pref-action", w.moveDown .. " · " .. row.label)
			attr(ui, up, "disabled", if c.value == 1 then "disabled" else nil)
			attr(ui, down, "disabled", if c.value == c.max then "disabled" else nil)
			if c.max > 1 then firstControl = firstControl or (if c.value == 1 then down else up) end
		elseif c.k == "action" then
			button(action, controls, c.label, if c.confirm then "pref-danger" else "pref-action", row.label .. " · " .. c.label)
			firstControl = firstControl or action
		end
	end

	local root = "pref-root"
	if el(root, "", "div", if mode == "window" then "pref-window" else "pref-page", nil) then
		ui.shortcut(root, "escape", "back")
		ui.shortcut(root, "cmd+f", "search")
		ui.shortcut(root, "ctrl+f", "search")
		ui.bind(root, "dismiss")
	end
	attr(ui, root, "role", if mode == "window" then "dialog" else "region")
	attr(ui, root, "aria-label", w.title)
	el("pref-frame", root, "div", "pref-frame", nil)
	el("pref-header", "pref-frame", "div", "pref-header", nil)
	el("pref-title", "pref-header", "div", "pref-title", nil)
	icon("pref-title", "kanban")
	el("pref-brand", "pref-title", "span", "pref-brand", "Session Board")
	el("pref-slash", "pref-title", "span", "pref-slash", "/")
	el("pref-settings", "pref-title", "span", nil, w.settings)
	if model.source and model.source ~= "" then
		el("pref-source", "pref-header", "div", "pref-source", nil)
		icon("pref-source", "monitor")
		el("pref-host", "pref-source", "span", "pref-cut", model.source)
		attr(ui, "pref-source", "title", model.source)
	end
	el("pref-find", "pref-header", "div", "pref-find", nil)
	icon("pref-find", "search")
	if el("pref-search", "pref-find", "input", "pref-search", nil) then
		ui.bind("pref-search", "input")
		ui.shortcut("pref-search", "enter", "result")
		ui.shortcut("pref-search", "down", "result")
	end
	attr(ui, "pref-search", "aria-label", w.search)
	attr(ui, "pref-search", "placeholder", w.search)
	value(ui, "pref-search", query)
	if searching then
		button("pref-clear", "pref-find", w.clear, "pref-quiet", nil)
	else
		el("pref-find-hint", "pref-find", "span", "pref-find-hint", "⌘ / Ctrl F")
	end
	button("pref-close", "pref-header", nil, "pref-quiet pref-close", w.close)
	el("pref-close-label", "pref-close", "span", nil, w.close)
	el("pref-close-key", "pref-close", "span", "pref-keycap", "Esc")
	el("pref-body", "pref-frame", "div", "pref-body", nil)
	el("pref-page", "pref-body", "div", "pref-nav", nil)
	attr(ui, "pref-page", "role", "navigation")
	attr(ui, "pref-page", "aria-label", w.pages)
	local active: any = nil
	local group = ""
	for _, item in model.pages do
		local key = "pref-nav-" .. item.id
		if group ~= item.group then
			group = item.group
			el("pref-group-" .. item.id, "pref-page", "div", "pref-group", group)
		end
		local current = page == item.id
		if current then
			active = item
		end
		if button(key, "pref-page", nil, if current and not searching then "pref-link pref-current" else "pref-link", item.label) then
			ui.shortcut(key, "up", "prev")
			ui.shortcut(key, "down", "next")
			ui.shortcut(key, "left", "prev")
			ui.shortcut(key, "right", "next")
		end
		attr(ui, key, "aria-current", if current and not searching then "page" else nil)
		icon(key, item.icon or navIcons[item.id])
		el("pref-name-" .. item.id, key, "span", "pref-cut", item.label)
		attr(ui, key, "title", item.label)
	end
	if model.total and model.analyzed then
		local footer = "pref-coverage"
		el(footer, "pref-page", "div", "pref-coverage", nil)
		if model.source and model.source ~= "" then
			el("pref-machine", footer, "div", "pref-source", nil)
			icon("pref-machine", "monitor")
			el("pref-machine-label", "pref-machine", "span", "pref-cut", model.source)
		end
		el("pref-count", footer, "div", nil, w.analyzed .. " " .. model.analyzed .. " / " .. model.total)
		local meter = "pref-meter"
		el(meter, footer, "span", "pref-meter", nil)
		local fill = if model.total > 0 then math.round(160 * model.analyzed / model.total) else 0
		if nodes[meter].fill ~= fill then
			local bars: { { any } } = {}
			if fill > 0 then
				local bar: { [any]: any } = { "rect" :: any, 0, 0, fill, 4 }
				bar.fill, bar.radius = "--t2", 2
				table.insert(bars, bar)
			end
			ui.canvas(meter, bars)
			nodes[meter].fill = fill
		end
	end
	local body = "pref-content"
	el(body, "pref-body", "div", "pref-content", nil)
	el("pref-heading-row", body, "div", "pref-heading-row", nil)
	el("pref-heading", "pref-heading-row", "div", "pref-heading", if searching then w.results else active.label)
	if model.saveState == "failed" or (model.saveState and not searching and page == "tracking") then
		local status = "pref-save"
		el(status, "pref-heading-row", "div", if model.saveState == "failed" then "pref-save pref-error" else "pref-save", nil)
		attr(ui, status, "role", "status")
		if model.saveState == "saved" then icon(status, "check") end
		el("pref-receipt", status, "span", nil, w[model.saveState])
	end
	attr(ui, "pref-heading", "role", "heading")
	attr(ui, "pref-heading", "aria-level", "1")
	if not searching then
		el("pref-lead", body, "div", "pref-lead", active.lead)
	end
	for _, item in model.pages do
		if not searching and item ~= active then
			continue
		end
		for _, section in item.sections do
			local shown = false
			local heading = section.title or ""
			if searching then
				heading = if heading == "" or heading == item.label then item.label else item.label .. " · " .. heading
			end
			local key = "pref-section-" .. section.id
			for _, row in section.rows do
				if searching and not matches(search, heading, section, row) then
					continue
				end
				if not shown then
					local class = if item.id == "tracking" then "pref-section pref-tracking" else "pref-section"
					if section.id == "reminders" then class ..= " pref-reminders" end
					el(key, body, "div", class, nil)
					if heading ~= "" and (searching or heading ~= active.label) then
						el("pref-head-" .. section.id, key, "div", "pref-subtitle", heading)
					end
					if section.hint then
						el("pref-note-" .. section.id, key, "div", "pref-lead", section.hint)
					end
					shown = true
				end
				drawRow(row, key)
			end
			if shown and section.example and not searching then
				local example = section.example
				el("pref-example", key, "div", "pref-example", nil)
				el("pref-example-label", "pref-example", "span", "pref-hint", example.label)
				el("pref-sample", "pref-example", "div", "pref-sample", nil)
				icon("pref-sample", "kanban")
				el("pref-sample-title", "pref-sample", "span", "pref-label", example.title)
				el("pref-sample-status", "pref-sample", "span", "pref-sample-status", example.status)
				el("pref-sample-text", "pref-sample", "span", nil, example.text)
			end
		end
	end
	if not next(rows) then
		el("pref-empty", body, "div", "pref-lead", w.empty)
		attr(ui, "pref-empty", "role", "status")
	end

	-- Removing a parent also retires its descendants. Only reposition nodes
	-- with a different next sibling, not the editor on every keystroke.
	for key, node in nodes do
		if not node.live and nodes[node.parent] and nodes[node.parent].live then
			ui.remove(key)
		end
	end
	for key, node in nodes do
		if not node.live then
			if confirming and confirming.key == key then
				confirming = nil
			end
			if menu and menu.key == key then
				menu = nil
			end
			nodes[key] = nil
		end
	end
	local following: { [string]: string } = {}
	for i = #order, 1, -1 do
		local key = order[i]
		local n = nodes[key]
		local after = following[n.parent]
		local parent = nodes[n.parent]
		if parent and parent.painted and n.after ~= after then
			ui.insert(key, n.parent, after)
		end
		following[n.parent] = key
		n.live, n.painted, n.after = false, true, after
	end
end

local function retireDetached<T>(edits: { [string]: T }, live: { [string]: boolean })
	for id in edits do
		local owner = string.match(id, "^%a+:(%d+)")
		if owner and not live[owner] then
			edits[id] = nil
		end
	end
end

local function update(ui: PaneUI, data: any, presentation: string)
	local opening = model == nil or mode ~= presentation
	if model and (not data or opening) then
		if mode == "window" then
			ui.layer("pref-root", "hidden")
		end
		ui.remove("pref-root")
		table.clear(nodes)
		table.clear(rows)
		menu, confirming = nil, nil
	end
	if not data then
		model, requested = nil, nil
		mode, query, page = "", "", ""
		table.clear(drafts)
		table.clear(submitted)
		return
	end
	model, mode = data, presentation
	-- A filtered-out editor, an inactive preset and a hidden method still
	-- have live owners. Only a removed owner loses its local edits.
	if data.live then
		retireDetached(drafts, data.live)
		retireDetached(submitted, data.live)
	end
	local valid = false
	for _, item in data.pages do
		if item.id == page then
			valid = true
		end
		if next(submitted) then
			for _, section in item.sections do
				for _, row in section.rows do
					local pending = submitted[row.id]
					if pending and (row.revision or 0) >= pending.revision then
						submitted[row.id] = nil
					end
				end
			end
		end
	end
	if requested == data.page or not valid then
		requested = nil
	end
	local changed = not requested and page ~= data.page
	if changed then
		page, query = data.page, ""
	end
	paint(ui)
	if opening and mode == "window" then
		ui.layer("pref-root", "modal", { trap = "modal", focus = "pref-search" })
	elseif opening then
		ui.focus("pref-search")
	end
	if opening or changed then
		ui.scroll("pref-content", 0, 0)
		ui.scroll_into_view("pref-nav-" .. page, "nearest")
	end
end

local function commit(ui: PaneUI, id: string, text: string)
	ui.send("pref-" .. id, "apply", text)
end

local function edit(ui: PaneUI, id: string, apply: boolean)
	local draft = drafts[id]
	if not draft then
		return
	end
	local key = "pref-input-" .. id
	if apply then
		if invalid(id, draft) then
			focus(ui, key)
			return
		end
		local text = string.gsub(draft, "^%s+", "")
		text = string.gsub(text, "%s+$", "")
		if rows[id].control.k == "number" then
			local n = tonumber(text) :: number
			text = tostring(if id == "historyK" and n > 0 then math.max(8, n) else n)
		end
		if text ~= committed(id) then
			-- Receipts are cumulative: the latest value covers all earlier
			-- submissions, even if the host coalesces intermediate models.
			local pending = submitted[id]
			local revision = if pending then pending.revision else rows[id].revision or 0
			submitted[id] = { value = text, revision = revision + 1 }
			commit(ui, id, text)
		end
	end
	drafts[id] = nil
	value(ui, key, committed(id))
	editState(ui, id)
	focus(ui, key)
end

-- Choosing a template or selector explicitly replaces that editor's value,
-- unlike a background refresh of the same row.
local function discardDraft(ui: PaneUI, id: string)
	local target = if id == "analysisModel" then "modelCustom" elseif id == "model" or id == "fallback" then id .. "Custom" else (string.gsub(id, "Template$", ""))
	local pending = submitted[target]
	if drafts[target] or pending then
		drafts[target] = nil
		if pending then
			pending.value = nil
		end
		local key = "pref-input-" .. target
		if nodes[key] then
			value(ui, key, tostring(rows[target].control.value))
			editState(ui, target)
		end
	end
end

local function activate(ui: PaneUI, key: string, row: any)
	local c = row.control
	if c.k == "switch" then
		if not c.disabled then commit(ui, row.id, if c.on then "false" else c.onValue or "true") end
	elseif c.k == "choice" then
		local list = options(c)
		if c.first then
			list = table.clone(list)
			table.insert(list, 1, c.first)
		end
		if #list > 0 then
			menu = { key = key, list = list, value = c.value }
			openMenu(ui, key, 0)
		end
	elseif c.confirm then
		confirming = { key = key, title = c.confirm }
		ui.confirm(key, { title = c.confirm, confirm = c.label, cancel = model.words.cancel, destructive = true, default = "cancel" })
	else
		commit(ui, row.id, "")
	end
end

local function event(ui: PaneUI, ev: PaneEvent): boolean
	local key, action, text = ev.key, ev.ev, ev.value
	if string.sub(key, 1, 5) ~= "pref-" then
		return false
	end
	if not model or not nodes[key] then
		return true
	end
	local kind, id = string.match(key, "^pref%-(%a+)%-(.+)$")
	if action == "input" then
		nodes[key].value = text
		if key == "pref-search" then
			query = text
			paint(ui)
			ui.scroll("pref-content", 0, 0)
		elseif id and rows[id] then
			if text == committed(id) then drafts[id] = nil else drafts[id] = text end
			editState(ui, id)
		end
	elseif action == "shortcut" and text == "search" then
		ui.focus("pref-search")
	elseif action == "shortcut" and text == "result" then
		if firstControl then
			focus(ui, firstControl)
		end
	elseif action == "shortcut" and kind == "nav" then
		for i, item in model.pages do
			if item.id == id then
				local to = math.clamp(i + (if text == "next" then 1 else -1), 1, #model.pages)
				focus(ui, "pref-nav-" .. model.pages[to].id)
				break
			end
		end
	elseif action == "click" and kind == "nav" and id then
		page, requested, query = id, id, ""
		paint(ui)
		ui.scroll("pref-content", 0, 0)
		ui.send("pref-page", "page", id)
	elseif action == "shortcut" and id and drafts[id] and (text == "apply" or text == "cancel") then
		edit(ui, id, text == "apply")
	elseif key == "pref-close" or action == "dismiss" then
		ui.send("pref-close", "close", "")
	elseif key == "pref-clear" or (action == "shortcut" and (text == "back" or text == "cancel")) then
		if query ~= "" then
			query = ""
			paint(ui)
			ui.scroll("pref-content", 0, 0)
			ui.focus("pref-search")
		else
			ui.send("pref-close", "close", "")
		end
	elseif kind == "pick" and id then
		local index, target = string.match(id, "^(%d+)%-(.+)$")
		if target and rows[target] then
			local list = options(rows[target].control)
			local i = tonumber(index) :: number
			if action == "shortcut" then
				i = (i - 1 + (if text == "next" then 1 else -1)) % #list + 1
				focus(ui, "pref-pick-" .. i .. "-" .. target)
			end
			commit(ui, target, list[i].value)
		end
	elseif id and rows[id] then
		local row = rows[id]
		local c = row.control
		if action == "confirm" then
			local dialog = confirming
			if dialog and dialog.key == key then
				confirming = nil
				if text == "confirm" and c.confirm == dialog.title then
					commit(ui, id, "confirm")
				end
			end
		elseif action == "menu" and menu and menu.key == key then
			if text == "prev" or text == "next" then
				openMenu(ui, key, menu.offset + (if text == "prev" then -62 else 62))
			else
				local option = menu.list[tonumber(text)]
				menu = nil
				if option then
					discardDraft(ui, id)
					commit(ui, id, option.value)
				end
			end
		elseif kind == "action" and action == "click" then
			activate(ui, key, row)
		elseif kind == "apply" or kind == "cancel" then
			edit(ui, id, kind == "apply")
		elseif kind == "reset" then
			discardDraft(ui, id)
			ui.send("pref-" .. id, "reset", "")
		elseif kind == "up" or kind == "down" then
			commit(ui, id, if kind == "up" then "-1" else "1")
		elseif kind == "less" or kind == "more" then
			local step = c.step or 1
			local base = tonumber(drafts[id] or committed(id)) or c.value
			local n = math.clamp(base + (if kind == "more" then step else -step), c.min, c.max)
			drafts[id] = tostring(n)
			edit(ui, id, true)
		end
	end
	return true
end

return { update = update, event = event }
