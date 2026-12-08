local state = require("pack.state")
local ui = require("pack.ui")

local M = {}

function M.setup_user_command(pack_module)
	vim.api.nvim_create_user_command("Pack", function(opts)
		local args_list = {}
		for word in opts.args:gmatch("%S+") do
			table.insert(args_list, word)
		end
		local subcmd = args_list[1]
		local target = args_list[2]

		if subcmd == "sync" then
			require("pack.sync").run()
		elseif subcmd == "update" then
			-- `:Pack update` takes 0 names (every installed plugin) or any number
			-- of names. Everything delegates to the shared batched updater, so the
			-- command behaves exactly like the dashboard's u/U/S flows -- including
			-- `use_git` background transfers and <=update_batch_size batching.
			local targets = {}
			for i = 2, #args_list do
				table.insert(targets, args_list[i])
			end

			local names, invalid = {}, {}
			if #targets > 0 then
				for _, t in ipairs(targets) do
					if state.get_plugins()[t] then
						table.insert(names, t)
					else
						table.insert(invalid, t)
					end
				end
			else
				for name, p in pairs(state.get_plugins()) do
					-- Mirror native's "update everything" over plugins that actually
					-- exist on disk; missing ones have nothing to update yet.
					if
						not p.disabled
						and p.managed ~= false
						and not p.is_local
						and (p.status == "installed" or p.status == "loaded")
					then
						table.insert(names, name)
					end
				end
			end

			if #invalid > 0 then
				vim.notify("pack: Plugin(s) not found: " .. table.concat(invalid, ", "), vim.log.levels.ERROR)
			end
			local sync = require("pack.sync")
			local busy
			names, busy = sync.partition_busy(names)
			require("pack.status").notify_busy(busy)
			if #names > 0 then
				require("pack.async").update_plugins(names)
			elseif #targets == 0 then
				vim.notify("pack: Nothing to update", vim.log.levels.INFO)
			end
		elseif subcmd == "build" then
			if target then
				local p = state.get_plugins()[target]
				if p then
					require("pack.async").run_build_hook(p, function(skipped)
						if not skipped then
							vim.notify("pack: Built " .. target)
						end
					end)
				else
					vim.notify("pack: Plugin not found: " .. target, vim.log.levels.ERROR)
				end
			else
				for _, p in pairs(state.get_plugins()) do
					require("pack.async").run_build_hook(p, function() end)
				end
				vim.notify("pack: Triggered builds")
			end
		elseif subcmd == "load" then
			if target then
				require("pack.loader").load(target)
				vim.notify("pack: Loaded " .. target)
			end
		elseif subcmd == "delete" then
			if target then
				vim.pack.del({ target })
				vim.notify("pack: Deleted " .. target)
			end
		elseif subcmd == "clean" then
			local sync = require("pack.sync")
			local unused = sync.unused()
			if #unused == 0 then
				vim.notify("pack: Already clean")
			else
				sync.clean(unused)
			end
		elseif subcmd == "restore" then
			pack_module.native_call("restore", pack_module.native_pack.update, nil, { target = "lockfile" })
		elseif subcmd == "repair" then
			local ok_lf, lockfile = pcall(require, "pack.lockfile")
			if not ok_lf then
				vim.notify("pack: lockfile helper unavailable", vim.log.levels.ERROR)
				return
			end
			local fixed, err = lockfile.repair(state.native_opt_dir())
			if not fixed then
				vim.notify("pack: repair failed: " .. tostring(err), vim.log.levels.ERROR)
			elseif #fixed == 0 then
				vim.notify("pack: lockfile already matches installed revisions")
			else
				vim.notify(
					("pack: aligned lockfile to installed revisions for %d plugin(s): %s\nRestart Neovim (:restart) for native vim.pack to pick it up."):format(
						#fixed,
						table.concat(fixed, ", ")
					)
				)
			end
		elseif subcmd == "profile" then
			ui.open(pack_module.config)
			ui.show_profile()
		elseif subcmd == "diff" then
			require("pack.async").show_diff()
		elseif subcmd == "picker" then
			pack_module.picker()
		else
			ui.open(pack_module.config)
		end
	end, {
		nargs = "*",
		complete = function(ArgLead, CmdLine, CursorPos)
			local args = {}
			for word in CmdLine:sub(1, CursorPos):gmatch("%S+") do
				table.insert(args, word)
			end
			if CmdLine:sub(CursorPos, CursorPos):match("%s") then
				table.insert(args, "")
			end

			if #args <= 2 then
				local subcommands = {
					"sync",
					"clean",
					"restore",
					"repair",
					"profile",
					"diff",
					"picker",
					"update",
					"build",
					"load",
					"delete",
				}
				local matches = {}
				for _, cmd in ipairs(subcommands) do
					if cmd:find("^" .. vim.pesc(ArgLead)) then
						table.insert(matches, cmd)
					end
				end
				return matches
			elseif #args >= 3 then
				local subcmd = args[2]
				if subcmd == "update" or subcmd == "build" or subcmd == "load" or subcmd == "delete" then
					local matches = {}
					for name, _ in pairs(state.get_plugins()) do
						if name:find("^" .. vim.pesc(ArgLead)) then
							table.insert(matches, name)
						end
					end
					return matches
				end
			end
			return {}
		end,
	})
end

return M
