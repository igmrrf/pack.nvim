-- What pack.job does when a member finishes. Runs exactly once per member.
--
--   failure (ok=false): install/build -> base status "error"; update -> base
--     status untouched and the behind badge kept (still outdated).
--   success: install -> base "installed" if it was missing/error and the
--     directory exists; update -> behind=0, outdated detail cleared. Stored
--     for later sessions only when upstream was asked: result.fetched, or by
--     default changed=true (an update moves nothing without fetching first).
--   changed=true (the worktree moved), in order:
--     lockfile entry (result.lockfile: background-git adapters only -- native
--     vim.pack records its own), submodules (when .gitmodules exists), build
--     hook (phase "building"; failure -> base "error").
local state = require("pack.state")

local M = {}

local function dir_exists(dir)
	return type(dir) == "string" and dir ~= "" and vim.fn.isdirectory(dir) == 1
end

-- Concurrent background clones can finish close together and each want to
-- write the lockfile. update_entry() does a blocking read -> `git rev-parse`
-- -> write, and Neovim's synchronous git call can pump the event loop while
-- it waits, letting a second completion nest its own update_entry() inside
-- the first one's wait and clobber it. Serialize every write through a queue.
local lockfile_queue = {}
local lockfile_writing = false

local function process_lockfile_writes()
	if lockfile_writing then
		return
	end
	local w = table.remove(lockfile_queue, 1)
	if not w then
		return
	end
	lockfile_writing = true
	local ok, res = pcall(require("pack.lockfile").update_entry, w.name, w.src, w.dir)
	lockfile_writing = false
	if not ok or res == false then
		vim.notify(
			("pack: could not write lockfile entry for %s%s"):format(w.name, ok and "" or (": " .. tostring(res))),
			vim.log.levels.WARN
		)
	end
	process_lockfile_writes()
end

-- Entries the background adapters wrote this session. Native vim.pack reads
-- the lockfile ONCE per session into a private cache (any vim.pack.get/add/
-- update primes it) and every later native write (update with force, add of a
-- new plugin, del, restore) dumps that cache over the file. A plugin we cloned
-- after the cache was primed is missing from it, and one we fast-forwarded
-- has a stale rev there, so each native write would drop or revert our entry.
-- reassert_lockfile_entries() runs after native passes to put them back.
local written = {}

function M.queue_lockfile_write(name, src, dir)
	written[name] = { src = src, dir = dir }
	table.insert(lockfile_queue, { name = name, src = src, dir = dir })
	process_lockfile_writes()
end

-- Re-queue every entry written this session whose lockfile record is missing
-- or no longer matches the checked-out HEAD. Plugins whose directory is gone
-- (deleted/cleaned) are forgotten instead.
function M.reassert_lockfile_entries()
	if next(written) == nil then
		return
	end
	local lockfile = require("pack.lockfile")
	local lock = lockfile.read()
	local plugins = lock and lock.plugins or {}
	for name, w in pairs(written) do
		if not dir_exists(w.dir) then
			written[name] = nil
		else
			local entry = plugins[name]
			local rev = type(entry) == "table" and entry.rev or nil
			if rev == nil or rev == "" or rev ~= lockfile.head_rev(w.dir) then
				table.insert(lockfile_queue, { name = name, src = w.src, dir = w.dir })
			end
		end
	end
	process_lockfile_writes()
end

-- Test seam: forget the session's written entries.
function M._reset()
	written = {}
end

-- `git submodule update --init --recursive` when the worktree declares
-- submodules. Failure is a warning, never fatal: the plugin itself is usable.
local function init_submodules(plugin, dir, cb)
	if not dir or vim.fn.filereadable(vim.fs.joinpath(dir, ".gitmodules")) ~= 1 then
		return cb()
	end
	require("pack.async.runtime").git(plugin, { "submodule", "update", "--init", "--recursive" }, dir, function(code)
		if code ~= 0 then
			vim.notify(("pack: submodule init failed for %s (exit %d)"):format(plugin.name, code), vim.log.levels.WARN)
		end
		cb()
	end)
end

-- rec may be nil for a plugin unknown to pack.state (e.g. a direct clone).
function M.run(kind, name, rec, result, set_phase, done)
	if not result.ok then
		if kind ~= "update" and rec then
			rec.status = "error"
		end
		return done({ ok = false, err = result.err })
	end

	local dir = result.dir or (rec and rec.dir)
	if rec and dir and (rec.dir == nil or rec.dir == "") then
		rec.dir = dir
	end
	if kind == "install" and rec and (rec.status == nil or rec.status == "missing" or rec.status == "error") then
		if dir_exists(dir) then
			rec.status = "installed"
		end
	elseif kind == "update" then
		state.set_behind(name, 0)
		local fetched = result.fetched
		if fetched == nil then
			fetched = result.changed == true
		end
		state.set_outdated_detail(name, { fetched = fetched })
	end

	if not result.changed or kind == "build" then
		return done({ ok = true })
	end

	if result.lockfile then
		M.queue_lockfile_write(name, result.src or (rec and rec.url), dir)
	end
	local target = rec or { name = name, dir = dir }
	init_submodules(target, dir, function()
		if not target.build then
			return done({ ok = true })
		end
		set_phase("building")
		require("pack.async.build").run(target, require("pack.async.runtime").append_log, function(build_ok)
			if not build_ok then
				target.status = "error"
			end
			done({ ok = true, build_ok = build_ok })
		end)
	end)
end

return M
