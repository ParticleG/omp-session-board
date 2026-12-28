--!strict
-- One classic projection per Host. The Window combines only these fields.
local agents = require("./agents")
local board = require("./board")
local i18n = require("./i18n")
local summary = { VERSION = "classic/2", PAGE = 4 }

export type Source = {
	id: number, name: string, here: boolean, address: string?, connection: string,
	epoch: string, data: board.WidgetData?, status: string,
	route: string?, encoded: string?, pending: boolean, retryAt: number,
}

-- Shortcuts expect a preference string. Older interactive cards explicitly
-- request a session list; routed cards always need the same draft exclusions.
function summary.open_how(request: any, how: string, route: string?, editing: () -> { number }): any
	if not route and request.list ~= true then return how end
	return { route = route, how = how, editing = editing() }
end

local function text(value: any): boolean
	return type(value) == "string" and value ~= "" and (utf8.len(value) or math.huge) <= 200
end

-- Only actionable hints have previews. Passive assessments and dismissed
-- answers stay on Done/Idle without attaching hint metadata to those rows.
local HINT_KINDS: { [string]: boolean } = { reply = true, choice = true, check = true, resume = true, next = true }
local HINT_SOURCES: { [string]: boolean } = { source = true, earlier = true, model_source = true, model_earlier = true }

-- Validate the complete projection before it can affect other Hosts' totals
-- or turn into buttons. Empty rows can arrive as either [] or {}.
function summary.valid(data: any): boolean
	if type(data) ~= "table" or type(data.counts) ~= "table" or type(data.rows) ~= "table"
		or #data.rows > board.PREVIEWS or data.counts.archived ~= nil or (data.source ~= nil and not text(data.source)) then return false end
	local index = 1
	for _, group in board.GROUPS do
		if group.id == "archived" then break end
		local count = data.counts[group.id]
		-- Earlier classic/2 Hosts have no follow-up group.
		if group.id == "follow" and count == nil then continue end
		if type(count) ~= "number" or count < 0 or count % 1 ~= 0 then return false end
		if group.id == "idle" or group.id == "exited" then continue end
		local start = index
		while index <= #data.rows do
			local row = data.rows[index]
			if type(row) ~= "table" then return false end
			if row.group ~= group.id then break end
			if not text(row.title) or (row.age ~= nil and not text(row.age)) or (row.reason ~= nil and not text(row.reason))
				or (row.location ~= nil and not text(row.location)) then return false end
			if group.id == "follow" then
				if not HINT_KINDS[row.hint_kind] or not HINT_SOURCES[row.hint_source] or not row.age or not row.reason then return false end
			elseif row.hint_kind ~= nil or row.hint_source ~= nil then
				return false
			end
			if row.key ~= nil or row.id ~= nil then
				if type(row.id) ~= "string" or #row.id > 64 or not string.match(row.id, "^%x[%x%-]*$")
					or type(row.key) ~= "string" or #row.key ~= 64 or not string.match(row.key, "^%x+$") then return false end
			end
			index += 1
		end
		if index - start > count then return false end
	end
	for i in data.rows do
		if type(i) ~= "number" or i < 1 or i >= index or i % 1 ~= 0 then return false end
	end
	return index == #data.rows + 1
end

-- Two fixed lines per Host and at most four per preview (heading, title,
-- location, reason). Deal slots round-robin, then draw each Host together.
function summary.aggregate(sources: { Source }, page: number): WidgetView
	local sums: { [string]: number } = {}
	for _, group in board.GROUPS do
		if group.id ~= "archived" then sums[group.id] = 0 end
	end
	local limited = false
	for _, s in sources do
		local data = s.data
		if not data then limited = true; continue end
		for id, n in sums do sums[id] = n + (data.counts[id] or 0) end
	end
	local counts = board.summary({ counts = sums }, nil)
	local card: { WidgetCardRow } = {}
	local first = (page - 1) * summary.PAGE + 1
	local last = math.min(#sources, first + summary.PAGE - 1)
	if #sources > summary.PAGE then
		table.insert(card, {
			id = "page:" .. page, text = i18n.t("widget.page", { page = page, total = math.ceil(#sources / summary.PAGE) }),
			actions = { { id = "next", label = i18n.t("widget.next_hosts") } },
		})
	end
	local slots = math.min(board.PREVIEWS, math.floor((32 - #card - 2 * (last - first + 1)) / 4))
	local shown: { [number]: number } = {}
	for round = 1, board.PREVIEWS do
		for i = first, last do
			local data = sources[i].data
			if data and #data.rows >= round then
				shown[i] = round
				slots -= 1
				if slots == 0 then break end
			end
		end
		if slots == 0 then break end
	end
	local combined = #sources > 1
	for i = first, last do
		local s = sources[i]
		local data = s.data
		local label = i18n.t(if s.here then "widget.local_host" else "widget.remote_host")
		local name = if s.here and data and data.source then data.source else agents.preview(s.name) or label
		table.insert(card, { id = "host-" .. s.epoch, heading = true, text = name, label = label })
		local info: WidgetCardRow = { id = s.epoch, tone = "muted" }
		local hidden = 0
		if data then
			local total = 0
			for _, group in board.GROUPS do
				if group.id ~= "archived" then total += data.counts[group.id] or 0 end
			end
			info.text = if total == 0 then i18n.t("widget.empty") else i18n.t("widget.total", { count = total })
			if combined then hidden = total - (shown[i] or 0) end
		else
			info.text = i18n.t("widget." .. s.status)
		end
		if s.connection == "connected" then
			info.actions = { { id = "open", label = if hidden > 0 then i18n.t("widget.more", { count = hidden }) else i18n.t("widget.open") } }
		end
		table.insert(card, info)
		if data then board.widget_rows(card, data, shown[i] or 0, combined, nil, s.epoch) end
	end
	local caption = counts.text
	if limited then
		local status = i18n.t("widget." .. (if combined then "limited" else sources[1].status))
		caption = if caption == "" then status else caption .. " · " .. status
	end
	return { text = caption, tone = counts.tone, card = card }
end

return summary
