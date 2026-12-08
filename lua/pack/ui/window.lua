local M = {}

local function setup_highlights()
	local hls = {
		PackHeader = { link = "Title", default = true },
		PackPluginName = { link = "Function", default = true },
		PackStatusOk = { link = "DiagnosticOk", default = true },
		PackStatusUpdate = { link = "DiagnosticWarn", default = true },
		PackStatusError = { link = "DiagnosticError", default = true },
		PackBorder = { link = "FloatBorder", default = true },
		PackTabActive = { link = "TabLineSel", default = true },
		PackTabInactive = { link = "TabLine", default = true },
	}
	for name, opts in pairs(hls) do
		vim.api.nvim_set_hl(0, name, opts)
	end
end

function M.create_window(config, update_ui_cb)
	setup_highlights()
	local buf_id = vim.api.nvim_create_buf(false, true)
	vim.bo[buf_id].bufhidden = "wipe"
	vim.bo[buf_id].buftype = "nofile"
	vim.bo[buf_id].swapfile = false
	vim.bo[buf_id].filetype = "pack"

	local width = math.floor(vim.o.columns * 0.8)
	local height = math.floor(vim.o.lines * 0.8)

	local row = math.floor((vim.o.lines - height) / 2)
	local col = math.floor((vim.o.columns - width) / 2)

	local win_id = vim.api.nvim_open_win(buf_id, true, {
		relative = "editor",
		width = width,
		height = height,
		row = row,
		col = col,
		border = config.ui.border,
		title = " 📦 Pack.nvim ",
		title_pos = "center",
		style = "minimal",
	})

	local function focus_win()
		if win_id and vim.api.nvim_win_is_valid(win_id) then
			pcall(vim.api.nvim_set_current_win, win_id)
		end
	end

	if vim.v.vim_did_enter == 0 then
		vim.api.nvim_create_autocmd("VimEnter", {
			group = vim.api.nvim_create_augroup("pack_ui_startup_focus", { clear = true }),
			once = true,
			callback = function()
				focus_win()
				vim.schedule(focus_win)
			end,
		})
	end
	focus_win()
	vim.schedule(focus_win)

	vim.api.nvim_create_autocmd("VimResized", {
		group = vim.api.nvim_create_augroup("pack_ui_resize", { clear = true }),
		callback = function()
			if not win_id or not vim.api.nvim_win_is_valid(win_id) then
				return true
			end
			local w = math.floor(vim.o.columns * 0.8)
			local h = math.floor(vim.o.lines * 0.8)
			vim.api.nvim_win_set_config(win_id, {
				relative = "editor",
				width = w,
				height = h,
				row = math.floor((vim.o.lines - h) / 2),
				col = math.floor((vim.o.columns - w) / 2),
				title = " 📦 Pack.nvim ",
				title_pos = "center",
			})
			update_ui_cb()
		end,
	})

	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = buf_id,
		once = true,
		callback = function()
			pcall(function()
				require("pack.ui").close()
			end)
		end,
	})

	local opts = { buffer = buf_id, noremap = true, silent = true, nowait = true }
	vim.keymap.set("n", "q", "<Cmd>close<CR>", opts)
	vim.keymap.set("n", "?", "<Cmd>lua require('pack.ui').show_help()<CR>", opts)
	vim.keymap.set("n", "S", "<Cmd>Pack sync<CR>", opts)
	vim.keymap.set("n", "s", "<Cmd>lua require('pack.ui').sync_one()<CR>", opts)
	vim.keymap.set("n", "C", "<Cmd>lua require('pack.ui').clean()<CR>", opts)
	vim.keymap.set("n", "D", "<Cmd>lua require('pack.ui').delete_all_disabled()<CR>", opts)
	vim.keymap.set("n", "d", "<Cmd>lua require('pack.ui').delete_one()<CR>", opts)
	vim.keymap.set("n", "<Space>", "<Cmd>lua require('pack.ui').toggle_select()<CR>", opts)
	vim.keymap.set("n", "v", "<Cmd>lua require('pack.ui').toggle_select_ui()<CR>", opts)
	vim.keymap.set("n", "<CR>", "<Cmd>lua require('pack.ui').toggle_details()<CR>", opts)
	vim.keymap.set("n", "K", "<Cmd>lua require('pack.ui').show_full_details()<CR>", opts)
	vim.keymap.set("n", "p", "<Cmd>lua require('pack.ui').show_profile()<CR>", opts)
	vim.keymap.set("n", "<Tab>", "<Cmd>lua require('pack.ui').cycle_tab()<CR>", opts)
	vim.keymap.set("n", "<S-Tab>", "<Cmd>lua require('pack.ui').cycle_tab_back()<CR>", opts)
	vim.keymap.set("n", "x", "<Cmd>lua require('pack.ui').toggle_disabled()<CR>", opts)
	vim.keymap.set("n", "c", "<Cmd>lua require('pack.async').check_all_outdated()<CR>", opts)
	vim.keymap.set("n", "u", "<Cmd>lua require('pack.ui').update_one()<CR>", opts)
	vim.keymap.set("n", "U", "<Cmd>lua require('pack.ui').update_all_outdated()<CR>", opts)
	vim.keymap.set("n", "f", "<Cmd>lua require('pack.ui').filter()<CR>", opts)
	vim.keymap.set("n", "1", "<Cmd>lua require('pack.ui').set_tab(1)<CR>", opts)
	vim.keymap.set("n", "2", "<Cmd>lua require('pack.ui').set_tab(2)<CR>", opts)
	vim.keymap.set("n", "3", "<Cmd>lua require('pack.ui').set_tab(3)<CR>", opts)

	return buf_id, win_id
end

-- Ask for a dashboard filter via config.ui.filter: a function, "input"
-- (vim.fn.input) or the default vim.ui.input. on_input gets non-nil input only.
function M.prompt_filter(config, current, on_input)
	local filter_type = (config and config.ui and config.ui.filter) or "default"
	local prompt = "Filter Plugins: "
	local function set(input)
		if input ~= nil then
			on_input(input)
		end
	end
	if type(filter_type) == "function" then
		filter_type({ prompt = prompt, default = current }, set)
	elseif filter_type == "input" then
		local ok, input = pcall(vim.fn.input, prompt, current)
		if ok then
			set(input)
		end
	else
		vim.ui.input({ prompt = prompt, default = current }, set)
	end
end

-- Replace the dashboard buffer's lines and highlights.
function M.paint(buf, ns, lines, highlights)
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, h in ipairs(highlights) do
		local end_col = h.col_end
		if end_col == -1 then
			local line_text = lines[h.line + 1]
			end_col = line_text and #line_text or h.col_start
		end
		pcall(vim.api.nvim_buf_add_highlight, buf, ns, h.hl, h.line, h.col_start, end_col)
	end
end

return M
