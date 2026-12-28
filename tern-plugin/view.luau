--!strict
-- The board page: a head that stays put (agent count, a proportion bar, a
-- legend that jumps to its group, the writer model, settings) over the
-- groups of session cards, which scroll. Built from Tern's own kinds.

local board = require("./board")
local config = require("./config")
local i18n = require("./i18n")
local release = require("./release")

local ui = tern.ui

local view = {}

export type ViewState = {
	collapsed: { [string]: boolean },
	open: { [string]: boolean },
	model_menu: boolean,
}

export type HeadInfo = {
	model: string,
	model_label: string,
	model_options: { { id: string, label: string, detail: string? } },
	wide: boolean,
	-- What the board says under the legend: missing agents, sessions to restart, setup problems.
	notices: { string },
	-- An update to install, or the one being installed.
	offer: release.Offer?,
	bundled: boolean,
	home: string?,
	now: number,
}

-- Resolve the labels during rendering so even an open dialog follows a locale change.
export type Confirm = { act: string, value: string, labels: () -> (string, string, string) }

local function node(kind: string, props: { [string]: any }, children: { Node }?): Node
	return ui.node(kind, props, children)
end

local function with(n: Node, props: { [string]: any }): Node
	local p: { [string]: any } = n.p or {}
	for k, v in props do
		p[k] = v
	end
	n.p = p
	return n
end

local function text(spans: any, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.spans = if type(spans) == "string" then { ui.span(spans) } else spans
	return node("text", p)
end

local function first_line(s: string, max: number): string
	local line = string.match(s, "^%s*([^\n]*)") or s
	if #line > max then
		line = string.sub(line, 1, max) .. "…"
	end
	return line
end

-- ---- head ----

local function legend(model: board.Model, info: HeadInfo): Node
	local entries: { Node } = {}
	for _, g in model.groups do
		local n = model.counts[g.id]
		if n > 0 or g.id == "need" or g.id == "decide" or g.id == "act" or g.id == "working" or g.id == "done" or g.id == "idle" then
			local spans = { ui.span("● ", g.token), ui.span(i18n.number(n), "strong") }
			if info.wide then
				table.insert(spans, ui.span(" " .. g.label, "muted"))
			end
			table.insert(entries, text(spans, {
				key = "lg-" .. g.id,
				wrap = "none",
				title = i18n.t("head.show_group", { count = n, group = g.label }),
				actions = { click = "jump=" .. g.id },
			}))
		end
	end
	return node("row", { key = "legend", gap = "md", wrap = true }, entries)
end

local function bar(model: board.Model): Node
	local parts = {}
	local shown = 0
	for _, g in model.groups do
		if g.id ~= "archived" then
			shown += model.counts[g.id]
		end
	end
	for _, g in model.groups do
		if g.id ~= "archived" and model.counts[g.id] > 0 then
			table.insert(parts, { value = model.counts[g.id] / shown, token = g.token, label = g.label })
		end
	end
	if #parts == 0 then
		return node("meter", { key = "bar", size = "md", value = 0, title = i18n.t("head.no_agents") })
	end
	return node("meter", { key = "bar", size = "md", parts = parts })
end

local function model_menu(info: HeadInfo, open: boolean): Node
	local items: { any } = { { header = i18n.t("head.writer_model") } }
	for _, o in info.model_options do
		table.insert(items, { id = "model:" .. o.id, label = o.label, detail = o.detail, radio = "model", checked = o.id == info.model })
	end
	table.insert(items, "-")
	table.insert(items, { id = "settings", label = i18n.t("head.settings_menu"), icon = "sliders" })
	return node("menu", {
		key = "model",
		text = info.model_label,
		icon = "sparkle",
		trigger = "quiet",
		size = "sm",
		caret = true,
		align = "end",
		variant = "dense",
		open = open,
		title = i18n.t("head.writer_tooltip"),
		items = items,
	})
end

function view.head(model: board.Model, info: HeadInfo, vs: ViewState): Node
	local shown = model.total - model.counts.archived
	local tools: { Node } = { model_menu(info, vs.model_menu) }
	local offer = info.offer
	if offer then
		table.insert(tools, ui.button(if info.wide or offer.busy then offer.label else i18n.t("head.update"), {
			key = "update",
			icon = "download",
			variant = "primary",
			size = "sm",
			busy = offer.busy,
			title = offer.title,
			actions = { click = "update" },
		}))
	end
	if info.wide then
		table.insert(tools, text({ ui.span("v" .. board.VERSION, "dim mono") }, { key = "ver", wrap = "none" }))
	end
	table.insert(tools, ui.button(nil, {
		key = "gear",
		icon = "gear",
		variant = "quiet",
		size = "sm",
		title = i18n.t("head.settings_tooltip"),
		actions = { click = "settings" },
	}))
	local rows: { Node } = {
		node("row", { key = "top", justify = "between", align = "center", gap = "sm" }, {
			text({ ui.span(i18n.t("head.agents"), "title"), ui.span("  " .. i18n.number(shown), "muted num") }, { key = "name", wrap = "none" }),
			node("row", { key = "tools", gap = "sm" }, tools),
		}),
		bar(model),
		legend(model, info),
	}
	for i, notice in info.notices do
		table.insert(rows, text({ ui.span(notice, "dim") }, { key = "notice" .. i }))
	end
	return node("col", { key = "head", gap = "sm" }, rows)
end

-- ---- cards ----

local STATUS = {
	need = { key = "card.question", tone = "error" },
	working = { key = "card.working", tone = "accent" },
	failed = { key = "card.failed", tone = "error" },
	done = { key = "card.finished", tone = "success" },
	idle = { key = "card.idle", tone = "muted" },
	exited = { key = "card.exited", tone = "muted" },
	act = { key = "card.to_do", tone = "info" },
	decide = { key = "card.decide", tone = "warning" },
}

local function status_of(c: board.Card): { key: string, tone: string }
	local s = c.session
	if c.exited then
		return STATUS.exited
	elseif s.activity == "waiting" then
		return STATUS.need
	elseif s.activity == "working" then
		return STATUS.working
	elseif s.activity == "failed" then
		return STATUS.failed
	elseif c.ask == "act" then
		-- The turn ended, and the attention column names a step only you can take.
		return STATUS.act
	elseif c.attention then
		-- The turn ended, and the attention column says what you have to decide.
		return STATUS.decide
	elseif s.activity == "done" then
		return STATUS.done
	end
	return STATUS.idle
end

type Variant = "default" | "primary" | "quiet" | "danger"

local function icon_button(act: string, id: string, icon: string, title: string, variant: Variant?): Node
	return ui.button(nil, {
		key = act,
		icon = icon,
		size = "sm",
		variant = variant or "quiet",
		title = title,
		actions = { click = act .. "=" .. id },
	})
end

local function actions(c: board.Card): Node
	local s = c.session
	local buttons: { Node } = {}
	if not s.tracking and not c.exited and s.omp_id then
		table.insert(buttons, ui.button(i18n.t("card.track"), {
			key = "track",
			icon = "plus",
			size = "sm",
			title = i18n.t("card.track_tooltip"),
			actions = { click = "track=" .. s.id },
		}))
	end
	if c.exited then
		table.insert(buttons, icon_button("resume", s.id, "play", i18n.t("card.resume_tooltip")))
	elseif s.pane then
		table.insert(buttons, icon_button("go", s.id, "arrow-right", i18n.t("card.go_tooltip")))
	end
	if c.group == "archived" then
		table.insert(buttons, icon_button("show", s.id, "eye", i18n.t("card.show_tooltip")))
	else
		table.insert(buttons, icon_button("hide", s.id, "eye-off", i18n.t("card.hide_tooltip")))
	end
	if s.tracking then
		if c.exited then
			table.insert(buttons, icon_button("delete", s.id, "trash", i18n.t("card.delete_tooltip")))
		else
			table.insert(buttons, icon_button("stop", s.id, "stop", i18n.t("card.stop_tooltip")))
		end
	end
	return node("row", { key = "end", gap = "xs" }, buttons)
end

local function head(c: board.Card, info: HeadInfo): Node
	local s = c.session
	local st = status_of(c)
	local hint = s.hint
	local when = if hint then board.epoch(hint.at) else s.since_s or s.heartbeat
	local line2: string
	if hint then
		local kind = i18n.t("follow." .. hint.kind)
		if hint.semantic then kind = i18n.t("follow.model_kind", { kind = kind }) end
		line2 = if c.group ~= "follow" and not hint.passive then i18n.t("follow.dismissed")
			elseif hint.historical then i18n.t("follow.history", { kind = kind }) else kind
	elseif s.analysis then
		line2 = i18n.t("follow.model_" .. s.analysis)
	else
		line2 = board.plain(c.attention or s.message or (if s.tracking then "" elseif s.omp_id then i18n.t("card.not_tracked") else i18n.t("card.not_omp")))
	end
	local where = board.short_path(s.cwd, info.home)
	local avatar_tone = if st.tone == "muted" then nil else st.tone
	local l1: { Node } = {
		node("avatar", {
			key = "av",
			variant = "square",
			size = "xs",
			icon = if s.omp_id then "app-omp" else "sparkle",
			status = avatar_tone,
			title = s.title,
		}),
		text({ ui.span(s.title, "strong") }, { key = "t", truncate = "end", grow = 1 }),
	}
	if info.bundled and board.outdated(s, info.now) then
		table.insert(l1, text({ ui.span(i18n.t("card.restart"), "warning") }, {
			key = "old",
			wrap = "none",
			title = i18n.t("card.restart_tooltip", {
				extension = board.build_label(s.backend_version, s.backend_commit),
				board = board.build_label(board.VERSION, board.COMMIT),
			}),
		}))
	end
	table.insert(l1, text({ ui.span(if when then i18n.ago(when, info.now) else "", "muted") }, {
		key = "age",
		wrap = "none",
	}))
	return node("col", { key = "head", gap = "none", grow = 1 }, {
		node("row", { key = "l1", gap = "sm", align = "center" }, l1),
		node("row", { key = "l2", gap = "sm", align = "center" }, {
			ui.badge(i18n.t(st.key), st.tone),
			text({ ui.span(first_line(line2, 160), "muted") }, { key = "msg", truncate = "end", grow = 1, title = line2 }),
			text({ ui.span(where, "path dim") }, { key = "at", truncate = "middle", max = { w = 0.4 }, title = s.cwd }),
		}),
	})
end

local COL_STATUS: { [string]: string } = { fresh = "success", stale = "warning", failed = "error", pending = "muted" }

local function column_body(col: board.Column, info: HeadInfo): Node
	local content: Node
	if col.items and #col.items > 0 then
		local items = {}
		for _, it in col.items do
			local when = board.epoch(it.at)
			table.insert(items, {
				label = first_line(it.text, 240),
				detail = it.detail or (if when then i18n.ago(when, info.now) else nil),
				icon = it.icon or "dot",
			})
		end
		content = with(ui.list(items), { key = "v" })
	elseif col.text and col.text ~= "" then
		if col.method == "command" then
			content = node("code", { key = "v", text = col.text, lang = "text", wrap = true })
		else
			content = node("md", { key = "v", text = board.markdown(col.text) })
		end
	elseif col.status == "pending" then
		content = text({ ui.span(if col.method == "prompt" then i18n.t("card.waiting_writer") else i18n.t("card.not_read"), "dim") }, { key = "v" })
	else
		content = text({ ui.span("—", "dim") }, { key = "v" })
	end
	local children = { content }
	if col.error then
		table.insert(children, 1, text({ ui.span(first_line(col.error, 300), "error") }, { key = "err" }))
	end
	-- min = max: every column keeps its set height, so cards do not move as content changes.
	local h = col.height .. "lines"
	return node("scroll", { key = "box", variant = "fade", min = { h = h }, max = { h = h } }, children)
end

local function column(c: board.Card, col: board.Column, info: HeadInfo, card_id: string): Node
	local updated = board.epoch(col.updatedAt)
	local meta = i18n.t("card.column_status", { status = col.status })
	if updated then
		meta = i18n.t("card.column_meta", { status = meta, age = i18n.age(math.max(0, info.now - updated), info.now) })
	end
	local key = "c-" .. col.id
	return node("section", { key = key, head = card_id .. "." .. key .. ".h", collapsible = true }, {
		node("row", { key = "h", gap = "sm", align = "center" }, {
			node("icon", { key = "i", name = col.icon }),
			text({ ui.span(config.column_name(col.id, col.label), "strong") }, { key = "l", wrap = "none" }),
			text({ ui.span(meta, COL_STATUS[col.status] or "muted") }, {
				key = "m",
				wrap = "none",
				title = i18n.t("card.column_origin", {
					method = i18n.t("methods." .. col.method .. ".label", { default = col.method }),
					source = i18n.t("sources." .. col.source .. ".label", { default = col.source }),
				}),
			}),
		}),
		column_body(col, info),
	})
end

local function writer_line(s: board.Session, now: number): Node
	local tone = if s.writer_state == "failed" then "error" elseif s.writer_state == "running" then "accent" else "muted"
	local spans = {
		ui.span(if s.preset_id then config.preset_name(s.preset_id, s.preset) else s.preset or i18n.t("card.preset"), "muted"),
		ui.span("  ·  " .. i18n.t("card.turn", { count = s.turn }), "dim"),
		ui.span("  ·  " .. i18n.t("card.writer"), "dim"),
		ui.span(" " .. (s.writer_resolved or s.writer_model), "mono"),
		ui.span("  " .. i18n.t("card.writer_state", { state = s.writer_state }), tone),
	}
	-- An exited session has no omp left to retry it.
	local retry = s.writer_retry_at
	if s.writer_state == "failed" and retry and not board.exited(s, now) then
		local wait = retry - now
		local label = if wait > 0 then i18n.t("card.retry_in", { age = i18n.age(wait, now) }) else i18n.t("card.retrying")
		table.insert(spans, ui.span("  ·  " .. label, "dim"))
	end
	return text(spans, { key = "meta", truncate = "end", title = s.writer_error or "" })
end

function view.card(c: board.Card, info: HeadInfo, vs: ViewState, parent_id: string): Node
	local s = c.session
	local key = "s-" .. s.id
	local id = parent_id .. "." .. key
	local children: { Node } = { head(c, info), actions(c) }
	local props: { [string]: any } = {
		key = key,
		head = id .. ".head",
		["end"] = id .. ".end",
		tone = if c.group == "need" then "warning" else nil,
	}
	if s.tracking then
		table.insert(children, writer_line(s, info.now))
		for _, col in s.columns do
			table.insert(children, column(c, col, info, id))
		end
	elseif s.hint then
		local h = s.hint
		local source = board.hint_source(h, info.now)
		if s.analysis then source ..= " · " .. i18n.t("follow.model_" .. s.analysis) end
		local origin = { text({ ui.span(source, "muted") }, { key = "source", grow = 1 }) }
		if not h.passive then
			local act = if c.group == "follow" then "dismiss" else "restore"
			table.insert(origin, ui.button(i18n.t("follow." .. act), {
				key = act, size = "sm", actions = { click = act .. "=" .. s.id .. ":" .. h.revision },
			}))
		end
		table.insert(children, node("row", { key = "follow", align = "center", gap = "sm", wrap = true }, origin))
		if vs.open[s.id] then
			if not h.recap or not string.find(h.recap, h.reason, 1, true) then
				table.insert(children, text(h.reason, { key = "reason" }))
			end
			if h.recap then
				table.insert(children, text({ ui.span(i18n.t("follow.recap"), "muted"), ui.span(h.recap) }, { key = "recap" }))
			end
			if h.prediction then
				table.insert(children, text({ ui.span(i18n.t("follow.draft"), "muted"), ui.span(h.prediction) }, { key = "draft" }))
			end
		end
	end
	if s.tracking or s.hint then
		props.collapsible = true
		props.collapsed = not vs.open[s.id]
	end
	return node("card", props, children)
end

-- ---- page ----

function view.main(model: board.Model, info: HeadInfo, vs: ViewState, settings: board.Settings): Node
	local groups: { Node } = {}
	for _, g in model.groups do
		local gid = "main.body." .. g.id
		local cards: { Node } = {}
		for _, c in g.cards do
			table.insert(cards, view.card(c, info, vs, gid))
		end
		local hidden = #g.cards == 0 or (g.id == "exited" and not settings.keep_exited)
		table.insert(groups, node("section", {
			key = g.id,
			head = { ui.span(g.title, "strong"), ui.span("  " .. i18n.number(#g.cards), "muted num") },
			collapsible = true,
			collapsed = vs.collapsed[g.id] == true,
			hidden = hidden,
		}, cards))
	end
	if model.total == 0 then
		table.insert(groups, 1, node("empty", {
			key = "empty",
			icon = "app-omp",
			title = i18n.t("view.empty_title"),
			text = i18n.t("view.empty_body"),
		}))
	end
	return node("col", { role = "session-board", gap = "md" }, {
		view.head(model, info, vs),
		node("scroll", { key = "body", grow = 1, gap = "sm", variant = "bar" }, groups),
	})
end

function view.confirm(c: Confirm): Node
	local title, sub, action = c.labels()
	return node("col", { role = "session-board-dock" }, {
		node("card", { key = "confirm", tone = "error", icon = "warn", head = title, ["end"] = "dock.confirm.end" }, {
			node("row", { key = "end", gap = "sm" }, {
				ui.button(i18n.t("confirm.cancel"), { key = "cancel", variant = "quiet", keys = { "esc" }, actions = { click = "cancel" } }),
				ui.button(action, { key = "ok", variant = "danger", keys = { "enter" }, actions = { click = "confirm" } }),
			}),
			text({ ui.span(sub, "muted") }, { key = "sub" }),
		}),
	})
end

function view.title(model: board.Model): string
	if model.counts.need > 0 then
		return i18n.t("view.need_you", { count = model.counts.need })
	end
	return i18n.t("view.working", { count = model.counts.working })
end

return view
