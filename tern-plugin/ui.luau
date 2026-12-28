--!strict
-- One VM per mount. Selection is distinct from the keyboard cursor: looking
-- through results never opens a card or acknowledges a finished turn.
local prefs = (require :: (string) -> any)("settingsui")
local model: any
local labels: { [string]: string }
local words: { [string]: string }
local query, needle, filter, sessionSort, taskSort = "", "", "all", "recent", "priority"
local runFilter, progressFilter, analysisFilter, taskFilter = "", "", "", ""
local tasks, pushed, searching = true, false, false
local selected: string? = nil
local cursor: string? = nil
local held: string? = nil
local groups: { [string]: any } = {}
local names: { [string]: number } = {}
-- Inline disclosures are independent of selection. As on the host, an
-- empty lease means ordinary details, and nil means collapsed.
local expanded: { [string]: string } = {}
local closed: { [string]: boolean } = { active = true, completed = true, abandoned = true, paused = true }
local taskGroups = { "failed", "waiting", "mine", "continue", "blocked", "external", "active", "follow", "paused", "unknown", "completed", "abandoned" }
local statuses = { "decide", "act", "review", "continue", "external", "blocked", "active", "follow", "paused", "unknown", "completed", "abandoned" }
local analyses = { "analyzed", "pending", "running", "failed", "stale", "untracked" }
local glyphs: { [string]: string } = {
	failed = "warn", waiting = "message", decide = "help", act = "forward", review = "eye", ["continue"] = "arrow-right",
	external = "branch", blocked = "warn", active = "activity", follow = "note", paused = "pin", unknown = "help", completed = "check", abandoned = "x",
}
type Entry = { key: string, row: any, task: any?, group: string, status: string, title: string, alpha: string? }
local entries: { [string]: Entry } = {}
local matches: { Entry } = {}
local indices: { [string]: number } = {}
local counts: { [string]: number } = {}
local coverage: { [string]: number } = {}
local taskCount = 0
local initialGroup = true
local PAGE_SIZE = 48
local serial = 0
local visible = PAGE_SIZE
local folded: { [string]: boolean } = {}
local columnKeys: { [string]: { [string]: string } } = {}
local menuChoices: { any } = {}
local menuKey = ""

-- Keep the native controls, scroll boxes and embeds alive. In particular, the
-- search editor's value is never written by a render, even after a resize.
type NodeState = { parent: string, class: string?, text: string?, icon: string?, leaf: string?, position: number?, attrs: { [string]: string }?, active: boolean }
local nodes: { [string]: NodeState } = {}
local actions: { [string]: { action: string, id: string } } = {}
local order: { [string]: number } = {}

local function attr(ui: PaneUI, key: string, name: string, value: string)
	local n = nodes[key]
	local attrs = n.attrs or {}
	if attrs[name] ~= value then
		ui.attr(key, name, value)
		attrs[name] = value
		n.attrs = attrs
	end
end

local function el(ui: PaneUI, key: string, parent: string, tag: string, class: string, text: string?): string
	local n = nodes[key]
	if not n then
		ui.el(key, parent, tag)
		n = { parent = parent, active = true } :: NodeState
		nodes[key] = n
	elseif n.parent ~= parent then
		ui.insert(key, parent)
		n.parent = parent
	end
	n.active = true
	if n.class ~= class then
		ui.classes(key, class)
		n.class = class
	end
	if text and n.text ~= text then
		ui.text(key, text)
		n.text = text
	end
	return key
end

local function icon(ui: PaneUI, parent: string, name: string, class: string?): string
	local key = el(ui, parent .. "-icon", parent, "span", class or "sb-icon")
	local n = nodes[key]
	if n.icon ~= name then
		ui.icon(key, name)
		n.icon = name
	end
	return key
end

local function button(ui: PaneUI, key: string, parent: string, class: string, action: string, id: string?, title: string?): string
	el(ui, key, parent, "button", "sb-button " .. class)
	local previous = actions[key]
	if not previous then
		ui.bind(key, "click")
		if action == "open" then ui.shortcut(key, "enter", "jump") end
	end
	if not previous or previous.action ~= action or previous.id ~= (id or "") then
		actions[key] = { action = action, id = id or "" }
	end
	if title then
		attr(ui, key, "title", title)
		attr(ui, key, "aria-label", title)
	end
	return key
end

local function prune(ui: PaneUI)
	-- Remove retired branches only once; ui.remove also removes descendants.
	for key, n in nodes do
		if not n.active and (not nodes[n.parent] or nodes[n.parent].active) then ui.remove(key) end
	end
	for key, n in nodes do
		if not n.active then
			nodes[key], actions[key] = nil, nil
		else
			n.active = false
		end
	end
end

local function caption(ui: PaneUI, key: string, text: string, class: string?)
	el(ui, key .. "-text", key, "span", class or "sb-cut", text)
end

local function ellipsis(ui: PaneUI, key: string, parent: string, id: string)
	button(ui, key, parent, "sb-tool sb-ellipsis", "actions", id, words.more_actions)
	for i = 1, 3 do el(ui, key .. "-pt" .. i, key, "span", "sb-point") end
end

local function shell(ui: PaneUI)
	local page = model.settings and model.settingsMode == "page"
	local class = if tasks then "sb-tasks" else "sb-sessions"
	if pushed then class ..= " is-pushed" end
	if searching or query ~= "" then class ..= " is-searching" end
	local board = el(ui, "board", "", "div", if page then "sb-board sb-hidden" else "sb-board " .. class)
	local top = el(ui, "board-head", board, "div", "sb-head")
	local brand = el(ui, "board-brand", top, "div", "sb-brand")
	icon(ui, brand, "kanban")
	el(ui, "board-title", brand, "span", "sb-title", "Session Board")
	attr(ui, brand, "title", labels.name .. " v" .. model.version)
	local source = el(ui, "board-source", top, "div", "sb-source")
	icon(ui, source, "monitor")
	caption(ui, source, model.source)
	attr(ui, source, "title", model.source)
	local switch = el(ui, "board-switch", top, "div", "sb-switch")
	for _, mode in { "tasks", "sessions" } do
		local active = (mode == "tasks") == tasks
		local tab = button(ui, "view-" .. mode, switch, if active then "sb-mode is-active" else "sb-mode", "view", mode, words[mode])
		attr(ui, tab, "aria-pressed", tostring(active))
		icon(ui, tab, if mode == "tasks" then "list" else "message")
		caption(ui, tab, words[mode])
	end
	local box = el(ui, "board-find", top, "div", "sb-find")
	icon(ui, box, "search")
	local search = el(ui, "board-search", box, "input", "sb-input")
	local hint = if tasks then words.task_search else labels.search
	attr(ui, search, "placeholder", hint)
	attr(ui, search, "aria-label", hint)
	el(ui, "board-hint", box, "span", if query == "" then "sb-hint" else "sb-hidden", "⌘ F")
	local clear = button(ui, "board-clear", box, if query ~= "" or searching then "sb-clear" else "sb-hidden", "clear", nil, labels.clear)
	icon(ui, clear, "x")
	local tools = el(ui, "board-tools", top, "div", "sb-tools")
	icon(ui, button(ui, "board-find-button", tools, "sb-tool sb-find-button", "find", nil, hint), "search")
	local picker = button(ui, "board-model", tools, "sb-tool sb-model", "model", nil, labels.model .. ": " .. model.modelLabel)
	icon(ui, picker, "sparkle")
	local offer = model.offer
	local update = button(ui, "board-update", tools, if offer then "sb-tool sb-update" else "sb-hidden", "update", nil, if offer then offer.title else labels.update)
	icon(ui, update, "download")
	caption(ui, update, if offer then offer.label else "")
	attr(ui, update, "aria-disabled", tostring(offer ~= nil and offer.busy))
	local settings = button(ui, "board-settings", tools, "sb-tool sb-settings", "settings", nil, labels.settings)
	icon(ui, settings, "sliders")
	caption(ui, settings, labels.settings)
	local banner = el(ui, "board-notices", board, "div", if #model.notices > 0 or model.semanticNotice then "sb-notices" else "sb-hidden")
	for i, notice in model.notices do el(ui, "notice-" .. i, banner, "div", "sb-notice", notice) end
	if model.semanticNotice then el(ui, "notice-semantic", banner, "div", "sb-notice", model.semanticNotice) end
	el(ui, "board-body", board, "div", "sb-body")
end

local function live(group: string): boolean
	return group ~= "archived" and group ~= "exited"
end

local function analysisLabel(id: string): string
	return if id == "failed" then words.analysis_failed else words[id]
end

local function runLabel(id: string): string
	return labels[id] or words[id]
end

local function jumpAction(row: any): string?
	if not row.jump or row.exited then return nil end
	if row.lifecycle == "sleeping" then return "wake" end
	return if not row.lifecycle then "go" else nil
end

local function canTrack(row: any): boolean
	return not row.lifecycle and not row.tracking and not row.exited and row.omp
end

local function trackingLabel(row: any): string
	if row.semantic then return words.semantic end
	if row.semantic == false then
		return words["semantic_" .. (row.semanticFailure or "model")] or words.semantic_unavailable
	end
	if row.semanticPending then return words.semantic_pending end
	return analysisLabel(row.analysis)
end

local function groupLabel(id: string): string
	if id == "all" then return words.live end
	if id == "done" or id == "working" then return words[id] end
	return groups[id].title
end

local function contains(text: string): boolean
	return string.find(string.lower(text), needle, 1, true) ~= nil
end

local function sessionKey(row: any): string
	return "s" .. names[row.id]
end

local function taskKey(row: any, task: any): string
	return "t" .. names[row.id] .. "-" .. #task.id .. "-" .. task.id
end

local function indexRow(row: any)
	local key = sessionKey(row)
	if expanded[key] and expanded[key] ~= (row.nativeLease or "") then expanded[key] = nil end
	entries[key] = { key = key, row = row, status = row.run, title = row.title, group = row.group }
	if not live(row.group) then return end
	coverage[row.analysis] = (coverage[row.analysis] or 0) + 1
	local signal = row.run == "waiting" or row.run == "failed"
	for _, task in row.tasks do
		local id = taskKey(row, task)
		local status = task.status
		local group = if status == "decide" or status == "review" or status == "act" then "mine" else status
		if signal and not task.nativeKind and row.summary ~= "" and (row.summary == task.next or row.summary == task.title) then
			group, signal = row.run, false
		end
		entries[id] = { key = id, row = row, task = task, status = status, title = task.title, group = group }
	end
	-- A real blocking prompt or execution error is actionable even without
	-- Writer. It has a run identity, never a task revision or mark controls.
	if signal then
		local id = "r" .. names[row.id] .. "-" .. row.run
		entries[id] = { key = id, row = row, status = row.run, title = row.title, group = row.run }
	end
end

local function matchesSession(row: any): boolean
	return contains(row.title) or (row.location ~= nil and contains(row.location))
		or contains(row.path) or contains(row.cwd) or contains(row.summary)
		or (row.keywords ~= nil and contains(row.keywords))
end

local function compare(a: Entry, b: Entry): boolean
	local sort = if tasks then taskSort else sessionSort
	if tasks and a.group ~= b.group then
		return (table.find(taskGroups, a.group) :: number) < (table.find(taskGroups, b.group) :: number)
	end
	if sort == "priority" and a.group == "mine" and a.status ~= b.status then
		return (table.find(statuses, a.status) :: number) < (table.find(statuses, b.status) :: number)
	end
	if sort == "alpha" then
		a.alpha = a.alpha or string.lower(a.title)
		b.alpha = b.alpha or string.lower(b.title)
		if a.alpha ~= b.alpha then return (a.alpha :: string) < (b.alpha :: string) end
	end
	if a.task and b.task then
		if a.task.updatedAt ~= b.task.updatedAt then return a.task.updatedAt > b.task.updatedAt end
	elseif (a.task ~= nil) ~= (b.task ~= nil) then
		return a.task == nil
	end
	if a.row.updated ~= b.row.updated then return a.row.updated > b.row.updated end
	return a.key < b.key
end

local function matchTask(item: Entry)
	counts.all += 1
	counts[item.group] = (counts[item.group] or 0) + 1
	if taskFilter == "" or taskFilter == item.group then table.insert(matches, item) end
end

local function findMatches()
	needle = string.lower(query)
	table.clear(matches)
	table.clear(indices)
	table.clear(counts)
	counts.all, taskCount = 0, 0
	for _, row in model.rows do
		local found = needle == "" or matchesSession(row)
		local progress = progressFilter == "" or (#row.tasks == 0 and progressFilter == "not_detected" and row.checked)
			or (#row.tasks == 0 and progressFilter == "unknown" and not row.checked)
		local taskHit = false
		for _, task in row.tasks do
			if task.status == progressFilter then progress = true end
			local hit = found or contains(task.title) or contains(task.next)
			if hit then
				taskHit = true
				if tasks and live(row.group) then matchTask(entries[taskKey(row, task)]) end
			end
		end
		if tasks then
			if found and (row.run == "failed" or row.run == "waiting") then
				local signal = entries["r" .. names[row.id] .. "-" .. row.run]
				if signal then matchTask(signal) end
			end
		elseif (found or taskHit) and progress and (runFilter == "" or (row.lifecycle or row.run) == runFilter)
			and (analysisFilter == "" or row.analysis == analysisFilter) then
			counts[row.group] = (counts[row.group] or 0) + 1
			if live(row.group) then counts.all += 1 end
			if filter == row.group or (filter == "all" and live(row.group) and (needle ~= "" or not groups[row.group].folded)) then
				table.insert(matches, entries[sessionKey(row)])
			end
		end
	end
	table.sort(matches, compare)
	if tasks then
		-- Keep the group headings in the list when their children are folded.
		taskCount = #matches
		if initialGroup and matches[1] and query == "" then
			closed[matches[1].group] = false
			initialGroup = false
		end
		local write = 0
		for _, item in matches do
			if not closed[item.group] or needle ~= "" then
				write += 1
				matches[write] = item
			end
		end
		for i = taskCount, write + 1, -1 do matches[i] = nil end
	end
	for i, item in matches do indices[item.key] = i end
	if cursor and not indices[cursor] then cursor = nil end
	if query ~= "" and not cursor and matches[1] then cursor = matches[1].key end
end

local function marked(ui: PaneUI, key: string, parent: string, class: string, text: string)
	el(ui, key, parent, "span", "sb-cut " .. class)
	local first, last = nil :: number?, nil :: number?
	if needle ~= "" then first, last = string.find(string.lower(text), needle, 1, true) end
	el(ui, key .. "-start", key, "span", "sb-part", if first then string.sub(text, 1, first - 1) else text)
	if first and last then
		el(ui, key .. "-hit", key, "span", "sb-hit", string.sub(text, first, last))
		el(ui, key .. "-end", key, "span", "sb-part", string.sub(text, last + 1))
	end
end

local function place(ui: PaneUI, id: string, parent: string, row: any)
	if not row.location then return end
	local key = "place-" .. id
	marked(ui, key, parent, "sb-place", row.location)
	attr(ui, key, "title", row.location)
end

local function progressLabel(row: any): string
	if #row.tasks == 0 then return if row.checked then "not_detected" else "unknown" end
	for _, task in row.tasks do
		if progressFilter == task.status then return task.status end
	end
	return row.tasks[1].status
end

local function sessionHeader(ui: PaneUI, item: Entry, parent: string)
	local row, id = item.row, item.key
	local header = el(ui, "header-" .. id, parent, "div", "sb-row-head")
	local toggle = button(ui, "toggle-" .. id, header, "sb-disclose", "disclose", id, row.title)
	icon(ui, toggle, if expanded[id] then "chev" else "chev-r")
	attr(ui, toggle, "aria-expanded", tostring(expanded[id] ~= nil))
	local status = progressLabel(row)
	local snippet = ""
	for _, task in row.tasks do
		if task.status == status then
			snippet = if task.next ~= "" then task.next else task.title
			if task.nativeKind then
				if task.next ~= "" and not row.semantic then snippet = task.title .. " · " .. snippet end
				if task.historical then snippet = words.follow_history .. " · " .. snippet end
			end
			break
		end
	end
	if row.run == "failed" or row.run == "waiting" then snippet = row.summary end
	if needle ~= "" and not contains(snippet) then
		if contains(row.path) or contains(row.cwd) then snippet = row.path
		elseif contains(row.summary) then snippet = row.summary
		elseif row.keywords then
			for line in string.gmatch(row.keywords, "[^\n]+") do
				if contains(line) then
					snippet = line
					break
				end
			end
		end
	end
	if snippet == "" then snippet = if row.tracking and row.summary ~= "" then row.summary else "—" end
	local state = row.lifecycle or row.run
	local hint = row.title .. " · " .. runLabel(state) .. " · " .. words[status] .. " · " .. row.path
	if jumpAction(row) == "wake" then hint ..= " · Enter: " .. labels.wake end
	if row.tasks[1] and row.tasks[1].nativeKind then hint ..= " · " .. snippet end
	local key = button(ui, "row-" .. id, header, "sb-session-row", "open", id, hint)
	local name = el(ui, "name-" .. id, key, "span", "sb-cell sb-name")
	local identity = el(ui, "identity-" .. id, name, "span", "sb-identity")
	marked(ui, "text-" .. id, identity, "sb-name-text", row.title)
	place(ui, id, identity, row)
	el(ui, "restart-" .. id, name, "span", if row.restart then "sb-warning" else "sb-hidden", labels.restart)
	local run = el(ui, "run-" .. id, key, "span", "sb-cell sb-run sb-" .. state)
	el(ui, "dot-" .. id, run, "span", "sb-dot")
	caption(ui, run, runLabel(state))
	local progress = el(ui, "progress-" .. id, key, "span", "sb-cell sb-progress sb-" .. status)
	if status ~= "unknown" and glyphs[status] then icon(ui, progress, glyphs[status]) end
	caption(ui, progress, words[status] .. (if #row.tasks > 1 then " +" .. (#row.tasks - 1) else ""))
	marked(ui, "summary-" .. id, key, "sb-preview", snippet)
	attr(ui, "summary-" .. id, "title", snippet)
	local analysis = el(ui, "analysis-" .. id, key, "span", "sb-cell sb-analysis sb-" .. row.analysis)
	caption(ui, analysis, trackingLabel(row))
	el(ui, "age-" .. id, key, "span", "sb-age sb-cut", row.age)
	if not row.lifecycle and row.analysis == "failed" and row.supportsTasks and not row.exited then
		local again = button(ui, "retry-" .. id, header, "sb-retry", "retry", id, words.retry)
		caption(ui, again, words.retry)
	end
	ellipsis(ui, "more-" .. id, header, id)
end

local function taskHeader(ui: PaneUI, item: Entry, parent: string)
	local id, row, task = item.key, item.row, item.task
	local snippet = if task and task.next ~= "" then task.next elseif task then row.title else row.summary
	local title = item.title
	local hint: string
	if task and task.nativeKind then
		if not row.semantic then title ..= " · " .. row.title
		elseif task.manual and task.next == "" then snippet = words.manual .. " · " .. words[item.status] end
		if task.historical then snippet = words.follow_history .. " · " .. snippet end
		if row.semantic then snippet = words.semantic .. " · " .. snippet end
		hint = words[item.status] .. " · " .. title .. " · " .. row.path .. " · " .. snippet
	else
		hint = words[item.status] .. " · " .. title .. " · " .. row.title .. " · " .. row.path
	end
	if row.lifecycle then
		hint ..= " · " .. runLabel(row.lifecycle)
		if jumpAction(row) == "wake" then hint ..= " · Enter: " .. labels.wake end
	end
	local key = button(ui, "row-" .. id, parent, "sb-task-row sb-" .. item.status, "open", id, hint)
	icon(ui, key, glyphs[item.status])
	local copy = el(ui, "copy-" .. id, key, "span", "sb-row-copy")
	local line = el(ui, "line-" .. id, copy, "span", "sb-line")
	marked(ui, "name-" .. id, line, "sb-name-text", title)
	local old = row.analysis == "stale" or row.analysis == "failed"
	local age = if task and old then analysisLabel(row.analysis) elseif task then task.age else row.age
	el(ui, "age-" .. id, line, "span", if not row.lifecycle and task and old then "sb-age sb-warning" else "sb-age",
		if row.lifecycle then runLabel(row.lifecycle) else age)
	marked(ui, "summary-" .. id, copy, "sb-preview", if snippet ~= "" then snippet else words[item.status])
	place(ui, id, copy, row)
end

local function column(ui: PaneUI, parent: string, col: any, prefix: string)
	local section = el(ui, prefix, parent, "div", if col.highlight then "sb-column is-attention" else "sb-column")
	local head = button(ui, prefix .. "-toggle", section, "sb-column-head", "column", section, col.label .. " · " .. col.origin)
	attr(ui, head, "aria-expanded", tostring(not folded[section]))
	icon(ui, head, if folded[section] then "chev-r" else col.icon)
	el(ui, prefix .. "-title", head, "span", "sb-column-title sb-cut", col.label)
	el(ui, prefix .. "-meta", head, "span", "sb-meta sb-" .. col.status, col.meta)
	local body = el(ui, prefix .. "-body", section, "div", if folded[section] then "sb-hidden" else "sb-column-body sb-h" .. col.height)
	el(ui, prefix .. "-error", body, "div", if col.error then "sb-error" else "sb-hidden", col.error or "")
	if col.leaf then
		local key = el(ui, prefix .. "-leaf", body, "div", "sb-leaf")
		if nodes[key].leaf ~= col.leaf then
			ui.embed(key, "native", col.leaf)
			nodes[key].leaf = col.leaf
		end
	elseif col.items then
		local list = el(ui, prefix .. "-items", body, "div", "sb-items")
		for i, item in col.items do
			local entry = el(ui, list .. "-" .. i, list, "div", "sb-item")
			el(ui, entry .. "-text", entry, "span", "sb-item-text", item.text)
			el(ui, entry .. "-date", entry, "span", "sb-meta", item.detail or "")
		end
	else
		el(ui, prefix .. "-empty", body, "div", "sb-meta", col.empty)
	end
end

local function sessionColumns(ui: PaneUI, parent: string, row: any)
	local id, d = sessionKey(row), row.detail
	local columns = el(ui, "columns-" .. id, parent, "div", "sb-columns")
	local keys: { [string]: string } = columnKeys[row.id] or {}
	columnKeys[row.id] = keys
	local last: string? = nil
	for i = #d.columns, 1, -1 do
		local col = d.columns[i]
		local key = keys[col.id]
		if not key then
			serial += 1
			key = "column-" .. serial
			keys[col.id] = key
		end
		local move = if nodes[key] then nodes[key].position ~= i else last ~= nil
		column(ui, columns, col, key)
		if move then ui.insert(key, columns, last) end
		nodes[key].position = i
		last = key
	end
	el(ui, "writer-" .. id, parent, "div", if d.writer then "sb-writer" else "sb-hidden", d.writer or "")
end

local function actionButton(ui: PaneUI, parent: string, item: Entry, act: string, label: string, glyph: string?, class: string)
	local key = button(ui, parent .. "-" .. act, parent, "sb-action " .. class, act, item.key, label)
	if glyph then icon(ui, key, glyph) end
	caption(ui, key, label)
end

local function canRetry(row: any): boolean
	return not row.lifecycle and row.supportsTasks and not row.exited
		and (row.analysis == "failed" or (row.analysis == "stale" and row.detail and row.detail.error ~= nil))
end

local function reopen(status: string): boolean
	return status == "completed" or status == "abandoned" or status == "paused"
end

local function taskMarks(ui: PaneUI, parent: string, item: Entry)
	local marks = el(ui, parent .. "-marks", parent, "div", "sb-marks")
	if reopen(item.status) then
		actionButton(ui, marks, item, "task-reopen", words.reopen, "back", "sb-outline")
	else
		actionButton(ui, marks, item, "task-resolve", words.resolve, "check", "sb-outline")
		actionButton(ui, marks, item, "task-later", words.later, nil, if item.task.nativeKind then "" else "sb-later")
	end
end

-- Local hints have neither a Writer timeline nor a records ledger. A lease
-- can add context here, never a Markdown embed or a reply action.
local function followup(ui: PaneUI, parent: string, item: Entry, task: any)
	local id, row = item.key, item.row
	local target = if item.task then item else entries[taskKey(row, task)]
	local source = el(ui, "follow-" .. id, parent, "div", "sb-section")
	local head = el(ui, source .. "-head", source, "div", "sb-line")
	el(ui, source .. "-title", head, "span", "sb-section-title", words.follow_source)
	if item.task or target then
		local label = if row.semantic then (if item.task then words.view_session else words[task.status])
			elseif item.task then row.title else task.title
		local link = button(ui, source .. "-link", head, "sb-tool sb-evidence-session",
			if item.task then "session" else "task", if item.task then sessionKey(row) else target.key, label)
		icon(ui, link, if item.task then "message" else glyphs[task.status])
		caption(ui, link, label)
	else
		el(ui, source .. "-kind", head, "span", "sb-meta", task.title)
	end
	local origin = if task.historical then words.follow_history else words.follow_recent
	el(ui, source .. "-origin", source, "div", "sb-meta", origin .. " · " .. (if row.semantic then words.semantic_source else words.follow_local))
	if task.next ~= "" then el(ui, source .. "-reason", source, "div", "sb-message", task.next) end
	if task.manual then el(ui, source .. "-status", source, "div", "sb-meta", words.manual .. " · " .. words[task.status]) end
	if target then taskMarks(ui, source, target) end
	local function context(field: string, label: string, text: string?)
		if not text or text == "" then return end
		local part = el(ui, source .. "-" .. field, parent, "div", "sb-section")
		el(ui, part .. "-title", part, "span", "sb-section-title", label)
		el(ui, part .. "-text", part, "div", "sb-message", text)
	end
	context("recap", words.follow_recap, task.recap)
	context("prediction", words.follow_suggestion, task.prediction)
	if row.omp and not row.exited and not row.lifecycle then el(ui, source .. "-cost", parent, "div", "sb-meta", words.model_cost) end
end

local function timeline(ui: PaneUI, parent: string, item: Entry, task: any)
	local row, id = item.row, item.key
	local section = el(ui, "delivery-" .. id, parent, "div", "sb-section")
	local head = el(ui, "delivery-head-" .. id, section, "div", "sb-line")
	el(ui, "delivery-title-" .. id, head, "span", "sb-section-title", words.delivery)
	local d = row.detail or row.preview
	local writer = d.writerModel
	if writer and writer ~= "" then
		local source = el(ui, "writer-model-" .. id, head, "span", "sb-writer-model sb-cell")
		icon(ui, source, "sparkle")
		caption(ui, source, "Writer · " .. writer)
		attr(ui, source, "title", writer)
	end
	local steps = el(ui, "steps-" .. id, section, "div", "sb-steps")
	local function step(kind: string, label: string, status: string, glyph: string?): string
		local line = el(ui, kind .. "-step-" .. id, steps, "div", "sb-step sb-" .. kind .. "-step sb-" .. status)
		local marker = el(ui, line .. "-marker", line, "div", "sb-marker")
		if glyph then icon(ui, marker, glyph) else el(ui, marker .. "-ring", marker, "span", "sb-ring") end
		el(ui, line .. "-stem", marker, "div", "sb-stem")
		local body = el(ui, line .. "-body", line, "div", "sb-step-body")
		local title = el(ui, line .. "-head", body, "div", "sb-line")
		el(ui, line .. "-title", title, "span", "sb-step-title", label)
		if kind == "current" then
			if task.manual then el(ui, line .. "-manual", title, "span", "sb-meta", words.manual) end
			el(ui, line .. "-owner", title, "span", "sb-meta sb-owner", words["owner_" .. task.owner])
		end
		return body
	end
	if #task.delivered > 0 then
		local body = step("done", words.delivered, "completed", "check")
		for i, text in task.delivered do el(ui, body .. "-" .. i, body, "div", "sb-prose", text) end
	end
	local current = step("current", words[task.status], task.status, glyphs[task.status])
	if task.next ~= "" and task.status ~= "completed" and task.status ~= "abandoned" then
		el(ui, current .. "-next", current, "div", "sb-next", task.next)
	end
	taskMarks(ui, current, item)
	local tail: string? = nil
	for i, text in task.remaining do
		if text ~= task.next and task.status ~= "completed" and task.status ~= "abandoned" then
			local body = tail or step("remaining", words.remaining, "remaining", nil)
			tail = body
			el(ui, body .. "-" .. i, body, "div", "sb-prose", text)
		end
	end
	if task.evidence == "" then return end
	local source = el(ui, "evidence-" .. id, parent, "div", "sb-section")
	local title = el(ui, "evidence-head-" .. id, source, "div", "sb-line")
	local legacy = string.sub(task.revision, 1, 7) == "legacy:"
	el(ui, "evidence-title-" .. id, title, "span", "sb-section-title", if legacy then words.legacy_progress else words.evidence)
	local session = button(ui, "evidence-session-" .. id, title, "sb-tool sb-evidence-session", "session", sessionKey(row), words.view_session .. " · " .. row.title)
	icon(ui, session, "message")
	caption(ui, session, row.title)
	el(ui, "quote-" .. id, source, "div", "sb-quote", if task.evidence ~= "" then task.evidence else "—")
	if d.firstAnalysis then el(ui, "scope-" .. id, source, "div", "sb-meta", words.first_analysis) end
end

local function detailNav(ui: PaneUI, parent: string, item: Entry)
	local nav = el(ui, "board-trail", parent, "div", "sb-trail")
	local back = button(ui, "board-back", nav, "sb-tool sb-back", "back", nil, if tasks then words.tasks else words.sessions)
	icon(ui, back, "back")
	caption(ui, back, if tasks then words[item.group] else words.sessions)
	local pos = indices[item.key]
	if not pos then return end
	local first, last = 1, #matches
	if tasks then
		first, last = pos, pos
		while first > 1 and matches[first - 1].group == item.group do first -= 1 end
		while last < #matches and matches[last + 1].group == item.group do last += 1 end
	end
	el(ui, "board-position", nav, "span", "sb-meta", (pos - first + 1) .. " / " .. (last - first + 1))
	for _, delta in { -1, 1 } do
		local i = pos + delta
		local name = if delta < 0 then "previous" else "next_item"
		local enabled = i >= first and i <= last
		local k = button(ui, "board-" .. name, nav, "sb-tool", "move", if enabled then matches[i].key else nil, words[name])
		attr(ui, k, "aria-disabled", tostring(not enabled))
		icon(ui, k, if delta < 0 then "back" else "chev-r")
	end
end

local function details(ui: PaneUI, parent: string, item: Entry, inline: boolean)
	local row, id = item.row, item.key
	local d = row.detail or (if item.task then row.preview else nil)
	local hint = if item.task then item.task elseif not tasks then row.tasks[1] else nil
	local native = hint and hint.nativeKind
	local detail = el(ui, "detail-" .. id, parent, "div", if inline then "sb-detail sb-inline" else "sb-detail")
	if not inline then detailNav(ui, detail, item) end
	local reader = el(ui, "reader-" .. id, detail, "div", "sb-reader")
	local head = el(ui, "title-" .. id, reader, "div", "sb-detail-head")
	el(ui, "full-name-" .. id, head, "div", "sb-detail-title", if item.task or not d then item.title else d.title)
	if item.task then
		local badge = el(ui, "badge-" .. id, head, "span", "sb-cell sb-badge sb-" .. item.status)
		icon(ui, badge, glyphs[item.status])
		caption(ui, badge, words[item.status])
	end
	local bar = el(ui, "actions-" .. id, detail, "div", "sb-actions")
	local jump = jumpAction(row)
	if jump then actionButton(ui, bar, item, jump, if jump == "wake" then labels.wake else words.go, "open", "sb-primary")
	elseif row.exited and not row.lifecycle then actionButton(ui, bar, item, "resume", labels.resume, "play", "sb-primary") end
	if item.task and not native and not reopen(item.status) then
		actionButton(ui, bar, item, "task-later", words.later, nil, "sb-compact-later")
	elseif canTrack(row) then
		actionButton(ui, bar, item, "track-menu", labels.track, "plus", "sb-outline")
	end
	ellipsis(ui, "actions-more-" .. id, bar, id)
	local run = row.lifecycle or row.run
	local facts = el(ui, "facts-" .. id, reader, "div", "sb-facts sb-" .. run)
	el(ui, "status-dot-" .. id, facts, "span", "sb-dot")
	el(ui, "run-label-" .. id, facts, "span", "sb-status", runLabel(run))
	local path = el(ui, "path-" .. id, facts, "span", "sb-cell sb-location")
	icon(ui, path, "folder")
	caption(ui, path, row.path)
	attr(ui, path, "title", if d then d.cwd else row.cwd)
	local stamp = if native then hint else item.task
	local age = el(ui, "time-" .. id, facts, "span", "sb-fact", if stamp then stamp.age else row.age)
	attr(ui, age, "title", if stamp then stamp.updatedAt else "")
	local body = el(ui, "body-" .. id, reader, "div", "sb-reading")
	if row.location then el(ui, "destination-" .. id, body, "div", "sb-meta", row.location) end
	if row.restart then el(ui, "restart-note-" .. id, body, "div", "sb-meta", row.restart) end
	if not d then
		if tasks and not item.task and not held then
			el(ui, "message-" .. id, body, "div", "sb-message", row.summary)
		else
			el(ui, "loading-" .. id, body, "div", "sb-meta", labels.loading)
		end
		return
	end
	if native then
		if not item.task and (row.run == "waiting" or row.run == "failed") then
			el(ui, "message-" .. id, body, "div", "sb-message", d.message or row.summary)
		end
		followup(ui, body, item, d.tasks[1])
		return
	end
	local old = row.analysis == "stale" or row.analysis == "failed"
	local state = el(ui, "state-" .. id, body, "div", if item.task and row.analysis == "analyzed" then "sb-hidden" else "sb-state")
	local mode = if row.omp then words[d.trackingMode] else labels.other
	el(ui, "tracking-" .. id, state, "span", "sb-meta", mode)
	el(ui, "analysis-label-" .. id, state, "span", "sb-" .. row.analysis,
		if row.analysis == "analyzed" and #row.tasks == 0 then words.no_actions else trackingLabel(row))
	if canRetry(row) then actionButton(ui, state, item, "retry", words.retry, nil, "sb-outline") end
	if old and #row.tasks > 0 then el(ui, "stale-" .. id, body, "div", "sb-warning", words.stale_copy) end
	if d.error then el(ui, "error-" .. id, body, "div", "sb-error", d.error) end
	if item.task then
		for _, task in d.tasks do
			if task.id ~= item.task.id then continue end
			if task.goal ~= "" then
				local goal = el(ui, "goal-" .. id, body, "div", "sb-goal")
				el(ui, "goal-label-" .. id, goal, "span", "sb-goal-label", words.goal)
				el(ui, "goal-text-" .. id, goal, "span", "sb-prose", task.goal)
			end
			timeline(ui, body, item, task)
			break
		end
		local records = button(ui, "records-" .. id, body, "sb-records", "session", sessionKey(row), words.view_records)
		el(ui, "records-title-" .. id, records, "span", "sb-meta", words.records)
		for _, field in { "messages", "git" } do
			local n = if field == "messages" then d.messageCount else d.gitCount
			local fact = el(ui, field .. "-" .. id, records, "span", "sb-cell")
			icon(ui, fact, if field == "messages" then "message" else "commit")
			caption(ui, fact, words[field] .. "  " .. (if n == nil then "—" else tostring(n)))
		end
		el(ui, "records-link-" .. id, records, "span", "sb-records-link", words.view_records)
		icon(ui, records, "chev-r")
	else
		local message = if d.message and d.message ~= "" then d.message elseif tasks then row.summary else ""
		if message ~= "" then el(ui, "message-" .. id, body, "div", "sb-message", message) end
		if canTrack(row) then
			el(ui, "cost-" .. id, body, "div", "sb-meta", words.model_cost)
		end
		if #d.tasks > 0 then
			local links = el(ui, "task-links-" .. id, body, "div", "sb-links")
			el(ui, "task-links-title-" .. id, links, "div", "sb-section-title", words.progress)
			for _, task in d.tasks do
				local target = taskKey(row, task)
				local liveTask = entries[target] ~= nil
				local link = (if liveTask then "link-" else "history-") .. id .. "-" .. #task.id .. "-" .. task.id
				local class = "sb-link sb-" .. task.status
				if liveTask then button(ui, link, links, class, "task", target, task.title)
				else el(ui, link, links, "div", class) end
				icon(ui, link, glyphs[task.status])
				el(ui, link .. "-status", link, "span", "sb-link-status", words[task.status])
				local text = task.title .. (if task.next ~= "" then " · " .. task.next else "")
				if not liveTask then
					-- History is readable without putting a retired session back
					-- in the live queue or offering it task mutations.
					if task.goal ~= "" then text ..= "\n" .. words.goal .. " · " .. task.goal end
					for _, part in { "delivered", "remaining" } do
						if #task[part] > 0 then text ..= "\n" .. words[part] .. " · " .. table.concat(task[part], "\n") end
					end
					if task.evidence ~= "" then text ..= "\n" .. words.evidence .. " · " .. task.evidence end
				end
				caption(ui, link, text, "sb-prose")
			end
		end
		if d.firstAnalysis then el(ui, "scope-" .. id, body, "div", "sb-meta", words.first_analysis) end
		sessionColumns(ui, body, row)
	end
end

local function coverageMeter(ui: PaneUI, parent: string)
	local meter = el(ui, "coverage", parent, "div", "sb-coverage")
	local stamp = model.analyzed .. " / " .. model.total
	if model.semantic + model.semanticPending + model.semanticFailed > 0 then
		local lines = el(ui, "coverage-lines", meter, "div", "sb-row-copy")
		el(ui, "coverage-semantic", lines, "span", "sb-cut", words.semantic_coverage .. " " .. model.semantic .. " / " .. model.eligible)
		el(ui, "coverage-writer", lines, "span", "sb-cut", words.writer_coverage .. " " .. stamp)
		return
	end
	local track = el(ui, "coverage-meter", meter, "span", "sb-meter")
	if nodes[track].text ~= stamp then
		nodes[track].text = stamp
		local marks: { { any } } = {}
		if model.analyzed > 0 then
			local bar: { [any]: any } = { "rect" :: any, 0, 0, 68 * model.analyzed / model.total, 4 }
			bar.fill, bar.radius = "--t2", 2
			table.insert(marks, bar)
		end
		ui.canvas(track, marks)
	end
	caption(ui, meter, words.writer_coverage .. " " .. stamp .. " " .. words.sessions)
end

local function navigation(ui: PaneUI, list: string)
	local top = el(ui, "board-index", list, "div", "sb-index")
	if tasks then
		local scope = if taskFilter == "" then words.all_tasks else words[taskFilter]
		local picker = button(ui, "task-scope", top, "sb-scope", "task-menu", nil, words.task_filter .. " · " .. scope)
		caption(ui, picker, scope, "sb-index-title sb-cut")
		icon(ui, picker, "chev")
		el(ui, "task-count", top, "span", "sb-meta", tostring(taskCount))
		local label = if taskSort == "priority" then words.priority else labels[taskSort]
		local sort = button(ui, "task-sort", top, "sb-tool sb-sort", "sort-menu", nil, label)
		icon(ui, sort, "sort-x")
		caption(ui, sort, label)
		return
	end
	el(ui, "filter-title", top, "span", "sb-index-title sb-cut", words.manage)
	local filters = el(ui, "board-filters", top, "div", "sb-filters")
	local function picker(name: string, value: string)
		local label = if value == "" then words[name] elseif name == "tracking" then analysisLabel(value)
			elseif name == "run" then runLabel(value) else words[value]
		local key = button(ui, "filter-" .. name, filters, if value == "" then "sb-filter" else "sb-filter is-active", name, nil, words[name] .. " · " .. label)
		caption(ui, key, label)
		icon(ui, key, "chev")
	end
	picker("run", runFilter)
	picker("progress", progressFilter)
	picker("tracking", analysisFilter)
	local nav = el(ui, "board-nav", list, "div", "sb-nav")
	local tabs = el(ui, "board-tabs", nav, "div", "sb-tabs")
	for _, id in { "all", "working", "done", "follow", "exited", "archived" } do
		if id ~= "all" and not groups[id] then continue end
		local title = groupLabel(id) .. (if counts[id] then "  " .. counts[id] else "")
		local tab = button(ui, "group-" .. id, tabs, if filter == id then "sb-tab is-active" else "sb-tab", "filter", id, title)
		attr(ui, tab, "aria-pressed", tostring(filter == id))
		caption(ui, tab, title)
	end
	local extra = filter ~= "all" and filter ~= "working" and filter ~= "done" and filter ~= "follow" and live(filter)
	local more = button(ui, "board-more", tabs, if extra then "sb-tab is-active" else "sb-tab", "groups", nil, words.groups)
	if extra then caption(ui, more, groupLabel(filter)) end
	icon(ui, more, "chev")
	local compact = button(ui, "compact-sort", nav, "sb-tool sb-compact-sort", "sort-menu", nil, labels[sessionSort])
	icon(ui, compact, "sort-x")
	coverageMeter(ui, nav)
	local columns = el(ui, "table-head", list, "div", "sb-grid sb-table-head")
	for _, name in { "session", "run", "progress", "next_step", "tracking" } do
		el(ui, "heading-" .. name, columns, "span", "sb-cut", words[name])
	end
	local sorter = button(ui, "board-sort", columns, "sb-sort", "sort-menu", nil, labels[sessionSort])
	caption(ui, sorter, if sessionSort == "recent" then words.updated else labels.alpha)
	icon(ui, sorter, "sort-x")
end

local function footer(ui: PaneUI, list: string)
	local bottom = el(ui, "board-bottom", list, "div", "sb-bottom")
	if tasks then
		coverageMeter(ui, bottom)
		local sessions = button(ui, "view-sessions-link", bottom, "sb-tool sb-footer-link", "view", "sessions", words.sessions_link)
		caption(ui, sessions, words.sessions_link)
		icon(ui, sessions, "arrow-right")
	else
		local totals = el(ui, "tracking-summary", bottom, "div", "sb-totals")
		for _, state in analyses do
			local count = coverage[state]
			if count then el(ui, "total-" .. state, totals, "span", "sb-total", analysisLabel(state) .. "  " .. count) end
		end
		local settings = button(ui, "manage-tracking", bottom, "sb-tool sb-footer-link", "settings", "tracking", words.manage_tracking)
		caption(ui, settings, words.manage_tracking)
		icon(ui, settings, "arrow-right")
	end
	local results = el(ui, "board-results", list, "div", if query ~= "" then "sb-results" else "sb-hidden")
	el(ui, "results-count", results, "span", "sb-cut", labels.results .. "  " .. #matches)
	local item = matches[(cursor and indices[cursor]) or (selected and indices[selected]) or 1]
	local jump = item and jumpAction(item.row)
	el(ui, "results-keys", results, "span", "sb-cut sb-keys",
		if jump == "wake" then labels.wakeKeys elseif jump then labels.keys else labels.readKeys)
end

local function rowPayload(act: string, row: any): string
	local value = row.id .. "\n" .. row.since
	if act == "wake" then value ..= "\n" .. row.wakeKey
	elseif (act == "expand" or act == "select") and row.nativeLease then value ..= "\n" .. row.nativeLease end
	return value
end

local function sendRow(ui: PaneUI, act: string, row: any)
	ui.send("board", act, rowPayload(act, row))
end

local function draw(ui: PaneUI, sameResults: boolean?)
	if not sameResults then findMatches() end
	if tasks and not held then
		selected = nil
		for _, item in matches do
			if not item.task or (item.row.initial and item.task.id == item.row.tasks[1].id) then
				selected = item.key
				break
			end
		end
	end
	local current = if selected then entries[selected] else nil
	if not current then pushed = false end
	shell(ui)
	local list = el(ui, "board-list", "board-body", "div", "sb-list")
	navigation(ui, list)
	local scroller = el(ui, "board-scroller", list, "div", "sb-scroller")
	local rows = el(ui, "board-rows", scroller, "div", "sb-rows")
	local nextOrder: { string } = {}
	local function render(item: Entry)
		local id = item.key
		local active = id == cursor or (not cursor and id == selected)
		local key = el(ui, "entry-" .. id, rows, "div", if active then "sb-entry is-current" else "sb-entry")
		table.insert(nextOrder, key)
		if tasks then
			taskHeader(ui, item, key)
		else
			sessionHeader(ui, item, key)
			if expanded[id] and not (pushed and id == selected) then details(ui, key, item, true) end
		end
	end
	local hasFolded = false
	if tasks then
		local i = 1
		for _, group in taskGroups do
			if not counts[group] or (taskFilter ~= "" and group ~= taskFilter) then continue end
			if i > visible and i <= #matches then break end
			local shut = closed[group] and query == ""
			local label = words[group] .. "  " .. counts[group]
			local heading = button(ui, "bucket-" .. group, rows, if shut then "sb-bucket is-closed" else "sb-bucket", "bucket", group, label)
			attr(ui, heading, "aria-expanded", tostring(not shut))
			attr(ui, heading, "aria-disabled", tostring(query ~= ""))
			icon(ui, heading, if shut then "chev-r" else "chev")
			caption(ui, heading, label)
			table.insert(nextOrder, heading)
			while matches[i] and matches[i].group == group and i <= visible do
				render(matches[i])
				i += 1
			end
		end
	else
		for i = 1, math.min(#matches, visible) do render(matches[i]) end
		if filter == "all" and query == "" then
			for _, g in model.groups do
				if live(g.id) and groups[g.id].folded and counts[g.id] then
					hasFolded = true
					local key = button(ui, "unfold-" .. g.id, rows, "sb-bucket", "unfold", g.id, labels.unfold)
					icon(ui, key, "chev-r")
					caption(ui, key, groupLabel(g.id) .. "  " .. counts[g.id])
					table.insert(nextOrder, key)
				end
			end
		end
	end
	-- Keep surviving native nodes in place when a different row changes.
	local before: number? = nil
	for i = #nextOrder, 1, -1 do
		local key = nextOrder[i]
		local previous = order[key]
		if before and (not previous or previous > before) then ui.insert(key, rows, nextOrder[i + 1])
		elseif previous then before = previous end
	end
	table.clear(order)
	for i, key in nextOrder do order[key] = i end
	local more = button(ui, "board-next", scroller, if #matches > visible then "sb-load" else "sb-hidden", "next")
	caption(ui, more, labels.more .. " · " .. math.min(#matches, visible) .. " / " .. #matches)
	local empty = if tasks then taskCount == 0 else #matches == 0 and not hasFolded
	local taskEmpty = if query == "" and taskFilter == "" then words.no_tasks else words.no_matches
	if empty then
		local block = el(ui, "board-empty", scroller, "div", "sb-empty")
		local first = #model.rows == 0
		local title = if first then labels.empty elseif tasks then taskEmpty
			elseif query ~= "" then labels.noResults else labels.noGroup
		el(ui, "empty-title", block, "div", "sb-empty-title", title)
		if first then
			el(ui, "empty-body", block, "div", "sb-empty-copy", labels.setup)
		elseif tasks and query == "" and taskFilter == "" then
			el(ui, "empty-body", block, "div", "sb-empty-copy", if model.total == 0 then words.sessions_link elseif model.total > model.analyzed then words.uncovered else words.no_actions)
		elseif tasks or query ~= "" or filter ~= "all" or runFilter ~= "" or progressFilter ~= "" or analysisFilter ~= "" then
			caption(ui, button(ui, "board-reset", block, "sb-reset", "reset"), if query ~= "" then labels.clear elseif tasks then words.all_tasks else labels.all)
		end
	end
	footer(ui, list)
	local side = el(ui, "board-inspector", "board-body", "div", "sb-inspector")
	if current and (tasks or pushed) then
		details(ui, side, current, false)
	elseif tasks then
		local prompt = el(ui, "board-prompt", side, "div", "sb-empty")
		el(ui, "prompt-title", prompt, "div", "sb-empty-title", if taskCount == 0 then taskEmpty else words.choose)
		if taskCount == 0 then
			caption(ui, button(ui, "open-sessions", prompt, "sb-reset", "view", "sessions"), words.sessions_link)
		end
	end
	prune(ui)
end

local function reveal(ui: PaneUI, id: string?, focus: boolean)
	if not id or not indices[id] then return end
	if indices[id] > visible then
		visible = indices[id]
		draw(ui, true)
	end
	local key = "row-" .. id
	if focus then ui.focus(key) end
	ui.scroll_into_view(key, "nearest")
end

local function resetSearch(ui: PaneUI)
	if query ~= "" then
		-- Tern elides assignments equal to the last programmatic field value.
		ui.field("board-search", query)
		ui.field("board-search", "")
	end
	query, cursor, searching = "", nil, false
end

local function open(ui: PaneUI, item: Entry)
	selected, cursor, pushed, searching = item.key, nil, true, false
	local row = item.row
	held = row.id
	draw(ui)
	sendRow(ui, "select", row)
	ui.focus("board-back")
end

local function menu(ui: PaneUI, key: string, action: string, id: string, start: number?)
	local items: { any } = {}
	table.clear(menuChoices)
	menuKey = key
	local current: string? = nil
	local function add(label: string, act: string, value: string, checked: boolean?, destructive: boolean?)
		local token = tostring(#menuChoices + 1)
		table.insert(menuChoices, { action = act, id = value })
		table.insert(items, { id = token, label = label, destructive = destructive })
		if checked then current = token end
	end
	if action == "model" then
		-- Native menus have room for 64 entries including separators.
		local first = start or 1
		local last = math.min(first + 59, #model.options)
		if first > 1 then add("↑ " .. labels.more, "options", tostring(first - 60)) end
		for i = first, last do
			local option = model.options[i]
			local text = if option.detail then option.label .. " · " .. option.detail else option.label
			add(text, "model", option.id, option.id == model.model)
		end
		if last < #model.options then add("↓ " .. labels.more, "options", tostring(last + 1)) end
		table.insert(items, "-")
		add(labels.settings, "settings", "")
	elseif action == "task-menu" then
		add(words.all_tasks .. "  " .. counts.all, "task-filter", "", taskFilter == "")
		for _, group in taskGroups do
			add(words[group] .. "  " .. (counts[group] or 0), "task-filter", group, taskFilter == group)
		end
	elseif action == "groups" then
		add(words.live .. "  " .. counts.all, "filter", "all", filter == "all")
		for _, group in model.groups do
			add(groupLabel(group.id) .. "  " .. (counts[group.id] or 0), "filter", group.id, filter == group.id)
		end
		if filter ~= "all" and live(filter) then
			local act = if groups[filter].folded then "unfold" else "fold"
			table.insert(items, "-")
			add(labels[act], act, filter)
		end
	elseif action == "sort-menu" then
		local sort = if tasks then taskSort else sessionSort
		if tasks then add(words.priority, "sort", "priority", sort == "priority") end
		add(labels.recent, "sort", "recent", sort == "recent")
		add(labels.alpha, "sort", "alpha", sort == "alpha")
	elseif action == "run" or action == "progress" or action == "tracking" then
		local currentFilter = if action == "run" then runFilter elseif action == "progress" then progressFilter else analysisFilter
		local options: { string } = if action == "run" then { "failed", "waiting", "working", "done", "idle", "sleeping", "waking", "unknown", "exited" }
			elseif action == "progress" then statuses else analyses
		add(words.any, action, "", currentFilter == "")
		for _, option in options do
			local label = if action == "tracking" then analysisLabel(option) elseif action == "run" then runLabel(option) else words[option]
			add(label, action, option, currentFilter == option)
		end
		if action == "progress" then add(words.not_detected, action, "not_detected", currentFilter == "not_detected") end
	else
		local item = entries[id]
		if not item then return end
		local row = item.row
		local function offer(label: string, act: string, danger: boolean?)
			add(label, act, item.key, false, danger)
			-- A native menu may outlive a refresh. Retain the exact version
			-- presented when it opened; the host rejects a stale target.
			local choice = menuChoices[#menuChoices]
			choice.payload = rowPayload(act, row)
			if string.sub(act, 1, 5) == "task-" and item.task then
				choice.payload ..= "\n" .. item.task.id .. "\n" .. item.task.revision
			end
		end
		if action == "actions" then
			if tasks or string.sub(key, 1, 5) == "more-" then add(words.view_session, "session", sessionKey(row)) end
			local jump = jumpAction(row)
			if jump then offer(if jump == "wake" then labels.wake else words.go, jump)
			elseif row.exited and not row.lifecycle then offer(labels.resume, "resume") end
			if item.task then
				table.insert(items, "-")
				if reopen(item.status) then
					offer(words.reopen, "task-reopen")
				else
					offer(words.resolve, "task-resolve")
					offer(words.later, "task-later")
				end
				if item.status ~= "abandoned" and item.status ~= "completed" then offer(words.abandon, "task-abandon", true) end
			end
			if #items > 0 then table.insert(items, "-") end
			if canRetry(row) then offer(words.retry, "retry") end
		end
		if canTrack(row) then
			if row.supportsTasks then offer(words.track_actions, "track-actions") end
			offer(words.track_full, "track-full")
			if action == "track-menu" then
				if model.trackingMode == "full" then current = tostring(#items)
				elseif row.supportsTasks and model.trackingMode == "actions" then current = "1" end
			end
		end
		if action == "actions" then
			if row.group == "archived" then offer(labels.show, "show") else offer(labels.hide, "hide") end
			if row.tracking and not row.lifecycle then
				if row.exited then offer(labels.delete, "delete", true) else offer(labels.stop, "stop", true) end
			end
		end
	end
	ui.menu(key, items, { select = current })
end

local function back(ui: PaneUI)
	pushed, cursor = false, nil
	local item = if selected then entries[selected] else nil
	if item then
		if tasks then
			closed[item.group] = false
			if taskFilter ~= item.group then taskFilter = "" end
		elseif not indices[item.key] then
			filter = item.group
			runFilter, progressFilter, analysisFilter = "", "", ""
		end
	end
	draw(ui)
	reveal(ui, selected, true)
end

local function find(ui: PaneUI)
	searching, pushed = true, false
	draw(ui)
	ui.focus("board-search")
end

local function shortcut(ui: PaneUI, ev: PaneEvent)
	local act = ev.value
	local target = actions[ev.key] or actions[ev.target]
	local focused = if target and target.action == "open" then indices[target.id] else nil
	local pos = focused or (cursor and indices[cursor]) or (selected and indices[selected])
	if act == "find" then
		find(ui)
	elseif act == "escape" then
		if pushed then back(ui)
		else
			resetSearch(ui)
			draw(ui)
			reveal(ui, selected, false)
		end
	elseif act == "prev" or act == "next" then
		if #matches == 0 then return end
		local step = if act == "prev" then -1 else 1
		local nextIndex = if pos then math.clamp(pos + step, 1, #matches) elseif step < 0 then #matches else 1
		cursor, pushed = matches[nextIndex].key, false
		visible = math.max(visible, nextIndex)
		draw(ui, true)
		reveal(ui, cursor, ev.key ~= "board-search")
	elseif act == "jump" or act == "read" then
		local item = matches[pos or 1]
		if not item then return end
		local jump = jumpAction(item.row)
		if act == "jump" and jump then sendRow(ui, jump, item.row)
		else open(ui, item) end
	end
end

local function event(ui: PaneUI, ev: PaneEvent)
	if model.confirm then
		if ev.ev == "confirm" and ev.key == "confirm-" .. model.confirm.token then
			ui.send("board", ev.value, model.confirm.token)
		end
		return
	end
	if prefs.event(ui, ev) then return end
	if ev.ev == "shortcut" then
		shortcut(ui, ev)
		return
	elseif ev.key == "board-search" and ev.ev == "input" then
		query, cursor, visible, pushed = ev.value, nil, PAGE_SIZE, false
		draw(ui)
		if query == "" and selected and indices[selected] then reveal(ui, selected, false) else ui.scroll("board-scroller", 0, 0) end
		return
	end
	local choice: any = if ev.ev == "menu" and ev.key == menuKey then menuChoices[tonumber(ev.value) or 0]
		elseif ev.ev == "click" then actions[ev.key] else nil
	if not choice then return end
	local action, id = choice.action, choice.id
	local item = entries[id]
	if action == "go" or action == "wake" then
		-- Never reinterpret a click from a previous render or native menu as a wake.
		if not item or jumpAction(item.row) ~= action then return end
		if choice.payload then ui.send("board", action, choice.payload) else sendRow(ui, action, item.row) end
	elseif choice.payload then
		if item and item.row.lifecycle and action ~= "hide" and action ~= "show" and string.sub(action, 1, 5) ~= "task-" then return end
		ui.send("board", action, choice.payload)
	elseif action == "find" then
		find(ui)
	elseif action == "back" then
		back(ui)
	elseif action == "clear" or action == "reset" then
		if action == "reset" and query == "" then
			if tasks then taskFilter = "" else filter, runFilter, progressFilter, analysisFilter = "all", "", "", "" end
		end
		resetSearch(ui)
		draw(ui)
		reveal(ui, selected, false)
	elseif action == "view" then
		local mode = id == "tasks"
		if tasks ~= mode then
			if held then
				held = nil
				ui.send("board", "release", "")
			end
			tasks, selected, visible = mode, nil, PAGE_SIZE
			resetSearch(ui)
		end
		pushed = false
		draw(ui)
		ui.scroll("board-scroller", 0, 0)
	elseif action == "session" or action == "task" then
		if not item then return end
		tasks = action == "task"
		resetSearch(ui)
		if tasks then
			if taskFilter ~= item.group then taskFilter = "" end
			closed[item.group] = false
		else filter, runFilter, progressFilter, analysisFilter = if live(item.group) then "all" else item.group, "", "", "" end
		open(ui, item)
		reveal(ui, id, false)
	elseif action == "open" or action == "move" then
		if item then open(ui, item) end
	elseif action == "disclose" and item then
		expanded[id] = if expanded[id] then nil else item.row.nativeLease or ""
		sendRow(ui, if expanded[id] then "expand" else "collapse", item.row)
		draw(ui, true)
	elseif action == "column" then
		folded[id] = not folded[id]
		draw(ui, true)
	elseif action == "bucket" then
		if query ~= "" then return end
		closed[id] = not closed[id]
		draw(ui)
	elseif action == "next" then
		visible += PAGE_SIZE
		draw(ui, true)
	elseif action == "options" then
		menu(ui, ev.key, "model", "", tonumber(id))
	elseif ev.ev == "click" and (action == "model" or action == "sort-menu" or action == "groups" or action == "actions"
		or action == "track-menu" or action == "task-menu" or action == "run" or action == "progress" or action == "tracking") then
		menu(ui, ev.key, action, id)
	elseif action == "filter" or action == "task-filter" or action == "sort" or action == "run" or action == "progress" or action == "tracking" then
		if action == "task-filter" then
			taskFilter = id
			if id ~= "" then closed[id] = false end
			if selected and id ~= "" and entries[selected].group ~= id then selected, pushed = nil, false end
		elseif action == "filter" then
			if id ~= "all" and not groups[id] then return end
			filter = id
		elseif action == "run" then
			runFilter = id
			if id == "exited" and filter == "all" and groups.exited then filter = "exited"
			elseif id ~= "" and id ~= "exited" and filter == "exited" then filter = "all" end
		elseif action == "progress" then progressFilter = id
		elseif action == "tracking" then analysisFilter = id
		elseif tasks then taskSort = id
		else sessionSort = id end
		cursor, visible = nil, PAGE_SIZE
		draw(ui)
		if selected and indices[selected] then reveal(ui, selected, false) else ui.scroll("board-scroller", 0, 0) end
	elseif action == "fold" or action == "unfold" then
		if not groups[id] then return end
		groups[id].folded = action == "fold"
		draw(ui)
		ui.send("board", action, id)
	elseif action == "model" or action == "settings" or action == "update" then
		if action == "update" and (not model.offer or model.offer.busy) then return end
		ui.send("board", action, id)
	elseif item and item.task and string.sub(action, 1, 5) == "task-" then
		ui.send("board", action, item.row.id .. "\n" .. item.row.since .. "\n" .. item.task.id .. "\n" .. item.task.revision)
	elseif item and not item.row.lifecycle and (action == "resume" or action == "retry") then
		sendRow(ui, action, item.row)
	end
end

local function update(ui: PaneUI, data: any)
	local previous = model
	local old = if selected then entries[selected] else nil
	model, labels, words = data, data.labels, data.taskLabels
	table.clear(groups)
	for _, group in data.groups do groups[group.id] = table.clone(group) end
	if filter ~= "all" and not groups[filter] then filter = "all" end
	table.clear(entries)
	table.clear(coverage)
	for _, row in data.rows do
		if not names[row.id] then
			serial += 1
			names[row.id] = serial
		end
		indexRow(row)
	end
	for id, n in names do
		if not entries["s" .. n] then
			local keys = columnKeys[id]
			if keys then
				for _, key in keys do folded[key] = nil end
			end
			names[id], columnKeys[id], expanded["s" .. n] = nil, nil, nil
		end
	end
	local current = if selected then entries[selected] else nil
	if old and (not current or old.row.nativeLease ~= current.row.nativeLease) then
		selected, held, pushed = nil, nil, false
	elseif current and old and old.group ~= current.group then
		if tasks then closed[current.group] = false
		elseif filter == old.group and old.row.run == "done" then filter = current.group end
	end
	draw(ui)
	if not previous then
		ui.field("board-search", "")
		ui.bind("board-search", "input")
		ui.shortcut("board", "cmd+f", "find")
		ui.shortcut("board", "ctrl+f", "find")
		ui.shortcut("board", "escape", "escape")
		for _, key in { "board-search", "board-rows" } do
			ui.shortcut(key, "up", "prev")
			ui.shortcut(key, "down", "next")
			ui.shortcut(key, "cmd+enter", "read")
		end
		ui.shortcut("board-search", "enter", "jump")
	end
	prefs.update(ui, data.settings, data.settingsMode)
	local prior = if previous and previous.confirm then previous.confirm.token else nil
	local c = data.confirm
	if prior and (not c or c.token ~= prior) then ui.remove("confirm-" .. prior) end
	if c and c.token ~= prior then
		local key = "confirm-" .. c.token
		ui.el(key, "", "span")
		ui.confirm(key, { title = c.title, message = c.message, confirm = c.confirm, cancel = c.cancel, destructive = true, default = "cancel" })
	end
end

return { mount = update, update = update, event = function(ui: PaneUI, ev: PaneEvent)
	event(ui, ev)
	if held and (not selected or (not tasks and not pushed)) then
		held = nil
		ui.send("board", "release", "")
	end
end }
