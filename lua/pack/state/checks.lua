-- Outdated-check results that outlive the session, so a restart neither
-- repeats every `git fetch` nor forgets a "N behind" badge.
--
-- One JSON file under stdpath("state") (machine-local on purpose:
-- stdpath("config") is usually a synced dotfiles repo). Per plugin:
--   head                     HEAD the check compared; the entry only counts
--                            while the plugin is still at that commit
--   branch                   configured `branch` at the time (nil = default)
--   checked_at, behind, revision_before, revision_after, upstream_branch,
--   pending_commits          the last completed check
--   failed_at, error         a later check that failed
--
-- The file is a cache other sessions share and anything may damage: every
-- field is validated on read, whatever is unusable counts as "never checked",
-- and a failed write costs one warning. Results are collected and written at
-- most once per FLUSH_MS (and on exit), merged into the current file under a
-- lock and renamed into place.
local git = require("pack.async.git")

local M = {}

local uv = vim.uv
local VERSION = 1
local FLUSH_MS = 1000
local LOCK_RETRY_MS = 100
local LOCK_STALE_S = 10
local LOCK_WAIT_MS = 15000 -- longer than LOCK_STALE_S

local override_path = nil
local dirty = {} -- name -> entry, or false to forget the plugin
local scheduled = false
local waiting_since = nil -- uv.now() when the lock was first found taken
local warned = false
local cache = { key = nil, plugins = {} }

function M.path()
	return override_path or vim.fs.joinpath(vim.fn.stdpath("state"), "nvim-pack-outdated.json")
end

function M._set_path_for_testing(path)
	override_path = path
end

function M._reset_for_testing()
	dirty, waiting_since, warned = {}, nil, false
	cache = { key = nil, plugins = {} }
end

local function line(v)
	return type(v) == "string" and not v:find("[\r\n]") and v or nil
end

local function past(v)
	return type(v) == "number" and v > 0 and v <= os.time() and v or nil
end

-- A well-formed copy of a decoded entry, or nil when nothing in it is usable.
local function sanitize(e)
	if type(e) ~= "table" or type(e.head) ~= "string" then
		return nil
	end
	local out = { head = e.head, branch = line(e.branch) }
	local behind = e.behind
	if past(e.checked_at) and type(behind) == "number" and behind >= 0 and behind % 1 == 0 then
		out.checked_at = e.checked_at
		out.behind = behind
		out.revision_before = line(e.revision_before)
		out.revision_after = line(e.revision_after)
		out.upstream_branch = line(e.upstream_branch)
		if type(e.pending_commits) == "table" then
			out.pending_commits = vim.iter(ipairs(e.pending_commits))
				:map(function(_, c)
					return line(c)
				end)
				:totable()
		end
	end
	if past(e.failed_at) then
		out.failed_at = e.failed_at
		out.error = line(e.error)
	end
	return (out.checked_at or out.failed_at) and out or nil
end

-- Entries on disk by name, unvalidated. Decoded again only when the file changed.
local function read()
	local st = uv.fs_stat(M.path())
	local key = st and table.concat({ M.path(), st.ino, st.size, st.mtime.sec, st.mtime.nsec }, ":")
	if not key or key ~= cache.key then
		local ok, data = pcall(vim.json.decode, st and git.read_file(M.path()) or "", {
			luanil = { object = true, array = true },
		})
		local usable = ok and type(data) == "table" and data.version == VERSION and type(data.plugins) == "table"
		cache = { key = key, plugins = usable and data.plugins or {} }
	end
	return cache.plugins
end

local function stamp(e)
	return math.max(e.checked_at or 0, e.failed_at or 0)
end

-- Combine two entries for one plugin: the newer completed check, plus the
-- newer failure when it came after that check.
local function merge(old, new)
	if not old then
		return new
	elseif old.head ~= new.head or old.branch ~= new.branch then
		return stamp(new) >= stamp(old) and new or old
	end
	local check = (new.checked_at or 0) >= (old.checked_at or 0) and new or old
	local fail = (new.failed_at or 0) >= (old.failed_at or 0) and new or old
	local out = vim.tbl_extend("force", {}, check)
	local failed_later = (fail.failed_at or 0) > (check.checked_at or 0)
	out.failed_at = failed_later and fail.failed_at or nil
	out.error = failed_later and fail.error or nil
	return out
end

-- True when the lock file is ours, false when another session holds it,
-- nil + reason when it cannot be created. An abandoned lock is removed but
-- only taken on the next try, so two sessions cannot both break into it.
local function lock(path)
	local fd, err, code = uv.fs_open(path, "wx", 384)
	if fd then
		uv.fs_close(fd)
		return true
	elseif code ~= "EEXIST" then
		return nil, err
	end
	local st = uv.fs_stat(path)
	if st and math.abs(os.time() - st.mtime.sec) > LOCK_STALE_S then
		uv.fs_unlink(path)
	end
	return false
end

local function write(path, data)
	local tmp = ("%s.%d.tmp"):format(path, uv.os_getpid())
	local fd, err = uv.fs_open(tmp, "w", 384)
	if not fd then
		return nil, err
	end
	local written, write_err = uv.fs_write(fd, data)
	uv.fs_close(fd)
	local ok = written == #data
	if ok then
		ok, write_err = uv.fs_rename(tmp, path)
	end
	if not ok then
		uv.fs_unlink(tmp)
		return nil, write_err or "short write"
	end
	return true
end

local function give_up(err)
	dirty, waiting_since = {}, nil
	if not warned then
		warned = true
		vim.notify("pack: could not save outdated-check results: " .. tostring(err), vim.log.levels.WARN)
	end
	return false
end

-- Write collected results now. False when they were not written: the store is
-- unusable (warned once, results dropped) or another session holds the lock
-- (results kept, the caller tries again).
function M.flush()
	if next(dirty) == nil then
		return true
	end
	local path = M.path()
	local dir = vim.fs.dirname(path)
	if not uv.fs_stat(dir) then
		pcall(vim.fn.mkdir, dir, "p")
	end
	local lock_path = path .. ".lock"
	local locked, lock_err = lock(lock_path)
	if not locked then
		uv.update_time()
		waiting_since = waiting_since or uv.now()
		if locked == nil or uv.now() - waiting_since > LOCK_WAIT_MS then
			return give_up(lock_err or (lock_path .. " is held by another process"))
		end
		return false
	end
	waiting_since = nil
	local ok, err = pcall(function()
		local plugins = vim.empty_dict()
		for name, e in pairs(read()) do
			if type(name) == "string" then
				plugins[name] = sanitize(e)
			end
		end
		for name, e in pairs(dirty) do
			plugins[name] = e and merge(plugins[name], e) or nil
		end
		assert(write(path, vim.json.encode({ version = VERSION, plugins = plugins })))
	end)
	uv.fs_unlink(lock_path)
	if not ok then
		return give_up(err)
	end
	dirty = {}
	return true
end

local function schedule(ms)
	if scheduled then
		return
	end
	scheduled = true
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = vim.api.nvim_create_augroup("pack_outdated_store", { clear = true }),
		callback = function()
			warned = true -- losing a cache is not worth a message on the way out
			for _ = 1, 20 do
				if M.flush() then
					return
				end
				uv.sleep(10)
			end
		end,
	})
	vim.defer_fn(function()
		scheduled = false
		if not M.flush() and next(dirty) ~= nil then
			schedule(LOCK_RETRY_MS)
		end
	end, ms)
end

-- Record what `p` currently knows about its upstream, compared at commit `head`.
function M.put(p, head)
	if not head or git.is_pinned(p) or not (p.checked_at or p.check_failed_at) then
		return
	end
	dirty[p.name] = {
		head = head,
		branch = p.branch,
		checked_at = p.checked_at,
		behind = p.checked_at and p.behind,
		revision_before = p.revision_before,
		revision_after = p.revision_after,
		upstream_branch = p.upstream_branch,
		pending_commits = p.pending_commits,
		failed_at = p.check_failed_at,
		error = p.check_failed_at and p.outdated_error,
	}
	schedule(FLUSH_MS)
end

function M.forget(name)
	if dirty[name] or read()[name] ~= nil then
		dirty[name] = false
		schedule(FLUSH_MS)
	end
end

-- The usable stored entry for `p`, or nil. The caller compares entry.head.
function M.get(p)
	local pending = dirty[p.name]
	if pending == false or git.is_pinned(p) then
		return nil
	end
	local e = sanitize(read()[p.name])
	if pending then
		e = merge(e, pending)
	end
	return e and e.branch == p.branch and e or nil
end

return M
