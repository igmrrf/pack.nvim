local M = {}

M.KEYMAP_HELP = {
	{ key = "?", desc = "show this help popup" },
	{ key = "q", desc = "close dashboard or popup" },
	{ key = "Tab / S-Tab", desc = "cycle tabs (Plugins -> Updates -> Disabled)" },
	{ key = "v", desc = "toggle selection UI / clear selection if items selected" },
	{ key = "Space", desc = "toggle item selection" },
	{ key = "S", desc = "sync all plugins (install missing, pull updates)" },
	{ key = "s", desc = "sync plugin under cursor" },
	{ key = "c", desc = "check for outdated plugins" },
	{ key = "U", desc = "update all outdated plugins" },
	{ key = "u", desc = "update plugin under cursor" },
	{ key = "d", desc = "delete plugin under cursor from disk" },
	{ key = "D", desc = "delete all disabled plugins from disk" },
	{ key = "x", desc = "toggle disable/enable plugin under cursor" },
	{ key = "<CR>", desc = "toggle inline details (on Updates tab: info & commits)" },
	{ key = "K", desc = "full details in popup (tailored per tab)" },
	{ key = "p", desc = "show startup profile" },
	{ key = "f", desc = "filter plugins (name, cat:category, tag:tag)" },
	{ key = "/", desc = "search buffer (standard Neovim search)" },
}

function M.inspect_oneline(value)
	if type(value) == "table" then
		local items = {}
		for _, v in ipairs(value) do
			table.insert(items, tostring(v))
		end
		return "{" .. table.concat(items, ", ") .. "}"
	end
	return tostring(value)
end

function M.trigger_summary(p)
	local parts = {}
	if p.cmd then
		table.insert(parts, "cmd:" .. M.inspect_oneline(p.cmd))
	end
	if p.event then
		table.insert(parts, "event:" .. M.inspect_oneline(p.event))
	end
	if p.ft then
		table.insert(parts, "ft:" .. M.inspect_oneline(p.ft))
	end
	if p.keys then
		table.insert(parts, "keys:" .. M.inspect_oneline(p.keys))
	end
	return #parts > 0 and table.concat(parts, " ") or nil
end

function M.metadata_lines(p)
	local lines = {}
	table.insert(lines, "dir:      " .. (p.dir ~= "" and p.dir or "(not installed)"))
	table.insert(lines, "url:      " .. p.url)

	local pin = p.commit or p.tag or p.branch or p.version or p.sem_version
	if pin then
		table.insert(lines, "pin:      " .. tostring(pin))
	end
	if p.rev then
		table.insert(lines, "rev:      " .. p.rev:sub(1, 7))
	end

	local triggers = M.trigger_summary(p)
	if triggers then
		table.insert(lines, "triggers: " .. triggers)
	end
	if p.dependencies and #p.dependencies > 0 then
		local dep_names = {}
		for _, dep in ipairs(p.dependencies) do
			if type(dep) == "string" then
				table.insert(dep_names, dep)
			elseif type(dep) == "table" then
				local name = dep.name or dep[1] or dep.src
				table.insert(dep_names, type(name) == "string" and name or tostring(name))
			else
				table.insert(dep_names, tostring(dep))
			end
		end
		if #dep_names > 0 then
			table.insert(lines, "deps:     " .. table.concat(dep_names, ", "))
		end
	end

	if p.category then
		table.insert(lines, "category: " .. tostring(p.category))
	end
	if p.tags and #p.tags > 0 then
		local tag_names = {}
		for _, tag in ipairs(p.tags) do
			table.insert(tag_names, tostring(tag))
		end
		if #tag_names > 0 then
			table.insert(lines, "tags:     " .. table.concat(tag_names, ", "))
		end
	end
	if p.build_progress and require("pack.status").display(p) == "building" then
		table.insert(
			lines,
			string.format(
				"build:    step %d/%d: %s",
				p.build_progress.current,
				p.build_progress.total,
				p.build_progress.desc
			)
		)
	end

	return lines
end

function M.quick_detail_lines(p)
	local is_busy = require("pack.status").is_running(p)
	if is_busy and p.log and #p.log > 0 then
		local lines = { "log:" }
		local start_idx = math.max(1, #p.log - 7)
		for i = start_idx, #p.log do
			table.insert(lines, "  " .. tostring(p.log[i]))
		end
		return lines
	end

	return M.metadata_lines(p)
end

-- Running plugins auto-expand (inline live log) and collapse once done,
-- unless the user toggled them explicitly.
function M.auto_expand(plugins, expanded, auto_expanded)
	local status = require("pack.status")
	for _, p in pairs(plugins) do
		local running = status.RUNNING[status.display(p)] == true
		if running and expanded[p.name] == nil then
			expanded[p.name] = true
			auto_expanded[p.name] = true
		elseif not running and auto_expanded[p.name] then
			auto_expanded[p.name] = nil
			expanded[p.name] = nil
		end
	end
end

function M.add_plugin_details(p, lines, highlights, indent, expanded_plugins, plugin_map)
	if expanded_plugins[p.name] then
		local detail_lines = M.quick_detail_lines(p)
		for _, dline in ipairs(detail_lines) do
			table.insert(lines, indent .. dline)
			plugin_map[#lines] = p
			table.insert(highlights, { line = #lines - 1, col_start = #indent, col_end = -1, hl = "Comment" })
		end
		table.insert(lines, "")
		plugin_map[#lines] = p
	end
end

function M.matches_search(p, term)
	if not term or term == "" then
		return true
	end
	local query = term:lower()

	local cat_query = query:match("^cat%s*:%s*(.*)") or query:match("^category%s*:%s*(.*)")
	if cat_query then
		return p.category and p.category:lower():find(cat_query, 1, true) ~= nil
	end

	local tag_query = query:match("^tag%s*:%s*(.*)") or query:match("^tags%s*:%s*(.*)")
	if tag_query then
		if not p.tags then
			return false
		end
		for _, t in ipairs(p.tags) do
			if t:lower():find(tag_query, 1, true) then
				return true
			end
		end
		return false
	end

	if p.name:lower():find(query, 1, true) then
		return true
	end
	if p.category and p.category:lower():find(query, 1, true) then
		return true
	end
	if p.tags then
		for _, t in ipairs(p.tags) do
			if t:lower():find(query, 1, true) then
				return true
			end
		end
	end
	return false
end

-- Plugins tab (grouped by display status); see render/all.lua.
function M.render_all_tab(...)
	return require("pack.ui.render.all").render(M, ...)
end

local tabs_mod = require("pack.ui.render.tabs")

function M.render_outdated_tab(
	lines,
	highlights,
	search_term,
	config_ref,
	expanded_plugins,
	selected_plugins,
	plugin_map,
	show_select_ui
)
	return tabs_mod.render_outdated_tab(
		lines,
		highlights,
		search_term,
		config_ref,
		expanded_plugins,
		selected_plugins,
		plugin_map,
		M.matches_search,
		show_select_ui
	)
end

function M.render_disabled_tab(
	lines,
	highlights,
	search_term,
	config_ref,
	expanded_plugins,
	selected_plugins,
	plugin_map,
	show_select_ui
)
	return tabs_mod.render_disabled_tab(
		lines,
		highlights,
		search_term,
		config_ref,
		expanded_plugins,
		selected_plugins,
		plugin_map,
		M.matches_search,
		M.add_plugin_details,
		show_select_ui
	)
end

return M
