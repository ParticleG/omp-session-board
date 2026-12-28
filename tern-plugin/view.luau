--!strict
-- The host owns grouping, timestamps, translation and which details are leased.
-- Never serialize a Session: it also holds resume arguments and private paths.
local board = require("./board")
local progress = require("./progress")
local config = require("./config")
local i18n = require("./i18n")
local release = require("./release")
local tasklabels = require("./tasklabels")

local view = {}

export type ViewState = {
	collapsed: { [string]: boolean },
	open: { [string]: boolean },
	initial: boolean?,
}

export type HeadInfo = {
	bundled: boolean,
	source: string,
	model: string,
	model_label: string,
	model_options: { { id: string, label: string, detail: string? } },
	notices: { string },
	offer: release.Offer?,
	home: string?,
	destination: ((board.Session) -> string?)?,
	wakeKey: ((board.Session) -> string?)?,
	now: number,
}

export type Confirm = {
	token: string, act: string, value: string, targets: { [string]: string }?,
	labels: () -> (string, string, string),
}

-- Bounds are bytes on the wire, not characters. Never split a UTF-8 sequence.
local function clip(text: string, limit: number): string
	if #text <= limit then return text end
	local boundary = utf8.offset(text, 0, limit - 2) :: number
	return string.sub(text, 1, boundary - 1) .. "…"
end

local function line(text: string, limit: number): string
	return board.plain(string.match(clip(text, limit), "^%s*([^\r\n]*)") or "")
end

-- Queryable previews, not raw transcript, command output, item lists or writer errors.
-- Give several columns a share even if the first summary is very long.
local function index(c: board.Card, info: HeadInfo): any
	local s = c.session
	local updated = s.ended or s.since_s or s.heartbeat or 0
	local first = c.tasks[1]
	local summary = if first and first.nativeKind and c.run ~= "waiting" and c.run ~= "failed"
		then line(if first.next ~= "" then first.next else first.title, 480)
		elseif s.semantic ~= nil or s.semantic_pending then ""
		else line(c.attention or s.message or "", 480)
	local tasks = {}
	for _, task in c.tasks do
		local changed = board.epoch(task.updatedAt)
		if changed then
			-- A resumed session may be newer than the reply it points to.
			updated = if task.nativeKind then changed else math.max(updated, changed)
		end
		table.insert(tasks, {
			id = task.id, title = clip(task.title, 512), status = task.status, owner = task.owner,
			next = clip(task.next, 480), revision = task.revision, manual = task.manual,
			nativeKind = task.nativeKind, historical = task.historical,
			updatedAt = task.updatedAt, age = if changed then i18n.ago(changed, info.now) else "",
		})
	end
	local more: { string } = {}
	if s.tracking then
		for _, col in s.columns do
			updated = math.max(updated, board.epoch(col.updatedAt) or 0)
			if col.method == "prompt" and col.text and col.text ~= "" and col.text ~= c.attention then
				if summary == "" and not col.attention and col.status == "fresh" then
					summary = line(col.text, 320)
				end
				if #more < 6 then
					local snippet = board.plain(clip(col.text, 240))
					if snippet ~= summary then table.insert(more, snippet) end
				end
			end
		end
	elseif summary == "" then
		summary = if s.omp_id then i18n.t("card.not_tracked") else i18n.t("card.not_omp")
	end
	local jump = not c.exited and (s.lifecycle == nil or s.lifecycle == "sleeping")
		and info.destination ~= nil and info.destination(s) ~= nil
	local wakeKey = if jump and s.lifecycle == "sleeping" and info.wakeKey then info.wakeKey(s) else nil
	return {
		id = s.id,
		since = s.since,
		group = c.group,
		run = c.run,
		lifecycle = s.lifecycle,
		analysis = c.analysis,
		checked = c.analysis == "analyzed" or s.has_recap ~= nil,
		semantic = s.semantic,
		semanticFailure = s.semantic_failure,
		semanticPending = s.semantic_pending,
		tasks = tasks,
		title = clip(s.title, 512),
		location = if s.location and not c.exited then clip(s.location, 1024) else nil,
		cwd = clip(s.cwd, 1024),
		path = clip(board.short_path(s.cwd, info.home), 1024),
		summary = summary,
		keywords = if #more > 0 then table.concat(more, "\n") else nil,
		updated = updated,
		age = if updated ~= 0 then i18n.ago(updated, info.now) else "",
		tracking = s.tracking,
		nativeLease = if s.tasks[1] and s.tasks[1].nativeKind then s.tasks[1].revision else nil,
		supportsTasks = s.tracking_mode ~= nil,
		omp = s.omp_id ~= nil,
		jump = jump and (s.lifecycle == nil or wakeKey ~= nil),
		wakeKey = wakeKey,
		exited = c.exited,
		restart = if not s.lifecycle and info.bundled and board.outdated(s, info.now) then i18n.t("card.restart_tooltip", {
			extension = board.build_label(s.backend_version, s.backend_commit),
			board = board.build_label(board.VERSION, board.COMMIT),
		}) else nil,
	}
end

local function writer(s: board.Session, now: number): string
	local preset = if s.preset_id then config.preset_name(s.preset_id, s.preset) else s.preset or i18n.t("card.preset")
	local state = i18n.t("card.writer_state", { state = s.writer_state })
	local retry = s.writer_retry_at
	if s.writer_state == "failed" and retry and not s.lifecycle and not board.exited(s, now) then
		local wait = retry - now
		state ..= " · " .. (if wait > 0 then i18n.t("card.retry_in", { age = i18n.age(wait, now) }) else i18n.t("card.retrying"))
	end
	return table.concat({ preset, i18n.t("card.turn", { count = s.turn }),
		i18n.t("card.writer") .. " " .. (s.writer_resolved or s.writer_model), state }, " · ")
end

local function column(col: board.Column, now: number, leaves: NativeLeaves, token: string): any
	local updated = board.epoch(col.updatedAt)
	local meta = i18n.t("card.column_status", { status = col.status })
	if updated then
		meta = i18n.t("card.column_meta", { status = meta, age = i18n.age(math.max(0, now - updated), now) })
	end
	local result: any = {
		id = col.id,
		label = config.column_name(col.id, col.label),
		icon = if table.find(config.ICONS, col.icon) then col.icon else "note",
		status = col.status,
		meta = meta,
		origin = i18n.t("card.column_origin", {
			method = i18n.t("methods." .. col.method .. ".label", { default = col.method }),
			source = i18n.t("sources." .. col.source .. ".label", { default = col.source }),
		}),
		height = col.height,
		error = if col.error then line(col.error, 1024) else nil,
	}
	if col.items and #col.items > 0 then
		local items = {}
		for _, item in col.items do
			local when = board.epoch(item.at)
			table.insert(items, { text = clip(item.text, 16384), detail = item.detail or (if when then i18n.ago(when, now) else nil) })
		end
		result.items = items
	elseif col.text and col.text ~= "" then
		-- Tern's native inline leaf ceiling is 256 KiB, including the ellipsis.
		local body = clip(col.text, 262144)
		if col.method == "command" then
			leaves[token] = { kind = "code", text = body, lang = "text" }
		else
			leaves[token] = { kind = "markdown", text = board.markdown(body) }
		end
		result.leaf = token
	elseif col.status == "pending" then
		result.empty = if col.method == "prompt" then i18n.t("card.waiting_writer") else i18n.t("card.not_read")
	else
		result.empty = "—"
	end
	return result
end

local function detail(c: board.Card, now: number, leaves: NativeLeaves?, prefix: string, previewTask: any?): any
	local s = c.session
	local columns = {}
	local messages = s.message_count
	local git: number? = nil
	if s.tracking then
		for n, col in s.columns do
			-- A missing source (including a failed git read) is not a zero.
			-- Multiple raw views of one source can have different item limits.
			if col.method == "raw" and col.status == "fresh" and col.items then
				if col.source == "git" then
					git = math.max(git or 0, #col.items)
				elseif col.source == "user_messages" and not s.message_count then
					messages = math.max(messages or 0, #col.items)
				end
			end
			if not leaves then continue end
			local projected = column(col, now, leaves, prefix .. "c" .. n)
			if col.attention and col.status == "fresh" and c.ask and c.attention == col.text and not c.exited then
				projected.highlight = true
				table.insert(columns, 1, projected)
			else
				table.insert(columns, projected)
			end
		end
	end
	return {
		title = s.title,
		cwd = s.cwd,
		message = if not leaves or s.semantic ~= nil or s.semantic_pending or (c.tasks[1] and c.tasks[1].nativeKind) then nil
			elseif not c.exited and s.activity == "waiting" then c.attention else s.message,
		tasks = if leaves then c.tasks else { previewTask },
		messageCount = messages,
		gitCount = git,
		firstAnalysis = s.first_analysis,
		trackingMode = s.tracking_mode or (if s.tracking then "full" else "basic"),
		writer = if s.tracking then writer(s, now) else nil,
		writerModel = if s.tracking then s.writer_resolved or s.writer_model else nil,
		error = if leaves and s.tracking then s.writer_error else nil,
		columns = columns,
	}
end

-- Translate on the host, including when the board's language overrides Tern's.
local function labels(): { [string]: string }
	return {
		name = i18n.t("manifest.name"),
		settings = i18n.t("browser.settings"),
		model = i18n.t("head.writer_model"),
		update = i18n.t("head.update"),
		search = i18n.t("browser.search"),
		clear = i18n.t("browser.clear"),
		all = i18n.t("browser.all"),
		short = i18n.t("browser.short"),
		more = i18n.t("browser.more"),
		recent = i18n.t("browser.recent"),
		alpha = i18n.t("browser.alpha"),
		fold = i18n.t("browser.fold"),
		unfold = i18n.t("browser.unfold"),
		results = i18n.t("browser.results"),
		keys = i18n.t("browser.keys"),
		wakeKeys = i18n.t("browser.wake_keys"),
		readKeys = i18n.t("browser.read_keys"),
		back = i18n.t("browser.back"),
		select = i18n.t("browser.select"),
		loading = i18n.t("browser.loading"),
		noResults = i18n.t("browser.no_results"),
		noGroup = i18n.t("browser.no_group"),
		empty = i18n.t("view.empty_title"),
		setup = i18n.t("view.empty_body"),
		restart = i18n.t("card.restart"),
		tracked = i18n.t("browser.tracked"),
		untracked = i18n.t("card.not_tracked"),
		other = i18n.t("card.not_omp"),
		go = i18n.t("browser.go"),
		wake = i18n.t("browser.wake"),
		sleeping = i18n.t("browser.sleeping"),
		waking = i18n.t("browser.waking"),
		unknown = i18n.t("browser.unknown_lifecycle"),
		resume = i18n.t("browser.resume"),
		track = i18n.t("card.track"),
		stop = i18n.t("confirm.stop"),
		delete = i18n.t("confirm.delete"),
		hide = i18n.t("browser.hide"),
		show = i18n.t("browser.show"),
	}
end

function view.main(model: board.Model, info: HeadInfo, vs: ViewState, settings: board.Settings): any
	local groups, rows = {}, {}
	local leaves: NativeLeaves = {}
	local open = 0
	local first: board.Card? = nil
	local preview: any = nil
	for _, g in model.groups do
		if g.id == "exited" and not settings.keep_exited then continue end
		table.insert(groups, { id = g.id, title = g.title, folded = vs.collapsed[g.id] == true })
		for _, c in g.cards do
			local row = index(c, info)
			-- Bundle mount, update and timers cannot send service events. Ship
			-- one initial task, not its raw columns or the session transcript.
			if vs.initial and not c.exited and c.group ~= "archived" and c.tasks[1]
				and (not first or progress.before(c.tasks[1], first.tasks[1])) then
				first, preview = c, row
			end
			if vs.open[c.session.id] == true then
				open += 1
				row.detail = detail(c, info.now, leaves, "s" .. open)
			end
			table.insert(rows, row)
		end
	end
	if first then
		preview.initial = true
		if not preview.detail then
			-- A local hint has no Writer evidence. Only an explicit lease may
			-- disclose the OMP recap or suggestion, including after a mark.
			local task = first.tasks[1]
			preview.preview = detail(first, info.now, nil, "", if task.nativeKind then preview.tasks[1] else task)
		end
	end
	return {
		source = info.source,
		version = board.VERSION,
		labels = labels(),
		taskLabels = tasklabels.all(),
		analyzed = model.counts.analyzed,
		semantic = model.counts.semantic,
		eligible = model.counts.eligible,
		semanticPending = model.counts.semanticPending,
		semanticFailed = model.counts.semanticFailed,
		semanticNotice = if model.counts.semanticFailed > 0 then i18n.t(
			if model.counts.quota == model.counts.semanticFailed then "widget.quota" else "widget.fallback",
			{ count = model.counts.semanticFailed }) else nil,
		action = model.counts.action,
		follow = model.counts.follow,
		total = model.total - model.counts.exited - model.counts.archived,
		model = info.model,
		modelLabel = info.model_label,
		options = info.model_options,
		offer = info.offer,
		notices = info.notices,
		groups = groups,
		rows = rows,
		nativeLeaves = if next(leaves) then leaves else nil,
	}
end

function view.title(model: board.Model): string
	if model.counts.action > 0 then
		return i18n.t("view.need_you", { count = model.counts.action })
	elseif model.counts["continue"] > 0 then
		return i18n.t("view.unfinished", { count = model.counts["continue"] })
	elseif model.counts.follow > 0 then
		return i18n.t("view.follows", { count = model.counts.follow })
	end
	return i18n.t("view.working", { count = model.counts.working })
end

return view
