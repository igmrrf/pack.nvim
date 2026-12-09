local state = require("pack.state")

local M = {}

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local spinner_idx = 1
local spinner_timer = nil

-- Busy/label vocabulary lives in pack.status; in-flight work in pack.job.
local status = require("pack.status")

function M.work_in_progress()
	if package.loaded["pack.async"] and require("pack.async").is_busy() then
		return true
	end
	if require("pack.job").is_busy() then
		return true
	end
	for _, p in pairs(state.get_plugins()) do
		if p.checking then
			return true
		end
	end
	return false
end

function M.stop_spinner()
	if spinner_timer then
		pcall(vim.fn.timer_stop, spinner_timer)
		spinner_timer = nil
	end
end

-- Idempotent: starts the 100ms tick if work is in progress and no timer runs.
-- The tick re-derives activity from state each time and stops itself once idle.
function M.ensure_spinner(buf_id, update_ui_cb)
	if spinner_timer then
		return
	end
	if not (buf_id and vim.api.nvim_buf_is_valid(buf_id)) or not M.work_in_progress() then
		return
	end
	spinner_timer = vim.fn.timer_start(100, function()
		if not (buf_id and vim.api.nvim_buf_is_valid(buf_id)) or not M.work_in_progress() then
			M.stop_spinner()
			update_ui_cb()
			return
		end
		spinner_idx = (spinner_idx % #SPINNER_FRAMES) + 1
		update_ui_cb()
		pcall(vim.cmd, "redraw")
	end, { ["repeat"] = -1 })
end

function M.get_status_line(win_width)
	if not M.work_in_progress() then
		return "", false
	end
	local status_str = SPINNER_FRAMES[spinner_idx] .. " " .. status.activity_label(state.get_plugins())
	local status_pad = math.max(0, math.floor((win_width - vim.fn.strdisplaywidth(status_str)) / 2))
	return string.rep(" ", status_pad) .. status_str, true, status_pad
end

-- Append the status line (or a blank spacer) to the dashboard; returns
-- whether work is in progress.
function M.render_status_line(lines, highlights, win_width)
	local line, active, pad = M.get_status_line(win_width)
	table.insert(lines, active and line or "")
	if active then
		table.insert(highlights, { line = #lines - 1, col_start = pad, col_end = -1, hl = "DiagnosticWarn" })
	end
	return active
end

return M
