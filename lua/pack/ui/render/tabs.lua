local state = require("pack.state")
local status = require("pack.status")

local M = {}

-- Fallback "recent commits" for a plugin whose pending_commits haven't been
-- populated (e.g. mid-build). Loaded once per (dir, status) via vim.system and
-- cached, so repaints (spinner ticks every 100ms) never block on git.
local recent_commits = {}

local function recent_commits_for(p)
	local key = p.dir .. "\0" .. tostring(status.display(p))
	local entry = recent_commits[p.name]
	if entry and entry.key == key then
		return entry.commits
	end
	entry = { key = key, commits = nil }
	recent_commits[p.name] = entry
	local ok, err = pcall(
		vim.system,
		{ "git", "-C", p.dir, "log", "-5", "--format=%h %s (%cr)" },
		{ text = true },
		function(res)
			if res.code ~= 0 or vim.trim(res.stdout or "") == "" then
				return
			end
			local commits = {}
			for cl in res.stdout:gmatch("[^\r\n]+") do
				table.insert(commits, cl)
			end
			vim.schedule(function()
				if recent_commits[p.name] ~= entry then
					return
				end
				entry.commits = commits
				if package.loaded["pack.ui"] then
					pcall(require("pack.ui").update)
				end
			end)
		end
	)
	if not ok then
		vim.notify("pack.nvim: failed to read git log for " .. p.name .. ": " .. tostring(err), vim.log.levels.DEBUG)
	end
	return nil
end

function M.render_outdated_tab(
	lines,
	highlights,
	search_term,
	config_ref,
	expanded_plugins,
	selected_plugins,
	plugin_map,
	matches_search_fn,
	show_select_ui
)
	local outdated = {}
	for _, p in pairs(state.get_plugins()) do
		if not p.disabled then
			if status.is_outdated_listed(p) then
				if matches_search_fn(p, search_term) then
					table.insert(outdated, p)
				end
			end
		end
	end
	table.sort(outdated, function(a, b)
		return a.name < b.name
	end)

	if #outdated == 0 then
		table.insert(lines, "  No outdated plugins (press c to check)")
		return
	end

	table.insert(lines, "  Outdated (" .. #outdated .. ")")
	table.insert(highlights, { line = #lines - 1, col_start = 2, col_end = -1, hl = "Title" })

	local has_selections = next(selected_plugins) ~= nil

	for _, p in ipairs(outdated) do
		local is_selected = selected_plugins[p.name] == true
		local render_checkbox = show_select_ui or has_selections or is_selected
		local sel_prefix = render_checkbox and (is_selected and "[✓] " or "[ ] ") or ""
		local expand_icon = expanded_plugins[p.name] and "▼" or "▶"
		local word = status.display(p)
		local suffix = (word == "updating") and "updating…"
			or (word == "building") and (p.build_progress and string.format(
				"building… [%d/%d: %s]",
				p.build_progress.current,
				p.build_progress.total,
				p.build_progress.desc
			) or "building…")
			or (word == "queued_update") and "queued…"
			or ((p.behind or 0) .. " behind")
		table.insert(
			lines,
			string.format("    %s%s %s %s — %s", sel_prefix, expand_icon, config_ref.ui.icons.sync, p.name, suffix)
		)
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

		table.insert(
			highlights,
			{ line = #lines - 1, col_start = col_offset, col_end = col_offset + #expand_icon + 1, hl = "Comment" }
		)
		local icon_start = col_offset + #expand_icon + 1
		table.insert(highlights, {
			line = #lines - 1,
			col_start = icon_start,
			col_end = icon_start + #config_ref.ui.icons.sync,
			hl = "DiagnosticWarn",
		})

		if expanded_plugins[p.name] then
			local branch_suffix = p.upstream_branch and (" (" .. p.upstream_branch .. ")") or ""
			table.insert(lines, "      Path:            " .. p.dir)
			plugin_map[#lines] = p
			table.insert(lines, "      Source:          " .. p.url)
			plugin_map[#lines] = p
			table.insert(lines, "      Revision before: " .. (p.revision_before or "?"))
			plugin_map[#lines] = p
			table.insert(lines, "      Revision after:  " .. (p.revision_after or "?") .. branch_suffix)
			plugin_map[#lines] = p

			local commits = p.pending_commits
			if not commits and p.dir and p.dir ~= "" and vim.fn.isdirectory(vim.fs.joinpath(p.dir, ".git")) == 1 then
				commits = recent_commits_for(p)
			end

			if commits and #commits > 0 then
				table.insert(lines, "")
				plugin_map[#lines] = p
				table.insert(lines, "      Pending updates:")
				plugin_map[#lines] = p
				for _, commit in ipairs(commits) do
					table.insert(lines, "      > " .. commit)
					plugin_map[#lines] = p
					table.insert(highlights, { line = #lines - 1, col_start = 6, col_end = -1, hl = "Comment" })
				end
			end

			if p.log and #p.log > 0 then
				table.insert(lines, "")
				plugin_map[#lines] = p
				table.insert(lines, "      Log:")
				plugin_map[#lines] = p
				local start_idx = math.max(1, #p.log - 7)
				for i = start_idx, #p.log do
					table.insert(lines, "        " .. p.log[i])
					plugin_map[#lines] = p
					table.insert(highlights, { line = #lines - 1, col_start = 8, col_end = -1, hl = "Comment" })
				end
			end

			table.insert(lines, "")
			plugin_map[#lines] = p
		end
	end
end

function M.render_disabled_tab(
	lines,
	highlights,
	search_term,
	config_ref,
	expanded_plugins,
	selected_plugins,
	plugin_map,
	matches_search_fn,
	add_details_fn,
	show_select_ui
)
	local disabled = {}
	for _, p in pairs(state.get_plugins()) do
		if p.disabled then
			if matches_search_fn(p, search_term) then
				table.insert(disabled, p)
			end
		end
	end
	table.sort(disabled, function(a, b)
		return a.name < b.name
	end)

	if #disabled == 0 then
		table.insert(lines, "  No disabled plugins")
		return
	end

	table.insert(lines, "  Disabled (" .. #disabled .. ")")
	table.insert(highlights, { line = #lines - 1, col_start = 2, col_end = -1, hl = "Title" })

	local has_selections = next(selected_plugins) ~= nil

	for _, p in ipairs(disabled) do
		local is_selected = selected_plugins[p.name] == true
		local render_checkbox = show_select_ui or has_selections or is_selected
		local sel_prefix = render_checkbox and (is_selected and "[✓] " or "[ ] ") or ""
		local expand_icon = expanded_plugins[p.name] and "▼" or "▶"
		local tag = (p.managed == false) and "  (native)" or ""
		local line = string.format("    %s%s %s%s (%s)", sel_prefix, expand_icon, p.name, tag, status.display(p))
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

		table.insert(
			highlights,
			{ line = #lines - 1, col_start = col_offset, col_end = col_offset + #expand_icon + 1, hl = "Comment" }
		)
		if p.managed == false then
			local tag_start = col_offset + #expand_icon + 1 + #p.name
			table.insert(
				highlights,
				{ line = #lines - 1, col_start = tag_start, col_end = tag_start + #tag, hl = "Comment" }
			)
		end
		add_details_fn(p, lines, highlights, "      ", expanded_plugins, plugin_map)
	end
end

return M
