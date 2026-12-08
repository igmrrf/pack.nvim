local state = require("pack.state")
local render = require("pack.ui.render")
local popup = require("pack.ui.popup")
local spinner_mod = require("pack.ui.spinner")
local actions_mod = require("pack.ui.actions")
local cursor_mod = require("pack.ui.cursor")

local M = {}

-- A settled job (install batch / update / build) gets a final repaint so the
-- spinner stops and an untouched auto-opened dashboard can auto-close.
require("pack.job").on_settled(function()
	vim.schedule(function()
		M.update()
	end)
end)

local win_id = nil
local buf_id = nil
local config_ref = nil
local plugin_map = {}
local ns_id = vim.api.nvim_create_namespace("pack")
local expanded_plugins = {}
local auto_expanded = {}
local initial_focus = false
local was_installing = false
local auto_opened_for_install = false

local selected_plugins = {}
local current_tab = "all"
local search_term = ""
local show_select_ui = false

local tabbar_mod = require("pack.ui.render.tabbar")
local window_mod = require("pack.ui.window")
local TAB_ORDER = tabbar_mod.TAB_ORDER

-- An auto-opened dashboard the user has touched (re-opened, filtered, switched
-- tabs, selected, expanded) is theirs: it must not be auto-closed on batch end.
local function adopt()
	auto_opened_for_install = false
end

function M.close()
	auto_opened_for_install = false
	if win_id and vim.api.nvim_win_is_valid(win_id) then
		pcall(vim.api.nvim_win_close, win_id, true)
		win_id = nil
		buf_id = nil
	end
	spinner_mod.stop_spinner()
	-- Proactively tear down the dashboard's own augroups and the streaming log
	-- view rather than relying on their lazy self-deletion (resize augroup on the
	-- next VimResized, log timer on its next tick).
	pcall(vim.api.nvim_del_augroup_by_name, "pack_ui_resize")
	pcall(vim.api.nvim_del_augroup_by_name, "pack_ui_startup_focus")
	pcall(popup.stop_log_view)
end

function M.ensure_spinner()
	spinner_mod.ensure_spinner(buf_id, function()
		M.update()
	end)
end

-- Switching tabs is an interaction (adopts an auto-opened dashboard); the
-- Updates tab kicks off an outdated check.
local function switch_tab(tab)
	adopt()
	current_tab = tab
	if current_tab == "outdated" then
		require("pack.async").check_all_outdated()
	end
	M.update({ jump_to_first = true })
end

function M.cycle_tab()
	switch_tab(tabbar_mod.step(current_tab, 1))
end

function M.cycle_tab_back()
	switch_tab(tabbar_mod.step(current_tab, -1))
end

function M.set_tab(index)
	if TAB_ORDER[index] then
		switch_tab(TAB_ORDER[index])
	end
end

function M.filter()
	window_mod.prompt_filter(config_ref, search_term, function(input)
		adopt()
		search_term = input:lower()
		M.update({ jump_to_first = true })
	end)
end

M.open_popup = popup.open_popup
M.show_help = popup.show_help
M.show_profile = popup.show_profile
M.update_log = popup.update_log

local function clear_selection()
	selected_plugins = {}
end

local function plugin_at_cursor(win)
	win = win or 0
	if not (buf_id and vim.api.nvim_buf_is_valid(buf_id)) then
		return nil
	end
	local cursor = vim.api.nvim_win_get_cursor(win)
	local line = cursor[1]
	return plugin_map[line]
end

function M.show_full_details()
	local p = plugin_at_cursor()
	return popup.show_full_details(p, current_tab)
end

function M.show_log()
	local p = plugin_at_cursor()
	return popup.show_log(p)
end

function M.sync_one()
	return actions_mod.sync_one(selected_plugins, plugin_at_cursor, clear_selection, M.update)
end

function M.delete_one()
	return actions_mod.delete_one(selected_plugins, plugin_at_cursor, clear_selection, M.update)
end

function M.toggle_select()
	local p = plugin_at_cursor()
	if not p then
		return
	end
	adopt()
	if selected_plugins[p.name] then
		selected_plugins[p.name] = nil
	else
		selected_plugins[p.name] = true
		show_select_ui = true
	end
	M.update()
end

function M.toggle_select_ui()
	adopt()
	if next(selected_plugins) ~= nil then
		selected_plugins = {}
		show_select_ui = true
	else
		show_select_ui = not show_select_ui
	end
	M.update()
end

function M.clear_select()
	clear_selection()
	M.update()
end

function M.clean()
	return actions_mod.clean(M.update)
end

function M.uninstall()
	return actions_mod.uninstall(selected_plugins, plugin_at_cursor, clear_selection, M.update)
end

function M.delete_all_disabled()
	return actions_mod.delete_all_disabled(clear_selection, M.update)
end

function M.toggle_details()
	local p = plugin_at_cursor()
	if p then
		adopt()
		expanded_plugins[p.name] = not expanded_plugins[p.name]
		M.update()
	end
end

function M.toggle_disabled()
	return actions_mod.toggle_disabled(current_tab, selected_plugins, plugin_at_cursor, clear_selection, M.update)
end

function M.update_one()
	return actions_mod.update_one(current_tab, selected_plugins, plugin_at_cursor, clear_selection)
end

function M.update_all_outdated()
	return actions_mod.update_all_outdated(current_tab)
end

function M.open(config, opts)
	opts = opts or {}
	config_ref = config
	pcall(function()
		state.reconcile_from_native(require("pack").native_pack)
	end)
	if win_id and vim.api.nvim_win_is_valid(win_id) then
		-- Already open: keep filter/selection. A background auto-open must never
		-- steal focus; an explicit open focuses it and makes it the user's.
		if not opts.auto_opened then
			adopt()
			vim.api.nvim_set_current_win(win_id)
		end
		M.update()
		return
	end

	search_term = ""
	selected_plugins = {}
	show_select_ui = false
	-- Only arm auto-close when there is an in-flight batch whose end it tracks;
	-- otherwise a stale flag would close the dashboard after some later update.
	auto_opened_for_install = opts.auto_opened == true and spinner_mod.work_in_progress()
	was_installing = false
	current_tab = "all"
	expanded_plugins = {}
	auto_expanded = {}

	buf_id, win_id = window_mod.create_window(config, function()
		M.update()
	end)

	initial_focus = true
	M.update()
	vim.schedule(function()
		require("pack.async").check_all_outdated()
	end)
end

function M.update(opts)
	opts = opts or {}
	if not buf_id or not vim.api.nvim_buf_is_valid(buf_id) then
		return
	end

	local anchor = cursor_mod.capture(win_id, plugin_map)

	local lines, highlights = {}, {}
	plugin_map = {}

	local win_width = 80
	if win_id and vim.api.nvim_win_is_valid(win_id) then
		win_width = vim.api.nvim_win_get_width(win_id)
	end

	tabbar_mod.render_quick_help(lines, highlights, current_tab, win_width)

	local is_active = spinner_mod.render_status_line(lines, highlights, win_width)
	M.ensure_spinner() -- idempotent; no-op when idle

	local just_finished_install = was_installing and not is_active
	was_installing = is_active

	if just_finished_install and auto_opened_for_install then
		auto_opened_for_install = false
		vim.schedule(function()
			M.close()
		end)
	end

	tabbar_mod.render_tab_bar(lines, highlights, current_tab)

	render.auto_expand(state.get_plugins(), expanded_plugins, auto_expanded)

	local render_tab = (current_tab == "all" and render.render_all_tab)
		or (current_tab == "outdated" and render.render_outdated_tab)
		or render.render_disabled_tab
	render_tab(
		lines,
		highlights,
		search_term,
		config_ref,
		expanded_plugins,
		selected_plugins,
		plugin_map,
		show_select_ui
	)

	window_mod.paint(buf_id, ns_id, lines, highlights)

	if anchor then
		cursor_mod.restore(win_id, anchor, lines, plugin_map, initial_focus or opts.jump_to_first)
		initial_focus = false
	end

	M.update_log()
end

return M
