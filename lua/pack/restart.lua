-- Restart Neovim after plugins were installed (config.auto_restart).
--
-- An install job that installed at least one plugin arms a restart. A batch in
-- which nothing was installed never does, so a plugin that fails on every start
-- cannot cause a restart loop.
--
-- pack.job settles while work of the same batch is still ahead: native add()
-- reports the install from inside its own event loop, and lua/pack/install.lua
-- loads the new plugins and opens the dashboard up to 10ms later. So the
-- decision is made on SafeState, which fires only when the main loop is about
-- to wait for a key and never inside such a nested loop:
--   job settled -> SafeState (the installer has queued its last step)
--   -> QUIET_MS (that step has run) -> SafeState with nothing left to do.
-- Any job that settles meanwhile starts this over.
--
-- One automatic restart per plugin: the names travel to the new server in the
-- environment, so a plugin that installs successfully on every start (say, one
-- that something removes again) is reported instead of restarting forever.
--
-- Unsaved work always wins: the user is told once and the session stays.
local job = require("pack.job")

local M = {}

local QUIET_MS = 100
local ENV = "PACK_NVIM_RESTARTED_FOR"

local mode = false -- false | true | "prompt"
local unsubscribe = nil
local installed = {} -- set of names installed since the last decision
local confirmed = false -- the prompt was answered with yes
local asking = false
local turn = 0
local group = vim.api.nvim_create_augroup("pack_auto_restart", { clear = true })

-- Neovim 0.13+ saves and restores the session itself. 0.12 comes back with
-- empty windows and drops file arguments, so hand it a session to source.
local function restart_with_session(restart)
	local dir = vim.fn.stdpath("state")
	vim.fn.mkdir(dir, "p")
	local file = vim.fs.joinpath(dir, ("pack-restart-%d.vim"):format(vim.fn.getpid()))
	local this_session = vim.v.this_session
	local ok, err = pcall(function()
		vim.cmd("mksession! " .. vim.fn.fnameescape(file))
		vim.v.this_session = this_session
		vim.cmd(
			("%s lua vim.cmd.source(vim.fn.fnameescape(%q)) vim.v.this_session = %q vim.fn.delete(%q)"):format(
				restart,
				file,
				this_session,
				file
			)
		)
	end)
	if not ok then
		vim.v.this_session = this_session
		vim.fn.delete(file)
		error(err, 0)
	end
end

-- Replaced by specs. No bang and no +cmd: :restart then stops through :qall,
-- which refuses to discard changes.
M._native = {
	available = function()
		return vim.fn.exists(":restart") == 2
	end,
	run = function()
		if vim.fn.has("nvim-0.13") == 1 then
			vim.cmd("restart")
		else
			restart_with_session("restart")
		end
	end,
}
-- Test seam: the 0.12 path, run on 0.13 as "restart!" (0.12's behaviour).
M._restart_with_session = restart_with_session

-- What :qall would refuse to close: modified buffers and running terminals.
local function unsaved_work()
	local found = {}
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local bo = vim.bo[buf]
		local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":~:.")
		if bo.buftype == "terminal" then
			if vim.fn.jobwait({ bo.channel }, 0)[1] == -1 then
				table.insert(found, "running terminal " .. name)
			end
		elseif bo.modified and not vim.tbl_contains({ "nofile", "nowrite", "quickfix" }, bo.buftype) then
			table.insert(found, name ~= "" and name or "[No Name]")
		end
	end
	return found
end

-- `names` minus those an earlier automatic restart was already done for.
local function not_restarted_for(names)
	local done = vim.split(vim.env[ENV] or "", ",", { plain = true })
	return vim.tbl_filter(function(name)
		return not vim.tbl_contains(done, name)
	end, names)
end

local function disarm()
	turn = turn + 1
	vim.api.nvim_clear_autocmds({ group = group })
	installed, confirmed = {}, false
end

local function on_safe_state(ready, cb)
	vim.api.nvim_clear_autocmds({ group = group })
	vim.api.nvim_create_autocmd("SafeState", {
		group = group,
		nested = true, -- the exit autocommands and the picker's must still fire
		callback = function()
			if ready() then
				vim.api.nvim_clear_autocmds({ group = group })
				cb()
			end
		end,
	})
	-- SafeState comes once per wake-up of the main loop. When this runs inside
	-- one (a blocking prompt was just answered) the next would need a key.
	vim.schedule(function() end)
end

local function nothing_running()
	return not asking
		and not job.is_busy()
		and not require("pack")._in_pack_op
		and not require("pack.async.runtime").is_active()
		and vim.fn.mode() == "n"
		and vim.fn.getcmdwintype() == ""
end

local arm

local function ask(names)
	asking = true
	local answered = false
	local function answer(choice)
		if answered then
			return
		end
		answered, asking = true, false
		if choice == "Restart" and mode == "prompt" then
			confirmed = true
			arm() -- decide again: work may have started or changed meanwhile
		end
	end
	local ok, err = pcall(vim.ui.select, { "Restart", "Not now" }, {
		prompt = ("pack: installed %s. Restart Neovim?"):format(names),
	}, answer)
	if not ok then
		answer(nil)
		vim.notify("pack: could not ask about a restart: " .. tostring(err), vim.log.levels.WARN)
	end
end

local function decide()
	local list = vim.tbl_keys(installed)
	table.sort(list)
	local names = #list > 0 and table.concat(list, ", ") or "plugins"
	local may_restart = mode == true or confirmed
	local again = not confirmed and mode == true and #not_restarted_for(list) == 0
	disarm()
	if #vim.api.nvim_list_uis() == 0 then
		return
	end
	if not M._native.available() then
		vim.notify(
			("pack: installed %s. This Neovim has no :restart; restart it by hand."):format(names),
			vim.log.levels.INFO
		)
		return
	end
	local unsaved = unsaved_work()
	if #unsaved > 0 then
		vim.notify(
			("pack: installed %s. Not restarting because of unsaved work (%s); run :restart when ready."):format(
				names,
				table.concat(unsaved, ", ")
			),
			vim.log.levels.WARN
		)
		return
	end
	if not may_restart then
		return ask(names)
	end
	if again then
		vim.notify(
			("pack: installed %s, which already caused a restart; not restarting again."):format(names),
			vim.log.levels.WARN
		)
		return
	end
	local env = vim.env[ENV]
	vim.env[ENV] = table.concat(vim.list_extend({ env }, not_restarted_for(list)), ",")
	local ok, err = pcall(M._native.run)
	if not ok then
		vim.env[ENV] = env
		vim.notify(
			("pack: installed %s, but :restart failed: %s"):format(names, tostring(err)),
			vim.log.levels.WARN
		)
	end
end

function arm()
	turn = turn + 1
	local this_turn = turn
	on_safe_state(function()
		return true
	end, function()
		vim.defer_fn(function()
			if turn == this_turn then
				on_safe_state(nothing_running, decide)
			end
		end, QUIET_MS)
	end)
end

local function on_settled(_, kind, outcomes)
	if kind == "install" then
		for name, outcome in pairs(outcomes or {}) do
			-- ok without changed: nothing was cloned, so a restart would bring
			-- the same "missing" plugin back.
			if outcome.changed and outcome.build_ok ~= false then
				installed[name] = true
			end
		end
	end
	if confirmed or next(installed) ~= nil then
		arm()
	end
end

-- Safe to call again: there is never more than one subscription.
function M.setup(value)
	if value ~= nil and type(value) ~= "boolean" and value ~= "prompt" then
		vim.notify(
			('pack: auto_restart must be false, true or "prompt", got %s; using false'):format(vim.inspect(value)),
			vim.log.levels.WARN
		)
		value = false
	end
	mode = value or false
	if not mode then
		disarm()
		if unsubscribe then
			unsubscribe()
			unsubscribe = nil
		end
	elseif not unsubscribe then
		unsubscribe = job.on_settled(on_settled)
	end
end

return M
