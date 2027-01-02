local M = {}

local keys = require("pack.loader.keys")

-- Keymap triggers live in loader/keys.lua (re-exported for the loader).
M.setup_keys = keys.setup_keys

local seen_cmds = {}

-- Register commands, autocmds, and keymaps that trigger lazy loading.
function M.setup_triggers(p, load_cb)
	local group
	if p.event or p.ft then
		group = vim.api.nvim_create_augroup("pack_trigger_" .. p.name, { clear = true })
	end

	if p.cmd then
		local cmds = type(p.cmd) == "table" and p.cmd or { p.cmd }
		for _, cmd in ipairs(cmds) do
			if seen_cmds[cmd] and seen_cmds[cmd] ~= p.name then
				vim.notify(
					"pack: command '"
						.. cmd
						.. "' already registered by "
						.. seen_cmds[cmd]
						.. ", overwriting for "
						.. p.name,
					vim.log.levels.WARN
				)
			end
			seen_cmds[cmd] = p.name
			vim.api.nvim_create_user_command(cmd, function(args)
				vim.api.nvim_del_user_command(cmd)
				load_cb(p.name)
				local cmd_opts = {
					cmd = cmd,
					args = args.fargs,
					bang = args.bang,
					mods = args.smods,
				}
				if args.range == 2 then
					cmd_opts.range = { args.line1, args.line2 }
				elseif args.range == 1 then
					cmd_opts.range = { args.line1 }
				end
				if args.count and args.count ~= -1 then
					cmd_opts.count = args.count
				end
				if args.reg and args.reg ~= "" then
					cmd_opts.reg = args.reg
				end
				local ok = pcall(vim.cmd, cmd_opts)
				if not ok then
					local cmd_str = cmd
					if args.args and args.args ~= "" then
						cmd_str = cmd_str .. " " .. args.args
					end
					if args.bang then
						cmd_str = cmd_str .. "!"
					end
					pcall(vim.cmd, cmd_str)
				end
			end, { nargs = "*", range = true, bang = true, complete = "file", force = true })
		end
	end

	if p.event then
		local events = type(p.event) == "table" and p.event or { p.event }
		for _, event in ipairs(events) do
			local ev_name = event
			local pat = p.pattern
			if type(event) == "table" then
				ev_name = event.event
				pat = event.pattern or pat
			elseif type(event) == "string" and event:find(" ") then
				ev_name, pat = event:match("^(%S+)%s+(.+)$")
			end

			vim.api.nvim_create_autocmd(ev_name, {
				group = group,
				pattern = pat,
				once = true,
				callback = function()
					load_cb(p.name)
				end,
			})
		end
	end

	if p.ft then
		local fts = type(p.ft) == "table" and p.ft or { p.ft }
		vim.api.nvim_create_autocmd("FileType", {
			group = group,
			pattern = fts,
			once = true,
			callback = function()
				load_cb(p.name)
			end,
		})
	end

	if p.keys then
		keys.setup_keys(p, load_cb)
	end
end

-- Delete an augroup that may not exist. Deleting an unknown group by name
-- leaves E367 in v:errmsg inside :silent! even under pcall, so resolve the
-- name to an id first (clear=false returns the existing group, or an empty
-- new one) and delete that.
local function del_augroup(name)
	vim.api.nvim_del_augroup_by_id(vim.api.nvim_create_augroup(name, { clear = false }))
end

-- Tear down triggers when plugin loads or is disabled.
function M.remove_triggers(p)
	del_augroup("pack_trigger_" .. p.name)
	-- ft-scoped keys watchers (placeholder or post-load rebind).
	del_augroup("pack_trigger_keys_ft_" .. p.name)

	if p.cmd then
		local cmds = type(p.cmd) == "table" and p.cmd or { p.cmd }
		for _, cmd in ipairs(cmds) do
			if seen_cmds[cmd] == p.name then
				pcall(vim.api.nvim_del_user_command, cmd)
				seen_cmds[cmd] = nil
			end
		end
	end

	keys.remove_keys(p)
end

function M.reset()
	seen_cmds = {}
end

return M
