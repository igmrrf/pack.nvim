-- Whose is a directory without a commit in native's opt dir: a clone that an
-- installer left unfinished, or a repository the user started there? A plugin with
-- `dir=` can be registered after the check (by an import file, a later pack.add),
-- so "not registered as local" proves nothing. Only positive evidence counts:
-- what the clone looks like, or a spec that makes the directory pack.nvim's.
local classify = require("pack.broken.classify")
local state = require("pack.state")

local M = {}

local uv = vim.uv

M.NOT_OURS = "it has no commit and may be your own repository; if it is a failed install, delete the directory"

local waiting, told = {}, {} -- names whose notice is due / was shown

function M.reset()
	waiting, told = {}, {}
end

-- Directories of the registered local (dir=) plugins and all their parents.
function M.local_dirs()
	local dirs = {}
	for _, p in pairs(state.get_plugins()) do
		local real = p.is_local and p.dir and uv.fs_realpath(p.dir)
		if real then
			dirs[real] = true
			for parent in vim.fs.parents(real) do
				dirs[parent] = true
			end
		end
	end
	return dirs
end

-- May the clone be deleted or moved? False also means "not known yet": a spec that
-- is registered later can still settle it.
function M.is_ours(name, dir)
	if classify.is_interrupted_clone(dir) then
		return true
	end
	local p = state.get_plugins()[name]
	if not p or p.is_local or not p.managed then
		return false
	elseif classify.has_files(dir) == false and not classify.has_local_work(dir) then
		return true -- the plugin's place, and nothing in it
	end
	-- Work of any kind: it must be a clone of what the plugin's own spec names. A
	-- mere dependency can still turn out to be a local plugin.
	return not p.implicit and p.url ~= nil and classify.origin(dir) == p.url
end

local function show()
	local locals, lines = M.local_dirs(), {}
	for name in pairs(waiting) do
		local real = uv.fs_realpath(vim.fs.joinpath(state.native_opt_dir(), name))
		if real and not locals[real] then
			told[name] = true
			lines[#lines + 1] = ("%s: not loaded, %s"):format(name, M.NOT_OURS)
		end
	end
	waiting = {}
	M.report_left(lines)
end

-- Tell the user about a directory that is not ours, once, and only when startup
-- is over: until then a spec may still say whose it is.
function M.tell_later(name)
	if told[name] then
		return
	end
	local scheduled = next(waiting) ~= nil
	waiting[name] = true
	if scheduled then
		return
	elseif vim.v.vim_did_init == 0 then
		vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = vim.schedule_wrap(show) })
	else
		vim.schedule(show)
	end
end

function M.settled(name)
	waiting[name] = nil
end

function M.report(title, lines)
	if #lines > 0 then
		table.sort(lines)
		vim.notify(title .. "\n  " .. table.concat(lines, "\n  "), vim.log.levels.WARN)
	end
end

function M.report_left(lines)
	M.report(
		("pack: plugin directories in %s need attention and were left alone:"):format(state.native_opt_dir()),
		lines
	)
end

return M
