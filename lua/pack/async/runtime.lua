-- Shared plumbing for the async engine: per-plugin log capture, a debounced
-- dashboard repaint, the git runner bound to the engine's limits, and the
-- activity counter for read-only probes (outdated checks).
local M = {}

local ui_update_timer = nil

function M.ui_update()
	if not package.loaded["pack.ui"] or ui_update_timer then
		return
	end
	ui_update_timer = vim.defer_fn(function()
		ui_update_timer = nil
		if package.loaded["pack.ui"] then
			require("pack.ui").update()
		end
	end, 50)
end

local function progress_prefix(line)
	if type(line) ~= "string" then
		return nil
	end
	local trimmed = vim.trim(line)
	local prefix = trimmed:match("^(remote:%s*[^:]+:)")
	if prefix then
		return prefix
	end
	if trimmed:match("^Cloning into") then
		return "Cloning into"
	end
	if trimmed:match("^%s*%d+%%") or trimmed:match("^%[%s*%d+%%") then
		return "progress_percent"
	end
	return nil
end

-- Append a line to plugin.log; consecutive progress lines of the same kind
-- (git's "Receiving objects: 42%") overwrite each other instead of piling up.
function M.append_log(plugin, line)
	if not line or line == "" then
		return
	end
	plugin.log = plugin.log or {}
	local new_prefix = progress_prefix(line)
	if new_prefix and #plugin.log > 0 and progress_prefix(plugin.log[#plugin.log]) == new_prefix then
		plugin.log[#plugin.log] = line
		M.ui_update()
		return
	end
	table.insert(plugin.log, line)
	if #plugin.log > require("pack.async").max_log_lines then
		table.remove(plugin.log, 1)
	end
	M.ui_update()
end

-- git(plugin, args, cwd, on_done(code, output)) with the engine's timeout.
function M.git(plugin, args, cwd, on_done)
	local async = require("pack.async")
	require("pack.async.git").git(plugin, args, cwd, async.max_log_lines, async.git_timeout, M.append_log, on_done)
end

-- In-flight probe counter: lets the dashboard drive ONE spinner while
-- outdated checks run. Every begin must be paired with exactly one end.
local activity = 0

function M.begin_activity()
	activity = activity + 1
	M.ui_update()
	if package.loaded["pack.ui"] then
		require("pack.ui").ensure_spinner()
	end
end

function M.end_activity()
	if activity > 0 then
		activity = activity - 1
	end
	M.ui_update()
end

function M.is_active()
	return activity > 0
end

return M
