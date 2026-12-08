-- Plugins (All) tab: plugins grouped by their pack.status display group, in
-- the fixed order Installing, Updating, Building, Queued, Not Installed,
-- Loaded, Installed (Not Loaded), Errors.
local state = require("pack.state")
local status = require("pack.status")

local M = {}

-- R: the pack.ui.render module (search matching, inline details).
function M.render(
	R,
	lines,
	highlights,
	search_term,
	config_ref,
	expanded_plugins,
	selected_plugins,
	plugin_map,
	show_select_ui
)
	local plugins = state.get_plugins()
	local groups = {}
	for _, g in ipairs(status.GROUPS) do
		groups[g] = {}
	end

	for _, p in pairs(plugins) do
		if not p.disabled then
			if R.matches_search(p, search_term) then
				table.insert(groups[status.group(p)], p)
			end
		end
	end

	for _, list in pairs(groups) do
		table.sort(list, function(a, b)
			return a.name < b.name
		end)
	end

	local has_selections = next(selected_plugins) ~= nil

	local function render_group(name, list, icon, hl_group)
		if #list > 0 then
			local total_time_str = ""
			if name == "Loaded" then
				local total_time = 0
				for _, p in ipairs(list) do
					if p.load_time then
						total_time = total_time + p.load_time
					end
				end
				if total_time > 0 then
					if total_time < 1 then
						total_time_str = string.format(" (%.2fms)", total_time)
					else
						total_time_str = string.format(" (%.1fms)", total_time)
					end
				end
			end
			table.insert(lines, string.format("  %s (%d)%s", name, #list, total_time_str))
			table.insert(highlights, { line = #lines - 1, col_start = 2, col_end = -1, hl = "Title" })
			for _, p in ipairs(list) do
				local is_selected = selected_plugins[p.name] == true
				local render_checkbox = show_select_ui or has_selections or is_selected
				local sel_prefix = render_checkbox and (is_selected and "[✓] " or "[ ] ") or ""
				local expand_icon = expanded_plugins[p.name] and "▼" or "▶"
				local time_str = ""
				if p.load_time then
					if p.load_time < 1 then
						time_str = string.format(" (%.2fms)", p.load_time)
					else
						time_str = string.format(" (%.1fms)", p.load_time)
					end
				end
				local outdated_sign = ""
				if p.behind and p.behind > 0 then
					outdated_sign = string.format("  ↺ %d commit%s behind", p.behind, p.behind > 1 and "s" or "")
				end
				local build_status = ""
				if status.display(p) == "building" then
					if p.build_progress then
						build_status = string.format(
							"  [%d/%d: %s]",
							p.build_progress.current,
							p.build_progress.total,
							p.build_progress.desc
						)
					elseif p.last_build_line then
						build_status = string.format("  (%s)", p.last_build_line)
					end
				end
				local tag = (p.managed == false) and "  (native)" or ""
				local line = string.format(
					"    %s%s %s %s%s%s%s%s",
					sel_prefix,
					expand_icon,
					icon,
					p.name,
					time_str,
					outdated_sign,
					build_status,
					tag
				)
				table.insert(lines, line)
				plugin_map[#lines] = p

				local col_offset = 4
				if render_checkbox then
					table.insert(highlights, {
						line = #lines - 1,
						col_start = col_offset,
						col_end = col_offset + #sel_prefix,
						hl = is_selected and "DiagnosticOk" or "Comment",
					})
					col_offset = col_offset + #sel_prefix
				end

				table.insert(highlights, {
					line = #lines - 1,
					col_start = col_offset,
					col_end = col_offset + #expand_icon + 1,
					hl = "Comment",
				})
				local icon_start = col_offset + #expand_icon + 1
				local icon_end = icon_start + #icon
				table.insert(
					highlights,
					{ line = #lines - 1, col_start = icon_start, col_end = icon_end, hl = hl_group }
				)

				local name_end = icon_end + 1 + #p.name
				if time_str ~= "" then
					table.insert(
						highlights,
						{ line = #lines - 1, col_start = name_end, col_end = name_end + #time_str, hl = "Comment" }
					)
				end
				local curr_pos = name_end + #time_str
				if outdated_sign ~= "" then
					table.insert(highlights, {
						line = #lines - 1,
						col_start = curr_pos,
						col_end = curr_pos + #outdated_sign,
						hl = "DiagnosticWarn",
					})
					curr_pos = curr_pos + #outdated_sign
				end
				if p.managed == false then
					table.insert(
						highlights,
						{ line = #lines - 1, col_start = curr_pos, col_end = curr_pos + #tag, hl = "Comment" }
					)
				end

				R.add_plugin_details(p, lines, highlights, "      ", expanded_plugins, plugin_map)
			end
			table.insert(lines, "")
		end
	end

	render_group("Installing", groups.installing, config_ref.ui.icons.sync, "DiagnosticWarn")
	render_group("Updating", groups.updating, config_ref.ui.icons.sync, "DiagnosticWarn")
	render_group("Building", groups.building, config_ref.ui.icons.sync, "DiagnosticWarn")
	render_group("Queued", groups.queued, config_ref.ui.icons.queued, "Comment")
	render_group("Not Installed", groups.missing, config_ref.ui.icons.not_loaded, "DiagnosticWarn")
	render_group("Loaded", groups.loaded, config_ref.ui.icons.loaded, "DiagnosticOk")
	render_group("Installed (Not Loaded)", groups.installed, config_ref.ui.icons.loaded, "DiagnosticInfo")
	render_group("Errors", groups.error, config_ref.ui.icons.error, "DiagnosticError")
end

return M
