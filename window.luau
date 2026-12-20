--!strict
-- tern-projects window half: commands, the per-tab Projects sidebar (toggle, collapse/expand sizing) and
-- guarded routes that open chats beside it: in the main area, in a split, or in an explicit new tab.
-- iOS has no tern.process; skip setup on that platform.
if tern.runtime.os == "ios" then
	return
end

local fmt = require("./lib/fmt")
local store = require("./lib/store")
local resume = require("./lib/resume")
local unpct = fmt.unpct

local KIND = "tern-projects.panel"
-- Where a chat opens relative to the sidebar; any other `place` in a URL is rejected. `window` opens it in a
-- new Tern window.
local PLACES: { [string]: boolean } = { main = true, right = true, down = true, tab = true, window = true }

-- `sessions`: every session id an OMP chat is stored under, checked against running omp processes.
type OpenRequest = { cwd: string, cmd: string, place: string, uid: string?, title: string?, sessions: { string }? }

-- Per-pane state for toggle tracking.
-- Look a pane up through `cx.session:pane` with `panes()` fallback for Tern 0.9.5 resilience.
local function find_pane(cx: WindowCx, id: number?): PaneInfo?
	if id == nil then
		return nil
	end
	local direct = cx.session:pane(id)
	if direct ~= nil then
		return direct
	end
	for _, p in cx.session:panes() do
		if p.pane == id then
			return p
		end
	end
	return nil
end

local last_mode: { [number]: string } = {}
local prev_focus: { [number]: number } = {}
-- Sidebars currently narrowed to the icon rail (tiled, but collapsed).
local rail_panes: { [number]: boolean } = {}
-- Last observed split-width share per tiled sidebar pane, to distinguish divider drags from window resizes.
local last_share: { [number]: number } = {}
-- Last serialized `live-panes` payload sent to each sidebar pane, to skip redundant events.
local last_live_sig: { [number]: string } = {}
-- Coalesces bursty pane events (cwd, title, agent state) into a single sync pass.
local sync_scheduled = false
local sync_gen = 0
local main_of: { [number]: number } = {}
-- Tabs created in this window whose first pane hasn't arrived yet; that pane brings the automatic sidebar.
local new_tabs: { [number]: boolean } = {}
-- Hidden (parked) sidebars -> the tab they were hidden from, which Projects deals them back into.
local parked_from: { [number]: number } = {}
-- Sidebars seen parked (hidden, or parked through Tern); one that comes back tiled is docked at the left.
local was_parked: { [number]: boolean } = {}
-- Sidebars whose last blind nudge (width unknown) grew them; the next one shrinks them back.
local nudged: { [number]: boolean } = {}
-- Tabs holding a tiled sidebar; the status line offers Projects in the others.
local sidebar_tabs: { [number]: boolean } = {}
-- Non-sidebar panes currently parked in the bottom deck, for the status bar segment.
local parked_count = 0
-- Whether this window already explained how to bring a hidden sidebar back.
local hint_shown = false
local sync_panels: (WindowCx, number?, boolean?) -> ()

-- Query parameter `name` of `q`, percent-decoded; nil when absent.
local function param(q: string, name: string): string?
	local raw = string.match("&" .. q, "&" .. name .. "=([^&]*)")
	return if raw ~= nil then unpct(raw) else nil
end

-- Sends an event to a panel block, ignoring panes whose block hasn't finished starting or just exited.
local function send_panel(cx: WindowCx, pane: number, ev: { [string]: any }): boolean
	local ok = pcall(function()
		cx.session:event(pane, ev)
	end)
	return ok
end

-- Whether `p` is a chat (agent or terminal) tiled in `tab`, neither parked nor floating.
local function tiled_chat(p: PaneInfo?, tab: number): boolean
	return p ~= nil and (p.kind == "agent" or p.kind == "terminal") and p.tab == tab and not p.parked and not p.floating
end

-- The tiled panes of `tab`, left/top first.
local function leaves(cx: WindowCx, tab: number): { number }
	local out: { number } = {}
	local function walk(node: TabTree?)
		if node == nil then
			return
		end
		if node.pane ~= nil then
			table.insert(out, node.pane)
			return
		end
		walk(node[1])
		walk(node[2])
	end
	local layout = cx.session:layout(tab)
	if layout ~= nil then
		walk(layout.root)
	end
	return out
end

-- The main-area pane of `tab`: its chat focused last, else its first tiled chat; nil when it has none.
local function main_pane(cx: WindowCx, tab: number): number?
	local last = main_of[tab]
	if last ~= nil and tiled_chat(find_pane(cx, last), tab) then
		return last
	end
	main_of[tab] = nil
	for _, pane in leaves(cx, tab) do
		if tiled_chat(find_pane(cx, pane), tab) then
			return pane
		end
	end
	return nil
end

-- The share of `tab`'s width that tiled `pane` takes: the product of the ratios on its path through the
-- right-splits above it (down-splits don't change width). Nil when the pane isn't tiled there.
local function width_share(cx: WindowCx, tab: number, pane: number): number?
	local function walk(node: TabTree?): number?
		if node == nil then
			return nil
		end
		if node.pane ~= nil then
			return if node.pane == pane then 1 else nil
		end
		for side = 1, 2 do
			local share = walk(node[side])
			if share ~= nil then
				if node.split ~= "right" then
					return share
				end
				local ratio = node.ratio or 0.5
				return share * (if side == 1 then ratio else 1 - ratio)
			end
		end
		return nil
	end
	local layout = cx.session:layout(tab)
	return if layout ~= nil then walk(layout.root) else nil
end

local function record_share(cx: WindowCx, tab: number?, pane: number): number?
	if tab == nil then
		return nil
	end
	local share = width_share(cx, tab, pane)
	if share ~= nil then
		last_share[pane] = share
	end
	return share
end

-- Sizes sidebar `pane` to `cols` within the handler that just docked it, before Tern draws a frame, so it
-- appears at that width instead of the half Tern gives a new split. Needs the tab width a sidebar measured
-- (`sidebar.tab_cols`); returns false without one, and the panel's own fit sizes it after it lands.
local function snap_width(cx: WindowCx, tab: number, pane: number, cols: number): boolean
	local total = store.tab_cols()
	local share = width_share(cx, tab, pane)
	if total == nil or share == nil then
		return false
	end
	local delta = math.floor(cols - share * total + 0.5)
	return delta == 0 or cx.layout:resize(pane, "right", delta)
end

-- Open chats ---------------------------------------------------------------------------------
-- `chats.open` maps chat uid -> {pane, cwd}, so a chat that already runs is shown instead of started twice,
-- across plugin reloads and window restarts.

local function open_chats(): { [string]: any }
	local map = store.get(store.OPEN_KEY)
	return if type(map) == "table" then map else {}
end

-- Directory equality; Windows paths compare case- and separator-insensitively, verbatim prefix ignored.
local function same_dir(a: string, b: string): boolean
	local function norm(p: string): string
		if tern.runtime.os == "windows" then
			p = string.lower((string.gsub(p, "\\", "/")))
			p = string.gsub(p, "^//%?/unc/", "//")
			p = string.gsub(p, "^//%?/", "")
		end
		return (string.gsub(p, "(.)/+$", "%1"))
	end
	return norm(a) == norm(b)
end

-- Whether `info` still runs the chat recorded as `entry` (started in `cwd`, when given).
local function live_chat(info: PaneInfo, entry: any, cwd: string?): boolean
	if (info.kind ~= "agent" and info.kind ~= "terminal") or info.exited ~= nil then
		return false
	end
	if type(entry) ~= "table" or type(entry.cwd) ~= "string" then
		return false
	end
	if cwd ~= nil and not same_dir(entry.cwd, cwd) then
		return false
	end
	local now = info.cwd
	return now == nil or now == "" or same_dir(now, entry.cwd)
end

-- The pane already running chat `uid` in `cwd`, or nil; forgets a record whose pane is gone or changed.
local function open_pane(cx: WindowCx, uid: string, cwd: string): PaneInfo?
	local map = open_chats()
	local entry = map[uid]
	if entry == nil then
		return nil
	end
	local info = if type(entry) == "table" and type(entry.pane) == "number" then find_pane(cx, entry.pane) else nil
	if info ~= nil and live_chat(info, entry, cwd) then
		return info
	end
	map[uid] = nil
	store.set(store.OPEN_KEY, map)
	return nil
end

local function remember(uid: string, pane: number, cwd: string, title: string?)
	local map = open_chats()
	map[uid] = { pane = pane, cwd = cwd, title = if title ~= nil and title ~= "" then title else nil }
	store.set(store.OPEN_KEY, map)
end

local function forget(pane: number)
	local map = open_chats()
	local changed = false
	for uid, entry in map do
		if type(entry) ~= "table" or entry.pane == pane then
			map[uid] = nil
			changed = true
		end
	end
	if changed then
		store.set(store.OPEN_KEY, map)
	end
end

-- Drops records whose pane exited, changed directory, or (when only one local session exists) no longer exists.
local function reconcile(cx: WindowCx, panes_by_id: { [number]: PaneInfo }?)
	local map = open_chats()
	local by_id = panes_by_id
	if by_id == nil then
		by_id = {}
		for _, p in cx.session:panes() do
			by_id[p.pane] = p
		end
	end
	local single: boolean? = nil
	local changed = false
	for uid, entry in map do
		local pane = if type(entry) == "table" and type(entry.pane) == "number" then entry.pane else nil
		local info = if pane ~= nil then (by_id :: { [number]: PaneInfo })[pane] else nil
		if pane == nil then
			map[uid] = nil
			changed = true
		elseif info == nil then
			if single == nil then
				local ok_s, sess = pcall(function() return cx.sessions:list() end)
				local ok_h, hosts = pcall(function() return cx.hosts:list() end)
				single = ok_s and ok_h and #sess <= 1 and #hosts <= 1
			end
			if single then
				map[uid] = nil
				changed = true
			end
		elseif not live_chat(info, entry, nil) then
			map[uid] = nil
			changed = true
		end
	end
	if changed then
		store.set(store.OPEN_KEY, map)
	end
end

-- Live panes & parked deck -------------------------------------------------------------------

local function agent_map(cx: WindowCx): { [number]: AgentBlock }
	local out: { [number]: AgentBlock } = {}
	local ok, list = pcall(function() return cx.agents:list() end)
	if ok and type(list) == "table" then
		for _, a in list do
			if type(a.pane) == "number" then
				out[a.pane] = a
			end
		end
	end
	return out
end

local function pane_state(p: PaneInfo, ag: AgentBlock?): string
	if ag ~= nil and type(ag.state) == "string" then
		if ag.state == "working" then return "working" end
		if ag.state == "waiting_input" then return "waiting" end
		if ag.state == "exited" then return "exited" end
		return "idle"
	end
	if p.exited ~= nil then return "exited" end
	if p.busy == true then return "working" end
	return "idle"
end

local function is_fork_command(cmd: string): boolean
	if string.find(cmd, "--fork", 1, true) ~= nil then
		return true
	end
	return string.find(cmd, "codex", 1, true) ~= nil and string.match(cmd, "codex%s+fork%s") ~= nil
end

local function extract_session_id(cmd: string): string?
	if is_fork_command(cmd) then
		return nil
	end
	local search_from = 1
	for _ = 1, 8 do
		local jl_pos = string.find(cmd, ".jsonl", search_from, true)
		if jl_pos == nil then
			break
		end
		local slice = string.sub(cmd, math.max(1, jl_pos - 200), jl_pos + 5)
		local jl = string.match(slice, "([%w_%-]+)%.jsonl")
		if jl ~= nil then
			return string.match(jl, "Z_([%w_%-]+)$") or jl
		end
		search_from = jl_pos + 6
	end
	search_from = 1
	for _ = 1, 8 do
		local res_pos = string.find(cmd, "resume", search_from, true)
		if res_pos == nil then
			break
		end
		local slice = string.sub(cmd, math.max(1, res_pos - 4), math.min(#cmd, res_pos + 160))
		local id = string.match(slice, "%-%-resume%s+['\"]?([%w_%-]+)['\"]?")
			or string.match(slice, "%sresume%s+['\"]?([%w_%-]+)['\"]?")
		if id ~= nil then
			return id
		end
		search_from = res_pos + 6
	end
	return nil
end

-- Fallback when `chats.open` does not know `uid` (e.g. a pane started outside the sidebar, or whose uid
-- shifted after a rewind chain collapsed): pure lookup for a live pane running any session in `sessions`.
local function live_session_pane(cx: WindowCx, sessions: { string }?): PaneInfo?
	if sessions == nil or #sessions == 0 then
		return nil
	end
	local wanted: { [string]: boolean } = {}
	for _, id in sessions do
		wanted[id] = true
	end
	local agents = agent_map(cx)
	for _, p in cx.session:panes() do
		if p.block ~= KIND and (p.kind == "agent" or p.kind == "terminal") and p.exited == nil then
			local ag = agents[p.pane]
			local cmd = if ag ~= nil and type(ag.command) == "string" then ag.command elseif p.running ~= nil then p.running.line else nil
			local sid = if cmd ~= nil then extract_session_id(cmd) else nil
			if sid ~= nil and wanted[sid] then
				return p
			end
		end
	end
	return nil
end

local function infer_agent(cmd: string?, prog: string?): string?
	local s = string.lower((cmd or "") .. " " .. (prog or ""))
	if string.find(s, "claude", 1, true) then return "claude" end
	if string.find(s, "codex", 1, true) then return "codex" end
	if string.find(s, "opencode", 1, true) then return "opencode" end
	if string.find(s, "omp", 1, true) then return "omp" end
	if string.match(s, "%f[%w]pi%f[%W]") then return "pi" end
	return nil
end

-- Whether `info` is an already-exited pane or a brand-new untouched shell prompt that never ran a command.
-- Replacing it in Main closes it instead of dumping a dead or blank shell tile into the parked deck. Live
-- agents, tracked chats and shells that ran anything are never disposable.
local function disposable_pane(info: PaneInfo, agents: { [number]: AgentBlock }?): boolean
	if info.block == KIND then return false end
	if info.exited ~= nil then return true end
	if info.kind ~= "terminal" then return false end
	if agents ~= nil and agents[info.pane] ~= nil then return false end
	for _, entry in open_chats() do
		if type(entry) == "table" and entry.pane == info.pane then
			return false
		end
	end
	return info.at_prompt == true and info.running == nil and info.last == nil and not info.busy
end

-- Placement ----------------------------------------------------------------------------------

-- Shows `info` at `place` without restarting its program: a visible pane is focused; a parked one is dealt
-- back in, swapping places with the main pane for `main` (or replacing a disposable blank/exited shell).
local function show_open(cx: WindowCx, info: PaneInfo, sidebar: number, main: number?, place: string): boolean
	local pane = info.pane
	if not info.parked then
		cx.layout:focus(pane)
		return true
	end
	if place == "tab" then
		return cx.layout:move_to_new_tab(pane, nil, { focus = true }) ~= nil
	elseif place == "main" and main ~= nil then
		local minfo = find_pane(cx, main)
		if minfo ~= nil and disposable_pane(minfo, agent_map(cx)) then
			if not cx.layout:move(pane, main, "right", { focus = true }) then
				return false
			end
			cx.layout:close(main)
			return true
		end
		return cx.layout:move(pane, main, "swap", { focus = true })
	elseif place == "down" and main ~= nil then
		return cx.layout:move(pane, main, "down", { focus = true })
	end
	-- Right of the main pane, or of the sidebar when the tab has no chat (never below the sidebar).
	return cx.layout:move(pane, main or sidebar, "right", { focus = true })
end

-- Starts the chat at `req.place`; returns its pane.
local function launch(cx: WindowCx, req: OpenRequest, sidebar: number, main: number?): number?
	local spec: Launch = { cwd = req.cwd, command = req.cmd }
	if req.place == "tab" then
		return cx.layout:new_tab(spec)
	end
	if main == nil then
		-- The tab's first chat opens right of the sidebar, whatever the placement.
		return cx.layout:split(sidebar, "right", spec)
	end
	if req.place ~= "main" then
		return cx.layout:split(main, if req.place == "down" then "down" else "right", spec)
	end
	-- Main replaces the visible chat in place. A blank untouched shell or exited pane closes cleanly; any
	-- live chat or used shell is parked so its program keeps running in the deck.
	local minfo = find_pane(cx, main)
	local drop_main = minfo ~= nil and disposable_pane(minfo, agent_map(cx))
	local pane = cx.layout:split(main, "right", spec, { focus = false })
	if pane == nil then
		return nil
	end
	if drop_main then
		cx.layout:close(main)
	else
		local parked, err = cx.layout:park(main)
		if not parked then
			tern.log.warn("tern-projects: couldn't park the previous chat", err)
		end
	end
	cx.layout:focus(pane)
	return pane
end

-- Places `sidebar`'s tab after showing or launching `pane` at `place`.
local function finish_open(cx: WindowCx, sidebar: PaneInfo, main_before: number?, pane: number, place: string)
	local tab = sidebar.tab :: number
	if tiled_chat(find_pane(cx, pane), tab) then
		main_of[tab] = pane
	end
	if main_before == nil and place ~= "tab" then
		-- The sidebar filled the tab until this first chat split it; bring it straight back to the remembered
		-- width (the panel refits it if the tab's width isn't known yet).
		local target = if rail_panes[sidebar.pane] then store.COLLAPSED else store.width()
		snap_width(cx, tab, sidebar.pane, target)
		record_share(cx, tab, sidebar.pane)
		send_panel(cx, sidebar.pane, { ev = "action", id = "main", act = "sidebar-fit" })
	end
	sync_panels(cx)
end

-- Open in New Window -------------------------------------------------------------------------------
-- The asking window opens Tern's own new window, which shows a session of its own. That window's `window_start`
-- takes this one-shot claim and starts the chat there; a window showing a session that already existed when the
-- claim was made (the asking window, or any window restarting meanwhile) leaves it. A claim older than its
-- lifetime is dropped.
local WINDOW_LAUNCH_KEY = "chats.window_launch"
local WINDOW_LAUNCH_LIFETIME = 15 -- seconds

local function open_in_new_window(cx: WindowCx, req: OpenRequest)
	local known: { number } = {}
	for _, sess in cx.sessions:list() do
		table.insert(known, sess.id)
	end
	store.set(WINDOW_LAUNCH_KEY, {
		cwd = req.cwd,
		cmd = req.cmd,
		uid = req.uid,
		title = req.title,
		sessions = known,
		created = os.time(),
	})
	local ok, err = pcall(function()
		cx:command("new_window")
	end)
	if not ok then
		store.set(WINDOW_LAUNCH_KEY, nil)
		cx:toast("error", "Could not open a new window", tostring(err))
	end
end

-- In a window that just started: starts the chat another window asked for. The new session's first tab, which
-- Tern opened with the window (a blank shell or, with `new_blocks: Agent`, an idle agent, perhaps beside its
-- sidebar), is closed while nothing ran in it, so the chat is the window's only tab.
local function take_window_launch(cx: WindowCx)
	local claim = store.get(WINDOW_LAUNCH_KEY)
	if type(claim) ~= "table" or type(claim.sessions) ~= "table" then
		return
	end
	local current = cx.sessions:current().id
	for _, id in claim.sessions do
		if id == current then
			return
		end
	end
	-- Consumed before anything opens, so no other window starts it again.
	store.set(WINDOW_LAUNCH_KEY, nil)
	local age = if type(claim.created) == "number" then os.time() - claim.created else WINDOW_LAUNCH_LIFETIME
	local cwd, cmd = claim.cwd, claim.cmd
	if age < 0 or age >= WINDOW_LAUNCH_LIFETIME or type(cwd) ~= "string" or type(cmd) ~= "string" then
		return
	end
	if cwd == "" or cmd == "" or string.find(cwd, "[%z\r\n]") or string.find(cmd, "[%z\r\n]") then
		return
	end
	local before: { [number]: boolean } = {}
	for _, t in cx.session:tabs() do
		before[t.id] = true
	end
	local ok, pane = pcall(function(): number?
		return cx.layout:new_tab({ cwd = cwd, command = cmd })
	end)
	if not ok or pane == nil then
		cx:toast("error", "Could not open chat", if ok then "Tern did not create a tab in the new window." else tostring(pane))
		return
	end
	if type(claim.uid) == "string" then
		remember(claim.uid, pane, cwd, if type(claim.title) == "string" then claim.title else nil)
	end
	local info = find_pane(cx, pane)
	local chat_tab: TabInfo? = nil
	for _, t in cx.session:tabs() do
		if info ~= nil and t.id == info.tab then
			chat_tab = t
		end
	end
	if chat_tab == nil then
		return
	end
	local others: { TabInfo } = {}
	for _, t in cx.session:tabs() do
		if t.session == chat_tab.session and t.id ~= chat_tab.id then
			table.insert(others, t)
		end
	end
	if #others ~= 1 or not before[others[1].id] then
		return
	end
	local agents = agent_map(cx)
	local blank: { number } = {}
	for _, p in cx.session:panes() do
		if p.tab == others[1].id and p.block ~= KIND then
			local ag = agents[p.pane]
			-- An agent Tern started with the window: idle, never answered, nothing typed into its shell.
			local idle_agent = ag ~= nil and (ag.state == "idle" or ag.state == "waiting_input")
				and (ag.last_message == nil or ag.last_message == "") and p.last == nil
			if not idle_agent and not disposable_pane(p, agents) then
				return
			end
		end
		if p.tab == others[1].id then
			table.insert(blank, p.pane)
		end
	end
	for _, id in blank do
		cx.layout:close(id)
	end
end

-- Opens a chat for the panel `sidebar` at `req.place`. A chat that already runs is shown, never started
-- again; otherwise it launches beside the tab's main pane (or the sidebar while the tab has no chat).
local function open_session_in_layout(cx: WindowCx, sidebar: PaneInfo, req: OpenRequest, resolved_existing: PaneInfo?)
	local tab = sidebar.tab :: number
	local main = main_pane(cx, tab)
	local uid = req.uid
	local from_open = if resolved_existing == nil and uid ~= nil then open_pane(cx, uid, req.cwd) else nil
	local existing = resolved_existing or from_open or live_session_pane(cx, req.sessions)
	if existing == nil and req.place == "window" then
		open_in_new_window(cx, req)
		return
	end
	-- A chat already open in this window is shown here, as Open in Main would.
	local place = if req.place == "window" then "main" else req.place
	local ok, result = pcall(function(): number?
		if existing ~= nil then
			return if show_open(cx, existing, sidebar.pane, main, place) then existing.pane else nil
		end
		return launch(cx, req, sidebar.pane, main)
	end)
	if not ok or result == nil then
		local title = if existing ~= nil then "Could not show the open chat" else "Could not open chat"
		cx:toast("error", title, if ok then "Tern did not place the pane." else tostring(result))
		return
	end
	local pane = result :: number
	if uid ~= nil then
		if existing == nil then
			remember(uid, pane, req.cwd, req.title)
		else
			local entry = open_chats()[uid]
			if type(entry) ~= "table" or entry.pane ~= pane then
				local remembered_cwd = if existing.cwd ~= nil and existing.cwd ~= "" then existing.cwd else req.cwd
				remember(uid, pane, remembered_cwd, req.title)
			end
		end
	end
	finish_open(cx, sidebar, main, pane, place)
end

-- The running omp process whose command line names one of `sessions` (`omp --resume <file>`; omp's session
-- file names carry the session id), or nil.
local function omp_holder(list: ProcessList?, sessions: { string }): ProcessInfo?
	if list == nil then
		return nil
	end
	for _, proc in list.processes do
		local is_fork = false
		for _, arg in proc.command do
			if arg == "--fork" or string.sub(arg, 1, 7) == "--fork=" then
				is_fork = true
				break
			end
		end
		if not is_fork then
			for _, arg in proc.command do
				for _, id in sessions do
					if string.find(arg, id, 1, true) then
						return proc
					end
				end
			end
		end
	end
	return nil
end

-- Opens a chat like `open_session_in_layout`, except an OMP chat that another omp process already holds:
-- a second omp on a held session doesn't share it, it copies the conversation to a new session file and
-- carries on there, so the two diverge and the chat shows up twice. That chat is left where it runs.
local function open_chat(cx: WindowCx, sidebar: PaneInfo, req: OpenRequest)
	local sessions = req.sessions
	local existing = (if req.uid ~= nil then open_pane(cx, req.uid, req.cwd) else nil)
		or live_session_pane(cx, sessions)
	if sessions == nil or existing ~= nil then
		open_session_in_layout(cx, sidebar, req, existing)
		return
	end
	local sidebar_pane = sidebar.pane
	cx.procs:list({ name = "omp", limit = 1000 }):next(function(list, err, later)
		if later == nil then
			return
		end
		if err ~= nil then
			tern.log.warn("tern-projects: couldn't list omp processes; opening the chat unchecked", err)
		end
		local holder = omp_holder(list, sessions)
		if holder ~= nil then
			later:toast(
				"info",
				"This chat is already running",
				"omp (PID " .. tostring(holder.pid) .. ") has it open. Switch to it there: a second omp would copy the chat to a new one."
			)
			return
		end
		local side = find_pane(later, sidebar_pane)
		if side ~= nil and side.tab ~= nil then
			open_session_in_layout(later, side, req)
		end
	end)
end

-- Sidebar ------------------------------------------------------------------------------------

-- Brings sidebar `pane` (hidden, a tile, or dealt back by Tern beside some other pane) to the left edge of
-- `tab` at the remembered width, in one step so no frame shows it elsewhere or half the tab wide. The panel
-- still gets `sidebar-fit` to correct a width that couldn't be snapped (no tab width measured yet).
local function dock_sidebar(cx: WindowCx, pane: number, tab: number): boolean
	parked_from[pane] = nil
	was_parked[pane] = nil
	rail_panes[pane] = nil
	local info = find_pane(cx, pane)
	if info == nil then
		return false
	end
	local edge: number? = nil
	for _, leaf in leaves(cx, tab) do
		if leaf ~= pane then
			edge = leaf
			break
		end
	end
	local placed = true
	if info.floating then
		placed = edge ~= nil and cx.layout:dock(pane, edge, "left", { focus = false })
	elseif info.parked or leaves(cx, tab)[1] ~= pane then
		placed = edge ~= nil and cx.layout:move(pane, edge, "left", { focus = false })
	end
	if not placed then
		return false
	end
	snap_width(cx, tab, pane, store.width())
	store.set(store.COLLAPSED_KEY, false)
	local share = record_share(cx, tab, pane)
	send_panel(cx, pane, { ev = "action", id = "main", act = "sidebar-state", value = "expanded", share = share })
	send_panel(cx, pane, { ev = "action", id = "main", act = "sidebar-fit" })
	return true
end

-- Tracks tiled sidebars, docks sidebars Tern dealt back from the deck, and pushes live open/parked pane state
-- plus each tab's active chat directory to this window's sidebars whenever anything changed.
sync_panels = function(cx: WindowCx, force_pane: number?, do_reconcile: boolean?)
	sync_gen += 1
	sync_scheduled = false
	local all_panes = cx.session:panes()
	local tabs: { [number]: boolean } = {}
	local panels: { PaneInfo } = {}
	local pane_by_id: { [number]: PaneInfo } = {}
	for _, p in all_panes do
		pane_by_id[p.pane] = p
		if p.block == KIND then
			if p.parked then
				was_parked[p.pane] = true
			elseif was_parked[p.pane] and p.tab ~= nil and not p.floating then
				dock_sidebar(cx, p.pane, p.tab)
			end
			table.insert(panels, p)
			if p.tab ~= nil and not p.parked and not p.floating then
				tabs[p.tab] = true
			end
		end
	end
	if do_reconcile then
		reconcile(cx, pane_by_id)
	end

	local agents = agent_map(cx)
	local map = open_chats()
	local uid_by_pane: { [number]: string } = {}
	local saved_title: { [number]: string } = {}
	local open_out: { [string]: any } = {}
	local sess_out: { [string]: any } = {}

	for uid, entry in map do
		if type(entry) == "table" and type(entry.pane) == "number" then
			local p = pane_by_id[entry.pane]
			if p ~= nil and live_chat(p, entry, nil) then
				uid_by_pane[p.pane] = uid
				if type(entry.title) == "string" and entry.title ~= "" then
					saved_title[p.pane] = entry.title
				end
				open_out[uid] = {
					pane = p.pane,
					parked = p.parked == true,
					focused = p.focused == true,
					state = pane_state(p, agents[p.pane]),
				}
			end
		end
	end

	local sid_by_pane: { [number]: string } = {}
	for _, p in all_panes do
		if p.block ~= KIND and (p.kind == "agent" or p.kind == "terminal") and p.exited == nil then
			local ag = agents[p.pane]
			local cmd = if ag ~= nil and type(ag.command) == "string" then ag.command elseif p.running ~= nil then p.running.line else nil
			local sid = if cmd ~= nil then extract_session_id(cmd) else nil
			if sid ~= nil then
				sid_by_pane[p.pane] = sid
				sess_out[sid] = {
					pane = p.pane,
					parked = p.parked == true,
					focused = p.focused == true,
					state = pane_state(p, ag),
				}
			end
		end
	end

	local parked_out: { any } = {}
	for _, p in all_panes do
		if p.parked and p.block ~= KIND then
			local ag = agents[p.pane]
			local uid = uid_by_pane[p.pane]
			local cmd = if ag ~= nil and type(ag.command) == "string" then ag.command elseif p.running ~= nil then p.running.line else nil
			local agent = if uid ~= nil then string.match(uid, "^([^:]+):") else infer_agent(cmd, p.program)
			local sid = sid_by_pane[p.pane]
			if sid == nil and p.exited ~= nil and cmd ~= nil then
				sid = extract_session_id(cmd)
			end
			local cwd = if type(p.cwd) == "string" then p.cwd else ""
			local title = saved_title[p.pane]
			if title == nil or title == "" then
				title = if p.title ~= "" then p.title elseif cwd ~= "" then fmt.basename(cwd) else (p.program or "Pane")
			end
			table.insert(parked_out, {
				pane = p.pane,
				uid = uid,
				sid = sid,
				agent = agent,
				kind = p.kind,
				title = title,
				cwd = cwd,
				state = pane_state(p, ag),
			})
		end
	end
	local chrome_dirty = #parked_out ~= parked_count
	parked_count = #parked_out
	if not chrome_dirty then
		for tab in sidebar_tabs do
			if not tabs[tab] then chrome_dirty = true; break end
		end
	end
	if not chrome_dirty then
		for tab in tabs do
			if not sidebar_tabs[tab] then chrome_dirty = true; break end
		end
	end
	sidebar_tabs = tabs
	if chrome_dirty then
		tern.chrome.refresh()
	end

	local parked_arr = tern.json.array(parked_out)
	local base_sig = if #panels > 0 then tern.json.encode({ o = open_out, s = sess_out, p = parked_arr }) else ""
	local tab_cwd_cache: { [number]: string } = {}
	for _, panel in panels do
		local tab_cwd = ""
		if panel.tab ~= nil then
			local cached = tab_cwd_cache[panel.tab]
			if cached ~= nil then
				tab_cwd = cached
			else
				local m = main_pane(cx, panel.tab)
				local mi = if m ~= nil then pane_by_id[m] else nil
				if mi ~= nil and type(mi.cwd) == "string" and mi.cwd ~= "" then
					tab_cwd = mi.cwd
				end
				tab_cwd_cache[panel.tab] = tab_cwd
			end
		end
		local sig = base_sig .. "\0" .. tab_cwd
		if force_pane == panel.pane or last_live_sig[panel.pane] ~= sig then
			if send_panel(cx, panel.pane, {
				ev = "action",
				id = "main",
				act = "live-panes",
				open = open_out,
				sessions = sess_out,
				parked = parked_arr,
				cwd = tab_cwd,
			}) then
				last_live_sig[panel.pane] = sig
			end
		end
	end
end

-- Collapses the sidebar `pane` by Settings: "hide" parks it (keeping at most one parked Projects sidebar in
-- the deck so hidden sidebars never pile up), "tile" floats it as a card over the main chat's top-left corner.
-- Either way the tab's chats take its width. A tab never empties: a sidebar alone in its tab stays.
local function collapse_sidebar(cx: WindowCx, pane: number, style: string)
	local info = find_pane(cx, pane)
	local tab = if info ~= nil then info.tab else nil
	local main = if tab ~= nil then main_pane(cx, tab) else nil
	if tab == nil or #leaves(cx, tab) < 2 or (style == "tile" and main == nil) then
		cx:toast("error", "Could not collapse Projects", "The sidebar needs a chat beside it.")
		return
	end
	rail_panes[pane] = nil
	last_share[pane] = nil
	if style == "tile" then
		if not cx.layout:float(pane, main :: number, "tl", { focus = false }) then
			cx:toast("error", "Could not collapse Projects", "Tern did not float the sidebar.")
			return
		end
		send_panel(cx, pane, { ev = "action", id = "main", act = "sidebar-state", value = "collapsed", tile = true })
	else
		local existing_parked: number? = nil
		for _, p in cx.session:panes() do
			if p.block == KIND and p.parked and p.pane ~= pane then
				existing_parked = p.pane
				break
			end
		end
		if existing_parked ~= nil then
			-- One hidden sidebar in the deck is enough; close the duplicate instead of stacking folder cards.
			parked_from[existing_parked] = tab
			cx.layout:close(pane)
		else
			local parked, err = cx.layout:park(pane)
			if not parked then
				cx:toast("error", "Could not hide Projects", tostring(err or "Tern did not park the sidebar."))
				return
			end
			parked_from[pane] = tab
			was_parked[pane] = true
			send_panel(cx, pane, { ev = "action", id = "main", act = "sidebar-state", value = "collapsed", tile = false })
		end
	end
	store.set(store.COLLAPSED_KEY, true)
	if main ~= nil then
		cx.layout:focus(main)
	end
	sync_panels(cx)
	local ok_sb, sb = pcall(function() return cx.settings:get("status_bar") end)
	if style == "hide" and not hint_shown and not (ok_sb and sb == true) then
		hint_shown = true
		local keys = if tern.runtime.os == "macos" then "Cmd+Alt+S" else "Ctrl+Alt+S"
		cx:toast("info", "Projects hidden", "Press " .. keys .. " to show it again, or turn on the status bar for a Projects button.")
	end
end

-- Sizes the sidebar `pane`, now `cols` wide, for `state`: collapse it (hide, tile, or narrow to the icon rail,
-- by Settings), expand it to the remembered width (docking a tile back first), or quietly fit a new or
-- returning sidebar to its width: the rail's when `rail`, else the remembered one.
local function size_sidebar(cx: WindowCx, pane: number, state: string, cols: number?, rail: boolean)
	local style = store.collapse_style()
	local info = find_pane(cx, pane)
	if info ~= nil and info.floating then
		if state == "expand" and info.tab ~= nil then
			dock_sidebar(cx, pane, info.tab)
			sync_panels(cx, pane)
		elseif state == "fit" then
			send_panel(cx, pane, { ev = "action", id = "main", act = "sidebar-state", value = "collapsed", tile = true })
		end
		return
	end
	if state == "collapse" and style ~= "rail" then
		collapse_sidebar(cx, pane, style)
		return
	end
	local narrow = state == "collapse" or (state == "fit" and rail)
	local target = if narrow then store.COLLAPSED else store.width()
	local moved
	if cols == nil then
		local tab = if info ~= nil then info.tab else nil
		if tab ~= nil and snap_width(cx, tab, pane, target) then
			moved = true
		elseif narrow then
			moved = cx.layout:resize(pane, "right", -1000)
		else
			nudged[pane] = not nudged[pane]
			moved = cx.layout:resize(pane, "right", if nudged[pane] then 4 else -4)
		end
	else
		moved = cols == target or cx.layout:resize(pane, "right", target - cols)
	end
	local has_neighbor = info ~= nil and info.tab ~= nil and #leaves(cx, info.tab) >= 2
	if not moved and state == "collapse" and not has_neighbor then
		cx:toast("error", "Could not collapse Projects", "The sidebar needs a pane beside it.")
		return
	end
	rail_panes[pane] = if narrow then true else nil
	if state ~= "fit" then
		store.set(store.COLLAPSED_KEY, narrow)
	end
	local share = record_share(cx, if info ~= nil then info.tab else nil, pane)
	send_panel(cx, pane, {
		ev = "action",
		id = "main",
		act = "sidebar-state",
		value = if narrow then "collapsed" else "expanded",
		share = share,
	})
	if state == "collapse" and narrow and info ~= nil and info.tab ~= nil then
		local main = main_pane(cx, info.tab)
		if main ~= nil then
			cx.layout:focus(main)
		end
	end
end

-- Distinguishes a user dragging the sidebar divider (split ratio changes -> remember width) from a
-- window resize/maximize (split ratio stays fixed while cols jumps -> keep remembered width and refit).
local function handle_sidebar_resized(cx: WindowCx, pane: number, cols: number)
	if rail_panes[pane] then
		return
	end
	local info = find_pane(cx, pane)
	if info == nil or info.tab == nil or info.floating or info.parked then
		return
	end
	local tab = info.tab :: number
	if #leaves(cx, tab) < 2 then
		return
	end
	local share = width_share(cx, tab, pane)
	if share == nil or share <= 0.02 or share >= 0.98 then
		return
	end
	local total = math.floor(cols / share + 0.5)
	local known_total = store.tab_cols()
	if known_total == nil or math.abs(known_total - total) > 1 then
		store.set(store.TAB_COLS_KEY, total)
	end
	local prev = last_share[pane]
	if prev ~= nil and math.abs(share - prev) >= 0.004 then
		last_share[pane] = share
		local clamped = math.min(cols, 160)
		if clamped >= store.MIN_WIDTH and math.abs(store.width() - clamped) > 2 then
			store.set(store.WIDTH_KEY, clamped)
		end
	else
		last_share[pane] = share
		local target = store.width()
		if math.abs(cols - target) > 2 then
			size_sidebar(cx, pane, "fit", cols, false)
		end
	end
end

-- Toggle or open the projects panel in `mode` for the current tab; a tab holds at most one. Pressing the
-- shortcut while the expanded sidebar is focused in `mode` collapses it by Settings instead of destroying it.
local function toggle(cx: WindowCx, mode: string)
	local f = cx.session:focused()
	local fi = find_pane(cx, f)
	local tab = if fi ~= nil then fi.tab else nil
	if f == nil or fi == nil or tab == nil then
		return
	end

	local panel: number? = nil
	local parked: number? = nil
	for _, p in cx.session:panes() do
		if p.block == KIND then
			if p.tab == tab then
				panel = p.pane
				break
			elseif p.parked and (parked == nil or parked_from[p.pane] == tab) then
				parked = p.pane
			end
		end
	end

	local edge = leaves(cx, tab)[1] or f
	local pinfo = find_pane(cx, panel)
	local was_collapsed = false
	if panel ~= nil and pinfo ~= nil and pinfo.floating then
		dock_sidebar(cx, panel, tab)
	elseif panel == nil and parked ~= nil and dock_sidebar(cx, parked, tab) then
		was_collapsed = true
		panel = parked
	elseif panel ~= nil and rail_panes[panel] then
		was_collapsed = true
		size_sidebar(cx, panel, "expand", nil, false)
	end

	if panel ~= nil then
		-- After a plugin reload the mode is unknown: the Projects shortcut on the focused sidebar still collapses
		-- it, while Search and Settings still switch it.
		if not was_collapsed and f == panel and (last_mode[panel] or "projects") == mode then
			if #leaves(cx, tab) >= 2 then
				size_sidebar(cx, panel, "collapse", nil, false)
				local pf = prev_focus[panel]
				if pf ~= nil and pf ~= panel and find_pane(cx, pf) ~= nil then
					cx.layout:focus(pf)
				end
			end
			return
		end
		local new_cwd = if f ~= panel then fi.cwd or "" else ""
		send_panel(cx, panel, {
			ev = "action",
			id = "main",
			act = "open=" .. mode .. ":" .. new_cwd,
			value = mode .. ":" .. new_cwd,
		})
		cx.layout:focus(panel)
		last_mode[panel] = mode
		if f ~= panel then
			prev_focus[panel] = f
		end
		sync_panels(cx, panel)
		return
	end

	local new_pane = cx.layout:split(edge, "left", { block = KIND, args = { mode, fi.cwd or "" } })
	if new_pane == nil then
		-- Tern 0.9.5 can return nil from split for some live pane ids; open beside the focused pane instead.
		new_pane = cx:new_block(KIND, { mode, fi.cwd or "" }, "split")
	end
	if new_pane == nil then
		cx:toast("error", "Projects block unavailable", "tern plugin list")
		return
	end
	snap_width(cx, tab, new_pane, store.width())
	record_share(cx, tab, new_pane)
	store.set(store.COLLAPSED_KEY, false)
	last_mode[new_pane] = mode
	prev_focus[new_pane] = f
	sync_panels(cx, new_pane)
end

-- Opens a Projects sidebar at the left edge of the new `tab`, without taking focus, unless Settings turned
-- that off, the sidebar was last hidden/tiled, or the tab already holds one.
local function auto_sidebar(cx: WindowCx, tab: number)
	local rail = store.collapse_style() == "rail" and store.get(store.COLLAPSED_KEY) == true
	if not store.auto_tabs() or (not rail and store.get(store.COLLAPSED_KEY) == true) then
		return
	end
	for _, p in cx.session:panes() do
		if p.block == KIND and p.tab == tab then
			return
		end
	end
	local edge = leaves(cx, tab)[1]
	local info = if edge ~= nil then find_pane(cx, edge) else nil
	if edge == nil or info == nil then
		return
	end
	local pane = cx.layout:split(edge, "left", { block = KIND, args = { "projects", info.cwd or "" } }, { focus = false })
	if pane ~= nil then
		last_mode[pane] = "projects"
		if rail then
			rail_panes[pane] = true
			if not snap_width(cx, tab, pane, store.COLLAPSED) then
				cx.layout:resize(pane, "right", -1000)
			end
		else
			snap_width(cx, tab, pane, store.width())
		end
		record_share(cx, tab, pane)
		sync_panels(cx, pane)
	end
end

-- Parked deck management ---------------------------------------------------------------------

local function close_parked(cx: WindowCx, include_working: boolean): (number, number)
	local agents = agent_map(cx)
	local closed, kept = 0, 0
	for _, p in cx.session:panes() do
		if p.parked and p.block ~= KIND then
			local st = pane_state(p, agents[p.pane])
			if not include_working and st == "working" then
				kept += 1
			else
				cx.layout:close(p.pane)
				closed += 1
			end
		end
	end
	sync_panels(cx)
	return closed, kept
end

local function handle_pane_route(cx: WindowCx, sidebar: PaneInfo, query: string)
	local op = param(query, "op") or ""
	if op == "close-idle-parked" or op == "close-all-parked" then
		local closed, kept = close_parked(cx, op == "close-all-parked")
		if closed > 0 then
			cx:toast(
				"success",
				"Closed " .. fmt.plural(closed, "parked pane"),
				if kept > 0 then "Kept " .. fmt.plural(kept, "working chat") .. " alive." else nil
			)
		elseif kept > 0 then
			cx:toast("info", "All parked panes are working", "Right-click a specific tile to close it anyway.")
		end
		return
	end
	local raw_pane = param(query, "pane") or ""
	local pane_id = if string.match(raw_pane, "^%d+$") then tonumber(raw_pane) else nil
	local target = if pane_id ~= nil then find_pane(cx, pane_id) else nil
	if target == nil or target.block == KIND then
		return
	end
	if op == "close" then
		cx.layout:close(target.pane)
		sync_panels(cx)
	elseif op == "park" then
		local tab = target.tab
		if not target.parked and tab ~= nil and #leaves(cx, tab) >= 2 then
			local parked, err = cx.layout:park(target.pane)
			if not parked then
				cx:toast("error", "Could not park pane", tostring(err or "Tern did not park the pane."))
				return
			end
			sync_panels(cx)
		else
			cx:toast("info", "Cannot park the only pane in a tab", "Open another chat or split beside it first.")
		end
	elseif op == "show" then
		local place = param(query, "place") or "main"
		-- A running pane can't be handed to another window here.
		if not PLACES[place] or place == "window" then return end
		local tab = sidebar.tab :: number
		local main = main_pane(cx, tab)
		if show_open(cx, target, sidebar.pane, main, place) then
			finish_open(cx, sidebar, main, target.pane, place)
		else
			cx:toast("error", "Could not show pane", "Tern did not place the pane.")
		end
	end
end

-- Opens a quick picker to close unwanted parked tiles without unparking them, even when the sidebar is hidden.
local function pick_parked_to_close(cx: WindowCx)
	local agents = agent_map(cx)
	local map = open_chats()
	local saved_title: { [number]: string } = {}
	for _, entry in map do
		if type(entry) == "table" and type(entry.pane) == "number" and type(entry.title) == "string" then
			saved_title[entry.pane] = entry.title
		end
	end
	local rows: { PickItem } = {}
	local idle_n, working_n = 0, 0
	for _, p in cx.session:panes() do
		if p.parked and p.block ~= KIND then
			local ag = agents[p.pane]
			local st = pane_state(p, ag)
			if st == "working" then working_n += 1 else idle_n += 1 end
			local cmd = if ag ~= nil and type(ag.command) == "string" then ag.command elseif p.running ~= nil then p.running.line else nil
			local agent = infer_agent(cmd, p.program)
			local cwd = if type(p.cwd) == "string" then p.cwd else ""
			local label = saved_title[p.pane]
			if label == nil or label == "" then
				label = if p.title ~= "" then p.title elseif cwd ~= "" then fmt.basename(cwd) else (p.program or "Pane")
			end
			local status = if st == "working" then "Working" elseif st == "waiting" then "Waiting" elseif st == "exited" then "Exited" else "Idle"
			table.insert(rows, {
				label = label,
				detail = status .. (if cwd ~= "" then " · " .. fmt.path(cwd) else ""),
				group = "Parked tiles — Enter closes without opening",
				icon = if agent ~= nil then fmt.agent_icon(agent) elseif p.kind == "file" then "file" else "terminal",
				op = "one",
				pane = p.pane,
			})
		end
	end
	if #rows == 0 then
		cx:toast("info", "No parked panes", "Nothing is parked in the deck right now.")
		return
	end
	local items: { PickItem } = {}
	if idle_n > 1 then
		table.insert(items, {
			label = "Close all idle parked panes (" .. tostring(idle_n) .. ")",
			detail = if working_n > 0 then "Keeps " .. fmt.plural(working_n, "working chat") else "Closes every parked tile",
			group = "Batch cleanup",
			icon = "trash",
			op = "idle",
		})
	end
	for _, r in rows do
		table.insert(items, r)
	end
	cx:pick({
		items = items,
		placeholder = "Filter parked tiles to close…",
		icon = "layers",
		action = "close",
	}):next(function(choice, _err, later)
		if choice == nil or later == nil then return end
		if choice.op == "idle" then
			local closed, kept = close_parked(later, false)
			if closed > 0 then
				later:toast("success", "Closed " .. fmt.plural(closed, "parked pane"), if kept > 0 then "Kept " .. fmt.plural(kept, "working chat") .. " alive." else nil)
			end
		elseif choice.op == "one" and type(choice.pane) == "number" then
			local info = find_pane(later, choice.pane)
			if info ~= nil and info.block ~= KIND then
				later.layout:close(choice.pane)
				sync_panels(later)
			end
		end
	end)
end

-- User overrides take precedence over plugin defaults. Migrate only exact old actions.
local function migrate_keybinds(cx: WindowCx)
	local replacements = {
		["plugin.tern-sessions.sessions"] = "plugin.tern-projects.projects",
		["plugin.tern-sessions.search"] = "plugin.tern-projects.search",
	}
	for chord, value in cx.settings:keybinds() do
		if type(value) == "string" then
			local replacement = replacements[value]
			if replacement ~= nil then cx.settings:bind(chord, replacement) end
		else
			local changed = false
			local actions: { string } = {}
			for _, action in value do
				local replacement = replacements[action]
				table.insert(actions, replacement or action)
				if replacement ~= nil then changed = true end
			end
			if changed then cx.settings:bind(chord, actions) end
		end
	end
end

tern.on("window_start", function(cx: WindowCx)
	migrate_keybinds(cx)
	local is_rail_style = store.collapse_style() == "rail"
	local collapsed = store.get(store.COLLAPSED_KEY) == true
	for _, p in cx.session:panes() do
		if p.block == KIND and not p.parked and not p.floating and p.tab ~= nil then
			local share = record_share(cx, p.tab, p.pane)
			if is_rail_style and ((share ~= nil and share <= 0.11) or (share == nil and collapsed)) then
				rail_panes[p.pane] = true
			end
		end
	end
	sync_panels(cx, nil, true)
	take_window_launch(cx)
end)

tern.command({
	id = "projects",
	title = "Projects",
	icon = "folder",
	keys = { if tern.runtime.os == "macos" then "cmd+alt+s" else "ctrl+alt+s" },
	run = function(cx)
		migrate_keybinds(cx)
		toggle(cx, "projects")
	end,
})

tern.command({
	id = "search",
	title = "Projects: Search",
	icon = "search",
	keys = { if tern.runtime.os == "macos" then "ctrl+alt+cmd+s" else "ctrl+alt+shift+s" },
	run = function(cx)
		migrate_keybinds(cx)
		toggle(cx, "search")
	end,
})

tern.command({
	id = "settings",
	title = "Projects: Settings",
	icon = "settings",
	run = function(cx) toggle(cx, "settings") end,
})

tern.command({
	id = "parked",
	title = "Projects: Close Parked Panes…",
	icon = "layers",
	available = function(cx)
		for _, p in cx.session:panes() do
			if p.parked and p.block ~= KIND then return true end
		end
		return false
	end,
	run = function(cx) pick_parked_to_close(cx) end,
})

-- The chat focused last in a tab is where Open in Main and the splits go.
tern.on("focus", function(ev: FocusEvent, cx: WindowCx)
	if tiled_chat(find_pane(cx, ev.pane), ev.tab) then
		main_of[ev.tab] = ev.pane
	end
	sync_panels(cx)
end)

-- Dragging a floating Tile sidebar into a split docks it back at the left edge at its remembered width.
tern.on("float_moved", function(ev: FloatMovedEvent, cx: WindowCx)
	if ev.docked ~= nil then
		local p = find_pane(cx, ev.pane)
		if p ~= nil and p.block == KIND then
			dock_sidebar(cx, ev.pane, ev.tab)
		end
	end
	sync_panels(cx)
end)

-- Clean up tracking state when a pane or tab closes.
tern.on("pane_closed", function(ev: PaneEvent, cx: WindowCx)
	last_mode[ev.pane] = nil
	prev_focus[ev.pane] = nil
	parked_from[ev.pane] = nil
	was_parked[ev.pane] = nil
	nudged[ev.pane] = nil
	rail_panes[ev.pane] = nil
	last_share[ev.pane] = nil
	last_live_sig[ev.pane] = nil
	for tab, pane in main_of do
		if pane == ev.pane then
			main_of[tab] = nil
		end
	end
	forget(ev.pane)
	-- A sidebar left alone in its tab fills it; that width is no choice of the user's.
	for _, p in cx.session:panes() do
		if p.block == KIND and p.tab ~= nil and #leaves(cx, p.tab) == 1 then
			last_share[p.pane] = nil
			send_panel(cx, p.pane, { ev = "action", id = "main", act = "sidebar-hold" })
		end
	end
	sync_panels(cx)
end)

-- A sidebar hidden from a closing tab has nowhere to return; close it rather than keep it parked.
tern.on("tab_closed", function(ev: TabEvent, cx: WindowCx)
	main_of[ev.tab] = nil
	new_tabs[ev.tab] = nil
	sidebar_tabs[ev.tab] = nil
	for pane, tab in parked_from do
		if tab == ev.tab then
			parked_from[pane] = nil
			local info = find_pane(cx, pane)
			if info ~= nil and info.block == KIND and info.parked then
				cx.layout:close(pane)
			end
		end
	end
	sync_panels(cx)
end)

-- New tabs get the sidebar at their left edge. A tab's first pane may arrive before or after the tab's own
-- event (and `cx` is gone once a handler returns), so whichever comes second docks it.
local function dock_new(cx: WindowCx, tab: number)
	local ok, err = pcall(auto_sidebar, cx, tab)
	if not ok then
		tern.log.warn("tern-projects: couldn't open the sidebar in a new tab", err)
	end
end

tern.on("tab_created", function(ev: TabEvent, cx: WindowCx)
	if leaves(cx, ev.tab)[1] ~= nil then
		dock_new(cx, ev.tab)
	else
		new_tabs[ev.tab] = true
	end
end)

tern.on("pane_created", function(ev: PaneEvent, cx: WindowCx)
	local info = find_pane(cx, ev.pane)
	local tab = if info ~= nil then info.tab else nil
	if tab ~= nil and new_tabs[tab] then
		new_tabs[tab] = nil
		dock_new(cx, tab)
	end
	sync_panels(cx)
end)

local function schedule_sync()
	if sync_scheduled then
		return
	end
	sync_scheduled = true
	local gen = sync_gen
	tern.timer(60, function(later: WindowCx?)
		if sync_gen ~= gen then
			return
		end
		sync_scheduled = false
		if later ~= nil then
			sync_panels(later, nil, true)
		end
	end)
end

for _, ev_name in { "cwd", "title", "command_started", "command_finished", "agent_state", "agent_finished" } do
	tern.on(ev_name, function(_ev: any, _cx: WindowCx)
		schedule_sync()
	end)
end

-- The status line (when the status bar is on) offers Projects in tabs without a sidebar, and a Parked
-- counter when parked tiles exist so they can be closed in one picker without unparking.
tern.chrome.status(function(pane: StatusPaneInfo): { StatusSegment }?
	local segs: { StatusSegment } = {}
	if pane.tab ~= nil and not sidebar_tabs[pane.tab] then
		table.insert(segs, { text = "Projects", icon = "folder", tone = "muted", command = "plugin.tern-projects.projects" })
	end
	if parked_count > 0 then
		table.insert(segs, { text = "Parked · " .. tostring(parked_count), icon = "layers", tone = "muted", command = "plugin.tern-projects.parked" })
	end
	return if #segs > 0 then segs else nil
end)


local function publish_shortcuts(cx: WindowCx, pane: number)
	local ok, keymap = pcall(function() return cx.actions:keys() end)
	local bindings: { [string]: { string } } = { projects = {}, search = {}, settings = {} }
	if ok then
		for chord, actions in keymap do
			for _, id in actions do
				local name = string.match(id, "^plugin%.tern%-projects%.([a-z]+)$")
				if name and bindings[name] then
					table.insert(bindings[name], chord)
				end
			end
		end
		for _, chords in bindings do
			table.sort(chords)
		end
	end
	send_panel(cx, pane, {
		ev = "action",
		id = "main",
		act = "shortcut-state",
		value = tern.json.encode(if ok then { bindings = bindings } else { error = tostring(keymap) }),
	})
end

-- Panel-generated requests carry a shared capability token (`sidebar.auth`) and name their `src` panel pane,
-- so right-clicking or clicking buttons in an unfocused sidebar works while links in terminal/chat output can
-- never forge a launch, close or resize.
tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local route, q = string.match(link.url, "^tern%-projects://([a-z]+)%?(.*)$")
	if route ~= "resume" and route ~= "launch" and route ~= "sidebar" and route ~= "pane" and route ~= "shortcuts" and route ~= "keyboard" and route ~= "keyconfig" then return nil end
	local query = q :: string
	local expected = store.get(store.AUTH_KEY)
	if type(expected) ~= "string" or expected == "" or param(query, "tok") ~= expected then
		return { handled = true }
	end
	local src = tonumber(param(query, "src") or "")
	if src == nil and route == "sidebar" then
		src = tonumber(param(query, "pane") or "")
	end
	local from = src or link.pane
	local origin = find_pane(cx, from)
	if origin == nil or origin.block ~= KIND or origin.tab == nil then
		return { handled = true }
	end
	if route == "shortcuts" or route == "keyboard" or route == "keyconfig" then
		if route == "shortcuts" then
			publish_shortcuts(cx, origin.pane)
		elseif route == "keyconfig" then
			cx:command("open_config")
		else
			cx:command("preferences")
			cx:toast("info", "Customize Projects shortcuts", "Choose Keyboard and search for Projects.")
		end
		return { handled = true }
	end
	if route == "sidebar" then
		local state, cols = param(query, "state"), param(query, "cols")
		if state == "paste" then
			-- Tern delivers the clipboard as a paste key. Never paste into a different pane.
			if cx.session:focused() == origin.pane then cx:action("paste") end
		elseif state == "sync" then
			local rail_param = param(query, "rail")
			if rail_param == "1" then
				rail_panes[origin.pane] = true
			elseif rail_param == "0" then
				rail_panes[origin.pane] = nil
			end
			if last_share[origin.pane] == nil and origin.tab ~= nil then
				record_share(cx, origin.tab, origin.pane)
			end
			sync_panels(cx, origin.pane)
		elseif state == "resized" and cols ~= nil and string.match(cols, "^[1-9]%d?%d?$") then
			handle_sidebar_resized(cx, origin.pane, tonumber(cols) :: number)
		elseif (state == "collapse" or state == "expand" or state == "fit") and (cols == nil or string.match(cols, "^[1-9]%d?%d?$")) then
			size_sidebar(cx, origin.pane, state, if cols ~= nil then tonumber(cols) else nil, param(query, "rail") == "1")
		end
		return { handled = true }
	end
	if route == "pane" then
		handle_pane_route(cx, origin, query)
		return { handled = true }
	end
	if cx.hosts:current().kind ~= "local" then
		cx:toast("error", "Cannot launch a local chat on a remote host", "Switch to the local host first.")
		return { handled = true }
	end
	local cwd = param(query, "cwd") or ""
	local cmd = param(query, "cmd") or ""
	if cmd == "" or cwd == "" or string.find(cwd, "[%z\r\n]") or string.find(cmd, "[%z\r\n]") then
		cx:toast("error", "Invalid chat launch", "The working directory or command is missing or invalid.")
		return { handled = true }
	end
	local place = param(query, "place") or "main"
	local uid = if route == "resume" then param(query, "uid") else nil
	local title = param(query, "title")
	if not PLACES[place] or (uid ~= nil and (uid == "" or #uid > 256 or string.find(uid, "[%c&]") ~= nil)) then
		cx:toast("error", "Invalid chat launch", "The placement or chat ID is invalid.")
		return { handled = true }
	end
	-- Session ids: up to 64 plain ids (letters, digits, `-`, `_`), comma separated.
	local sessions: { string }? = nil
	local raw = if route == "resume" then param(query, "sessions") else nil
	if raw ~= nil then
		local list: { string } = {}
		for id in string.gmatch(raw, "[^,]+") do
			if #id > 128 or string.find(id, "^[%w_%-]+$") == nil or #list >= 64 then
				cx:toast("error", "Invalid chat launch", "The chat's session ids are invalid.")
				return { handled = true }
			end
			table.insert(list, id)
		end
		sessions = if #list > 0 then list else nil
	end
	if route == "resume" then
		local ok_ag, agents = pcall(function() return cx.settings:get("agents") end)
		cmd = resume.command(cmd, (if ok_ag and type(agents) == "table" then agents else {}) :: any)
	end
	-- omp's classic renderer, for chats whose screen Tern's native surface drops (the pane stays blank).
	-- Tern runs the command line in the platform shell: PowerShell on Windows, sh elsewhere.
	if param(query, "classic") == "1" and string.match(cmd, "^omp%s") then
		cmd = (if tern.runtime.os == "windows" then "$env:PI_TUI_NATIVE='0'; " else "PI_TUI_NATIVE=0 ") .. cmd
	end
	open_chat(cx, origin, { cwd = cwd, cmd = cmd, place = place, uid = uid, title = title, sessions = sessions })
	return { handled = true }
end)
