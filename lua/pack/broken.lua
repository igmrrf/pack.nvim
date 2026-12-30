-- Repair broken clones before they reach native vim.pack.
--
-- On its first call in a session native runs git in every directory of its opt
-- dir that has no lockfile entry, and one clone without a commit (an install
-- that was killed) makes that whole call fail, so healthy plugins do not load.
-- With an entry native says nothing and "loads" the empty clone instead.
--
-- repair() runs once per setup(), before the first native call. A broken clone
-- with nothing but `.git` is deleted, one with other files is moved to
-- stdpath("state")/pack.nvim/broken/, and install.lua then installs the plugin
-- again. Whenever it is not certain that a clone is broken, dead AND left by an
-- installer (broken/owner.lua: it could be the user's own repository), it stays:
--   held[name]      left on disk, must not be handed to native or loaded
--   repaired[name]  removed by us, so native's session cache may be out of date
local classify = require("pack.broken.classify")
local live = require("pack.broken.live")
local owner = require("pack.broken.owner")
local state = require("pack.state")

local M = {}

M.held, M.repaired = {}, {}
local repair_done, recover_done = false, false
local uncertain = {} -- names already reported as "cannot tell"

local uv = vim.uv

-- Start over; called by every setup().
function M.reset()
	M.held, M.repaired, uncertain = {}, {}, {}
	repair_done, recover_done = false, false
	owner.reset()
end

local function identity(dir)
	local d, g = uv.fs_lstat(dir), uv.fs_lstat(vim.fs.joinpath(dir, ".git"))
	return d and g and (d.ino .. ":" .. g.ino)
end

local function move_aside(name, dir)
	local root = vim.fs.joinpath(vim.fn.stdpath("state"), "pack.nvim", "broken")
	pcall(vim.fn.mkdir, root, "p")
	local base = vim.fs.joinpath(root, name .. "-" .. os.date("%Y%m%d-%H%M%S"))
	local target, n = base, 1
	while uv.fs_lstat(target) do
		n = n + 1
		target = base .. "-" .. n
	end
	local ok, err = uv.fs_rename(dir, target)
	return ok and target or nil, err
end

-- Delete or move one broken clone. Returns what was done, or nil + why not.
local function remove(name, dir)
	local has_files = classify.has_files(dir)
	if has_files == nil then
		return nil, "its files cannot be listed"
	end
	-- An empty recorded revision would make native check out nothing.
	if not require("pack.lockfile").drop_empty_rev(name) then
		return nil, "its lockfile entry has no revision and could not be removed"
	end
	if has_files or classify.has_local_work(dir) then
		local target, err = move_aside(name, dir)
		if not target then
			return nil, "it could not be moved to a backup: " .. tostring(err)
		end
		return "moved to " .. target
	end
	pcall(vim.fn.delete, dir, "rf")
	if uv.fs_lstat(dir) then
		return nil, "it could not be deleted"
	end
	return "deleted"
end

-- Check `names` in the opt dir and repair what is certainly broken. Returns the
-- set of names that must not be handed to native right now.
local function process(names, deep)
	local opt_dir, job = state.native_opt_dir(), require("pack.job")
	local suspects = {}
	for _, name in ipairs(names) do
		local dir = vim.fs.joinpath(opt_dir, name)
		local verdict, why = classify.check(dir, deep)
		if verdict ~= "ok" and (deep or verdict ~= "not_git") then
			suspects[#suspects + 1] = { name = name, dir = dir, verdict = verdict, why = why }
		end
	end
	local drop = {}
	if #suspects == 0 then
		return drop
	end

	local locals, clones, listed = owner.local_dirs(), nil, false
	local fixed, left = {}, {}
	for _, s in ipairs(suspects) do
		local name, dir = s.name, s.dir
		if locals[uv.fs_realpath(dir) or dir] then
			-- not ours to judge
		elseif s.verdict == "unknown" and classify.has_files(dir) == false then
			M.held[name], drop[name] = s.why, true -- nothing in it that could be loaded
			left[#left + 1] = ("%s: not loaded, it has no files and %s"):format(name, s.why)
		elseif s.verdict == "unknown" or s.verdict == "not_git" then
			if not uncertain[name] then
				uncertain[name] = true
				left[#left + 1] = ("%s: %s"):format(name, s.why)
			end
		elseif job.is_busy(name) then
			-- This session is installing it; the job loads it when it is done.
			M.held[name], drop[name] = "busy", true
		elseif not owner.is_ours(name, dir) then
			M.held[name], drop[name] = owner.NOT_OURS, true
			owner.tell_later(name)
		else
			local why, done
			if s.verdict == "empty" then
				why = "its upstream has no commits; delete the directory to install it again"
			else
				if not listed then
					clones, listed = live.running_clones(), true
				end
				local id = identity(dir)
				why = live.reason(name, dir, clones)
				-- Look again: it may have been finished or replaced meanwhile.
				if not why and (classify.check(dir, deep) ~= "broken" or identity(dir) ~= id) then
					why = "it changed while it was being checked; restart Neovim"
				end
				if not why then
					done, why = remove(name, dir)
				end
			end
			drop[name] = true
			if done then
				M.held[name], M.repaired[name] = nil, true
				state.update_status(name, "missing")
				-- What an outdated check once found out about the old clone.
				require("pack.state.checks").forget(name)
				fixed[#fixed + 1] = ("%s: %s"):format(name, done)
			else
				M.held[name] = why
				left[#left + 1] = ("%s: not loaded, %s"):format(name, why)
			end
		end
	end

	owner.report("pack: repaired incomplete plugin clones (configured ones are installed again):", fixed)
	owner.report_left(left)
	return drop
end

-- Was `name` left alone because it may be the user's own repository? Then it is no
-- "unused plugin" either, which a sync or clean would delete.
function M.is_foreign(name)
	return M.held[name] == owner.NOT_OURS
end

-- Real directories in the opt dir (links are never followed or touched).
local function directories()
	local names = {}
	for name, kind in vim.fs.dir(state.native_opt_dir()) do
		if kind == "directory" then
			names[#names + 1] = name
		end
	end
	return names
end

-- The scan happens once per setup(). Later calls only look again at directories
-- held because their owner was unknown, now that `specs` claims them for a plugin.
function M.repair(specs)
	local names
	if repair_done then
		names = {}
		for _, spec in ipairs(specs or {}) do
			if M.is_foreign(spec.name) then
				M.held[spec.name] = nil
				owner.settled(spec.name)
				names[#names + 1] = spec.name
			end
		end
	end
	repair_done = true
	local ok, err = pcall(function()
		process(names or directories(), false)
	end)
	if not ok then
		vim.notify("pack: could not check for incomplete clones: " .. tostring(err), vim.log.levels.WARN)
	end
end

-- A native call succeeded, so the scan of the opt dir is behind us: a later
-- failure has another cause, and recover() must not repeat e.g. a failed clone.
function M.scan_passed()
	recover_done = true
end

-- After a failed native call: was it the first-call scan of the opt dir? That
-- scan gives every directory a lockfile entry, so one that has none AND is not a
-- usable clone is what stopped it, whatever the error text says. Repairs what it
-- can and returns the set of names to leave out of ONE retry (the scan does not
-- run twice), or nil when the failure has another cause.
function M.recover()
	if recover_done then
		return nil
	end
	recover_done = true
	local ok, drop = pcall(function()
		local lock = require("pack.lockfile").read_native()
		local entries = lock and lock.plugins or {}
		local unlocked, held = {}, false
		for _, name in ipairs(directories()) do
			local e = entries[name]
			if not (type(e) == "table" and type(e.rev) == "string" and type(e.src) == "string") then
				if M.held[name] then
					held = true
				elseif classify.check(vim.fs.joinpath(state.native_opt_dir(), name), true) ~= "ok" then
					unlocked[#unlocked + 1] = name
				end
			end
		end
		if #unlocked == 0 then
			return held and {} or nil
		end
		return process(unlocked, true)
	end)
	return ok and drop or nil
end

-- A background clone of an upstream without commits succeeds with nothing in
-- it. Report that instead of "loading" it. True when it was held back.
function M.hold_if_empty(name, dir)
	if classify.check(dir) ~= "empty" then
		return false
	end
	M.held[name] = "empty"
	state.update_status(name, "error")
	vim.notify(("pack: %s was cloned, but its upstream has no commits yet; not loaded"):format(name), vim.log.levels.WARN)
	return true
end

-- Drop the specs of held plugins, so native never sees them.
function M.without_held(specs)
	return vim.tbl_filter(function(spec)
		local why = M.held[spec.name]
		if why == "busy" and not require("pack.job").is_busy(spec.name) then
			M.held[spec.name], why = nil, nil
		elseif why and why ~= "busy" then
			-- "error" keeps triggers, dependents and git probes away from it.
			state.update_status(spec.name, "error")
		end
		return why == nil
	end, specs)
end

return M
