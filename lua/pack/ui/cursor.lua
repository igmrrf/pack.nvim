-- Dashboard cursor anchoring across repaints: remember which plugin (and how
-- far into its expanded details) the cursor was on, then put it back on the
-- same plugin after the buffer is re-rendered.
local M = {}

-- Snapshot before a repaint. plugin_map: buffer line -> plugin.
function M.capture(win_id, plugin_map)
	if not (win_id and vim.api.nvim_win_is_valid(win_id)) then
		return nil
	end
	local cursor = vim.api.nvim_win_get_cursor(win_id)
	local line = cursor[1]
	local plugin = plugin_map[line]
	local header = nil
	if plugin then
		for i = line, 1, -1 do
			if plugin_map[i] and plugin_map[i].name == plugin.name then
				header = i
			else
				break
			end
		end
	end
	return {
		cursor = cursor,
		name = plugin and plugin.name or nil,
		offset = header and (line - header) or 0,
	}
end

local function first_plugin_line(lines, plugin_map)
	for i = 1, #lines do
		if plugin_map[i] then
			return i
		end
	end
	return 1
end

-- Re-anchor onto the same plugin: an async status change above it (a plugin
-- finishing/collapsing, an inline log growing) shifts its row, and clamping
-- the raw line number would silently land on a different plugin.
local function reanchor(anchor, lines, plugin_map)
	local cursor = anchor.cursor
	if anchor.name then
		local first, last
		for i = 1, #lines do
			if plugin_map[i] and plugin_map[i].name == anchor.name then
				first = first or i
				last = i
			end
		end
		if first then
			cursor[1] = math.min(first + anchor.offset, last)
			return cursor
		end
	end
	cursor[1] = math.max(1, math.min(cursor[1], #lines))
	return cursor
end

-- Restore after a repaint; jump=true lands on the first plugin instead.
function M.restore(win_id, anchor, lines, plugin_map, jump)
	if not (anchor and win_id and vim.api.nvim_win_is_valid(win_id)) then
		return
	end
	local cursor = anchor.cursor
	if jump then
		cursor[1] = first_plugin_line(lines, plugin_map)
	else
		cursor = reanchor(anchor, lines, plugin_map)
	end
	pcall(vim.api.nvim_win_set_cursor, win_id, cursor)
	if jump then
		pcall(vim.api.nvim_win_call, win_id, function()
			vim.cmd("normal! zt")
		end)
	end
end

return M
