--!strict
-- A single Host projection feeds both native widget providers. Never send a
-- path, a pane handle, full columns or a transcript to a toolbar client.
local board = require("./board")
local i18n = require("./i18n")

local summary = {}
local ORDER = { "failed", "need", "decide", "act", "review", "continue", "follow", "working", "done", "sessions" }
local SECTION = { need = "action", decide = "action", act = "action", review = "action" }
local TONES = { failed = "error", need = "warn", decide = "warn", act = "warn", review = "warn", ["continue"] = "muted", follow = "warn", working = "accent", done = "ok", sessions = "muted" }
local LIFECYCLE = { sleeping = "browser.sleeping", waking = "browser.waking", unknown = "browser.unknown_lifecycle" }
local PREVIEWS = 6

local function clip(text: string, limit: number): string
	local stop = utf8.offset(text, limit + 1)
	if stop and stop <= #text then
		return string.sub(text, 1, (utf8.offset(text, limit) :: number) - 1) .. "…"
	end
	return text
end

local function line(text: string?, fallback: string, limit: number): string
	local first = text and string.match(text, "^%s*([^\r\n]+)")
	return if first and string.find(first, "%S") then clip(first, limit) else fallback
end

local function preview(card: board.Card): (string?, string?)
	local s = card.session
	-- The runtime's last message may be a private answer, not a task reason.
	if card.run == "failed" then return "failed", i18n.t("widget.check_error") end
	if card.run == "waiting" then return "need", s.question or card.attention end
	local unfinished: string? = nil
	for _, task in card.tasks do
		local kind = task.status
		if kind == "decide" or kind == "act" or kind == "review" then
			return kind, if task.next ~= "" then task.next else task.title
		elseif not unfinished and kind == "continue" then
			unfinished = if task.next ~= "" then task.next
				elseif task.nativeKind and task.manual then i18n.t("task_ui.manual") else task.title
		end
	end
	if card.run == "working" then return "working", nil end
	if unfinished then return "continue", unfinished end
	if card.group == "follow" then return "follow", card.attention end
	if card.run == "done" then return "done", nil end
	if s.lifecycle then return "sessions", nil end
	return nil, nil
end

function summary.build(model: board.Model, now: number, source: string, partial: boolean): any
	local buckets: { [string]: { any } } = {}
	local counts: { [string]: number } = {}
	for _, id in ORDER do buckets[id], counts[id] = {}, 0 end
	local total, untracked = 0, 0
	for _, group in model.groups do
		if group.id == "exited" or group.id == "archived" then continue end
		for _, card in group.cards do
			total += 1
			if not card.session.tracking then untracked += 1 end
			local kind, reason = preview(card)
			if not kind then continue end
			counts[kind] += 1
			if counts[kind] <= PREVIEWS then
				table.insert(buckets[kind], { card = card, reason = reason })
			end
		end
	end
	-- At most one preview per session. Counts above are deliberately not the
	-- toolbar totals: an outstanding decision can coexist with a running turn.
	local rows: { any } = {}
	local sections: { any } = {}
	-- A flood of approvals must not crowd the last decision or handoff
	-- out of the card. Working and new replies use the remaining space.
	local reserved = 0
	for _, kind in ORDER do
		if kind == "done" or (kind == "working" and counts.follow == 0) then break end
		if counts[kind] > 0 then reserved = math.min(PREVIEWS, reserved + 1) end
	end
	for _, kind in ORDER do
		if counts[kind] == 0 then continue end
		-- Only use spare preview slots for sessions without a task or a reply.
		if kind == "sessions" and #rows == PREVIEWS then break end
		if reserved > 0 then reserved -= 1 end
		local id = SECTION[kind] or kind
		local section = sections[#sections]
		if not section or section.id ~= id then
			section = { id = id, count = 0, shown = 0 }
			table.insert(sections, section)
		end
		section.count += counts[kind]
		for _, item in buckets[kind] do
			if #rows >= PREVIEWS - reserved then break end
			local s: board.Session = item.card.session
			local when = s.since_s or s.heartbeat
			local sleeping = s.lifecycle == "sleeping" and s.pane ~= nil
			local canGo = (s.lifecycle == nil or sleeping) and s.omp_id ~= nil and s.location ~= nil
				and s.since ~= "" and #s.since <= 48 and #s.id <= 61
			local status = if kind == "sessions" then ""
				elseif kind == "review" or kind == "continue" then i18n.t("widget." .. kind) else i18n.t("groups." .. kind .. ".title")
			local task = if kind == "follow" or (s.semantic and (kind == "act" or kind == "continue")) then item.card.tasks[1] else nil
			if task then
				when = board.epoch(task.updatedAt) or when
				if kind == "follow" then status = task.title
				elseif kind == "act" then status = i18n.t("task_ui.mine") end
			end
			if s.lifecycle then
				local state = i18n.t(LIFECYCLE[s.lifecycle])
				status = if kind == "sessions" then state else clip(state .. " · " .. status, 200)
			end
			local stale = item.card.analysis == "stale" or item.card.analysis == "failed"
			table.insert(rows, {
				id = if canGo then s.id else nil, since = if canGo then s.since else nil,
				group = kind, go = canGo, wake = if canGo and sleeping then true else nil, status = status,
				historical = if task then task.historical else nil,
				semantic = if task then s.semantic else nil,
				resume = if task then task.nativeKind == "resume" else nil,
				title = line(s.title, status, 80),
				location = if s.location then clip(s.location, 160) else nil,
				reason = board.plain(line(item.reason, status, 160)),
				stale = stale and (id == "action" or id == "continue"),
				age = if when then i18n.ago(when, now) else "—",
			})
			section.shown += 1
		end
	end
	return {
		source = clip(source, 64), partial = partial, total = total,
		action = model.counts.action, need = model.counts.need, analyzed = model.counts.analyzed, untracked = untracked,
		follow = counts.follow, recaps = model.counts.recaps, eligible = model.counts.eligible,
		semantic = model.counts.semantic, semanticFailed = model.counts.semanticFailed, semanticPending = model.counts.semanticPending,
		failed = model.counts.failed, working = model.counts.working, unfinished = counts["continue"],
		sections = sections, rows = rows,
	}
end

local function compactText(data: any, remote: boolean): string
	local compact: { string } = {}
	if remote then table.insert(compact, clip(if data.source ~= "" then data.source else i18n.t("widget.local_host"), 16)) end
	if data.action > 0 then table.insert(compact, i18n.t("widget.actions", { count = data.action })) end
	if data.failed > 0 then table.insert(compact, i18n.t("widget.failures", { count = data.failed })) end
	if (data.unfinished or 0) > 0 then table.insert(compact, i18n.t("widget.unfinished", { count = data.unfinished })) end
	if (data.follow or 0) > 0 then table.insert(compact, i18n.t("widget.follows", { count = data.follow })) end
	if data.working > 0 then table.insert(compact, i18n.t("widget.running", { count = data.working })) end
	if data.partial then table.insert(compact, i18n.t("widget.limited")) end
	return table.concat(compact, " · ")
end

local function tone(data: any): string
	return if data.failed > 0 then "error" elseif data.action > 0 then "warn"
		elseif data.working > 0 or data.follow > 0 or data.unfinished > 0 then "accent" else "muted"
end

local function groupTitle(id: string): string
	if id == "sessions" then return i18n.t("task_ui.sessions") end
	return if id == "action" or id == "continue" or id == "follow" then i18n.t("widget." .. id)
		else i18n.t("groups." .. id .. ".title")
end

local function appendEntry(card: { WidgetCardRow }, row: any, index: number, epoch: string?, jumping: string?)
	local short = row.group == "working" or row.group == "done"
	local entry: WidgetCardRow = {
		text = row.title, tone = if row.resume then "muted" else TONES[row.group],
		label = if short then row.age else row.status,
	}
	if epoch and row.key and #epoch + 1 + #row.id <= 64 then
		local pending = jumping == row.id
		entry.id = epoch .. ":" .. row.id
		entry.actions = { {
			id = row.key, selected = pending,
			label = if row.wake then i18n.t(if pending then "browser.waking" else "browser.wake")
				else i18n.t(if pending then "widget.locating" else "widget.go"),
		} }
	end
	table.insert(card, entry)
	local origin = if row.historical then i18n.t("task_ui.follow_history") elseif row.stale then i18n.t("widget.stale") else nil
	if row.semantic then
		origin = i18n.t("task_ui.semantic") .. (if origin then " · " .. origin else "")
	end
	if row.location or origin then
		table.insert(card, { id = "place-" .. index, label = origin, text = row.location or row.age })
	end
	if not short and row.reason ~= row.status then
		table.insert(card, { id = "reason-" .. index, text = row.reason, tone = "muted" })
	end
end

-- A Host-only provider must always name its data source.
function summary.native(data: any, epoch: string?, localHost: boolean?, jumping: string?): WidgetView
	local source = if data.source ~= "" then data.source else i18n.t("widget.local_host")
	local recaps = (data.recaps or 0) > 0
	local semantic = (data.semantic or 0) + (data.semanticPending or 0) + (data.semanticFailed or 0) > 0
	local writer = i18n.t("widget.coverage", { count = data.analyzed, total = data.total })
	local card: { WidgetCardRow } = { {
		heading = true, text = source,
		label = if semantic then i18n.t("widget.semantic", { count = data.semantic, total = data.eligible })
			elseif recaps then i18n.t("widget.native", { count = data.recaps, total = data.eligible }) else writer,
		meter = if semantic then data.semantic / data.eligible elseif recaps then data.recaps / data.eligible
			elseif data.total > 0 then data.analyzed / data.total else nil,
	} }
	if semantic then
		local coverage = if recaps then i18n.t("widget.native", { count = data.recaps, total = data.eligible }) .. " · " .. writer else writer
		table.insert(card, { text = coverage, tone = "muted" })
		if data.semanticPending > 0 then
			table.insert(card, { text = i18n.t("widget.pending", { count = data.semanticPending }), tone = "muted" })
		end
		if data.semanticFailed > 0 then
			table.insert(card, { text = i18n.t("widget.fallback", { count = data.semanticFailed }), tone = "warn" })
		end
	end
	if data.partial then
		table.insert(card, { text = i18n.t("widget.partial"), tone = "warn" })
	elseif data.total == 0 then
		table.insert(card, { text = i18n.t("widget.empty"), tone = "muted" })
	elseif data.analyzed == data.total and data.action == 0 and data.failed == 0 and data.unfinished == 0 then
		table.insert(card, { text = i18n.t("widget.clear"), tone = "muted" })
	end
	local index = 0
	for _, section in data.sections do
		local title = groupTitle(section.id)
		-- Keep overflow in the heading, even for a group with no preview slots.
		-- Six groups + six three-line previews + source, notice and footer fit Tern's 32 rows.
		local heading: WidgetCardRow = {
			id = "group-" .. section.id, heading = true, text = title, label = i18n.t("widget.total", { count = section.count }),
		}
		local hidden = section.count - section.shown
		if hidden > 0 then
			if epoch then
				heading.id = "group-" .. section.id .. ":" .. epoch
				heading.actions = { { id = "open", label = i18n.t("widget.more", { count = hidden }) } }
			else
				heading.label = i18n.t("widget.preview", { total = section.count, hidden = hidden })
			end
		end
		table.insert(card, heading)
		for _ = 1, section.shown do
			index += 1
			appendEntry(card, data.rows[index], index, epoch, jumping)
		end
	end
	local tail: WidgetCardRow = {
		text = if semantic then i18n.t("widget.total", { count = data.total }) elseif recaps then writer
			elseif data.untracked > 0 then i18n.t("widget.untracked", { count = data.untracked }) else i18n.t("widget.total", { count = data.total }),
		tone = "muted",
	}
	if epoch then
		tail.id = epoch
		tail.actions = { { id = "open", label = i18n.t("widget.open") } }
	else
		tail.text = i18n.t("widget.native_hint")
	end
	table.insert(card, tail)
	return {
		icon = "kanban", text = compactText(data, not localHost), card = card, tone = tone(data),
		command = if epoch then "plugin.session-board.open" else nil,
	}
end

export type Source = {
	id: number, name: string, here: boolean, address: string?, connection: string,
	epoch: string, data: any, status: string, jumping: string?,
	route: string?, encoded: string?, pending: boolean, retryAt: number,
}

-- Two fixed lines per host, then up to four lines per preview (group, title,
-- location and reason). Allocate before rendering so each host can be read as
-- a unit and even the last host has a way to open its own board.
summary.PAGE = 4
function summary.aggregate(sources: { Source }, page: number): WidgetView
	local only = sources[1]
	if #sources == 1 and only.data then
		return summary.native(only.data, only.epoch, only.here, only.jumping)
	end
	local sums = { action = 0, failed = 0, working = 0, follow = 0, unfinished = 0 }
	local partial = false
	for _, host in sources do
		local d = host.data
		if d then
			for k, n in sums do sums[k] = n + d[k] end
		end
		if not d or d.partial then partial = true end
	end
	local card: { WidgetCardRow } = {}
	local first = (page - 1) * summary.PAGE + 1
	local last = math.min(#sources, first + summary.PAGE - 1)
	if #sources > summary.PAGE then
		table.insert(card, {
			id = "page:" .. page, text = i18n.t("widget.page", { page = page, total = math.ceil(#sources / summary.PAGE) }),
			actions = { { id = "next", label = i18n.t("widget.next_hosts") } },
		})
	end
	local slots = math.min(PREVIEWS, math.floor((32 - #card - 2 * (last - first + 1)) / 4))
	local shown: { [number]: number } = {}
	for round = 1, PREVIEWS do
		for i = first, last do
			local data = sources[i].data
			if slots > 0 and data and #data.rows >= round then
				shown[i] = round
				slots -= 1
			end
		end
		if slots == 0 then break end
	end
	local index = 0
	for i = first, last do
		local host = sources[i]
		local data = host.data
		local name = if data then data.source else host.name
		local heading: WidgetCardRow = {
			id = "host-" .. host.epoch, heading = true,
			text = if name ~= "" then clip(name, 64) else i18n.t("widget.local_host"),
			label = i18n.t(if host.here then "widget.local_host" else "widget.remote_host"),
		}
		table.insert(card, heading)
		if not data then
			table.insert(card, { text = i18n.t("widget." .. host.status), tone = "muted" })
			continue
		end
		local remaining = shown[i] or 0
		local hidden = -remaining
		for _, section in data.sections do hidden += section.count end
		local total = i18n.t("widget.total", { count = data.total })
		local details = if data.partial then i18n.t("widget.limited") else i18n.t("widget.coverage", { count = data.analyzed, total = data.total })
		if (data.semantic or 0) > 0 then
			details = i18n.t("widget.semantic", { count = data.semantic, total = data.eligible })
				.. (if data.partial then " · " .. i18n.t("widget.limited") else "")
		end
		table.insert(card, {
			id = host.epoch, text = total .. " · " .. details, tone = if data.partial then "warn" else "muted",
			actions = { { id = "open", label = if hidden > 0 then i18n.t("widget.more", { count = hidden }) else i18n.t("widget.open") } },
		})
		local offset = 0
		for _, section in data.sections do
			if remaining == 0 then break end
			local n = math.min(remaining, section.shown)
			if n > 0 then
				table.insert(card, {
					id = "group-" .. section.id .. ":" .. host.epoch, heading = true,
					text = groupTitle(section.id), label = i18n.t("widget.total", { count = section.count }),
				})
				for r = 1, n do
					index += 1
					appendEntry(card, data.rows[offset + r], index, host.epoch, host.jumping)
				end
				remaining -= n
			end
			offset += section.shown
		end
	end
	local text = compactText({ action = sums.action, failed = sums.failed, working = sums.working,
		follow = sums.follow, unfinished = sums.unfinished, partial = partial }, false)
	if #sources == 1 and not only.data then text = clip(only.name, 16) .. " · " .. i18n.t("widget." .. only.status) end
	return { icon = "kanban", text = text, card = card, tone = tone(sums), command = "plugin.session-board.open" }
end

return summary
