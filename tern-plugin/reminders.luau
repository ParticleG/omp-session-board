--!strict
-- Observe all actionable tasks on the Host, including ones below the preview.
-- A poll reserves delivery; only a Window still showing this Host may ack it.
local board = require("./board")
local reminders = {}

type Notice = { id: string, title: string, body: string, status: string, at: number }
type Entry = { signature: string, notice: Notice?, claim: string?, expires: number?, deferred: boolean? }
export type State = { known: { [string]: Entry }?, foreground: boolean, background: boolean }

function reminders.new(): State
	return { foreground = false, background = false }
end

local function compact(text: string, length: number): string
	local line = string.gsub(text, "%s+", " ")
	local stop = utf8.offset(line, length + 1)
	return board.plain(if stop and stop <= #line then string.sub(line, 1, stop - 1) .. "…" else line)
end

function reminders.observe(state: State, model: board.Model, now: number, foreground: boolean, background: boolean, unreadable: { [string]: boolean }?)
	state.foreground, state.background = foreground, background
	if not foreground and not background then
		state.known = nil
		return
	end
	local previous = state.known
	local known: { [string]: Entry } = {}
	local uncertain = unreadable
	for _, group in model.groups do
		if group.id == "archived" or group.id == "exited" then continue end
		for _, card in group.cards do
			local session = card.session
			if not session.tracking then continue end
			-- Legacy columns temporarily disappear while their Writer runs.
			-- Never forget a signature or announce stale data during that gap.
			if #card.tasks == 0 and card.analysis ~= "analyzed" and card.analysis ~= "pending" then
				if uncertain then uncertain[session.id] = true else uncertain = { [session.id] = true } end
			end
			for _, task in card.tasks do
				local kind = task.status
				if kind ~= "decide" and kind ~= "act" and kind ~= "review" then continue end
				local id = session.id .. "/" .. task.id
				local body = if task.next ~= "" then task.next else task.title
				local signature = kind .. ":" .. string.gsub(body, "%s+", " ")
				local old = previous and previous[id]
				local entry: Entry = if old and old.signature == signature then old else { signature = signature }
				local blocked = card.run == "waiting" or card.analysis ~= "analyzed"
				-- Baseline on activation; defer genuinely new actions during native dialogs.
				if previous and entry ~= old then
					entry.notice = { id = id, title = compact(session.title, 70), body = compact(body, 160), status = kind :: string, at = now }
				end
				if entry.deferred and not blocked and entry.notice then entry.notice.at = now end
				entry.deferred = blocked
				known[id] = entry
			end
		end
	end
	if uncertain and previous then
		for id, entry in previous do
			local session, task = string.match(id, "^([^/]+)/(.+)$")
			if session and task and not known[id] and uncertain[session] then
				entry.deferred = true
				known[id] = entry
			end
		end
	end
	state.known = known
end

function reminders.ack(state: State, claim: string)
	if not state.known then return end
	for _, entry in state.known do
		if entry.claim == claim then entry.notice, entry.claim, entry.expires = nil, nil, nil end
	end
end

-- A lost response, closed Window or Host switch cannot consume the inbox.
function reminders.take(state: State, now: number, claim: string): any
	local active: { [string]: boolean } = {}
	local notices: { Notice } = {}
	if state.known then
		for id, entry in state.known do
			if state.background then active[id] = true end
			local notice = entry.notice
			if not notice or entry.deferred then continue end
			if now - notice.at > 60 or now < notice.at then
				entry.notice = nil
			elseif not entry.expires or now >= entry.expires then
				entry.claim, entry.expires = claim, now + 5
				table.insert(notices, notice)
			end
		end
	end
	return { foreground = state.foreground, background = state.background, active = active,
		notices = notices, claim = if #notices > 0 then claim else nil }
end

return reminders
