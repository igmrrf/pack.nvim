-- Update adapter: turns an update request into one pack.job and drives it
-- through native vim.pack (batched) and, with use_git, background git.
--
-- Completion signals per plugin:
--   * native: PackChanged(update) (handled in async/build.lua) finishes it with
--     changed=true. Native update is synchronous and emits nothing for a
--     no-op, so a member still running when the call returns ok is finished
--     right then with changed=false -- unless it had pending commits and HEAD
--     did not move: native logs per-plugin failures to nvim-pack.log instead
--     of throwing, so that is a failed update (ok=false, behind badge kept,
--     WARN). Names native does not know this session (background clones) are
--     kept out of the call, which would otherwise throw for the whole batch;
--     a vim.pack.get failure for any other reason is reported as an ERROR.
--     Local `dir` plugins are skipped up front (nobody manages their updates).
--     The job's single timer is only a safety net (one grace window for
--     plugins that had pending commits).
--   * background git: a failed fetch/merge finishes with ok=false (behind
--     badge kept); a merge that left HEAD where it was finishes at once with
--     changed=false (no build, submodules or lockfile rewrite); a merge that
--     moved HEAD rides the final native pass when native knows the plugin
--     (it keeps native's lockfile view in step) and is finished with
--     changed=true (lockfile entry, submodules, build) right after it -- a
--     no-op if PackChanged already did so. A plugin cloned in the background
--     this session skips that pass and is finished at once.
local state = require("pack.state")
local job = require("pack.job")
local bg_git = require("pack.async.bg_git")
local git = require("pack.async.git")

local M = {}

-- Split `items` into chunks of AT MOST `max_per_call` items each:
-- 12 -> {5,5,2}, 7 -> {5,2}, 3 -> {3}.
function M.split_batches(items, max_per_call)
	max_per_call = math.max(1, max_per_call or require("pack.async").update_batch_size)
	local batches = {}
	for i = 1, #items, max_per_call do
		local batch = {}
		for j = i, math.min(i + max_per_call - 1, #items) do
			table.insert(batch, items[j])
		end
		table.insert(batches, batch)
	end
	return batches
end

-- Thin helpers around the native vim.pack.update call used by run_native.
local native = {}

-- Whether native vim.pack knows `name` this session (active or in its cached
-- lockfile). A stub without `get` is assumed to know everything. Returns
-- true, or false plus the error when `get` failed for any other reason than
-- "not installed" (that one is a background clone native has not seen yet).
function native.knows(pack, name)
	local get = pack.native_pack.get
	if type(get) ~= "function" then
		return true
	end
	local ok, err = pcall(get, { name }, { info = false })
	if ok or tostring(err):find("is not installed", 1, true) then
		return ok
	end
	return false, tostring(err)
end

function native.head(p)
	return p and require("pack.lockfile").head_rev(p.dir) or nil
end

-- vim.pack.update(names) with force. A name native rejects as "not
-- installed" is handed to on_unknown and the call retried without it, so one
-- unknown plugin never sinks its batch. Returns ok, err.
function native.update(pack, names, on_unknown)
	while #names > 0 do
		pack._in_pack_op = true
		local ok, err = pcall(pack.native_pack.update, names, { force = true, silent = true })
		pack._in_pack_op = false
		local missing = not ok and tostring(err):match("Plugin `([^`]+)` is not installed")
		if not missing or not vim.tbl_contains(names, missing) then
			return ok, err
		end
		on_unknown(missing)
		for i = #names, 1, -1 do
			if names[i] == missing then
				table.remove(names, i)
			end
		end
	end
	return true
end

function native.warn(stuck, unknown)
	if #stuck > 0 then
		vim.notify(
			("pack: update of %s did not move HEAD; still outdated - see %s/nvim-pack.log"):format(
				table.concat(stuck, ", "),
				vim.fn.stdpath("log")
			),
			vim.log.levels.WARN
		)
	end
	if #unknown > 0 then
		vim.notify(
			"pack: "
				.. table.concat(unknown, ", ")
				.. " was installed this session; vim.pack can update it after a restart",
			vim.log.levels.WARN
		)
	end
end

function M.update_plugins(names)
	if not names or #names == 0 then
		return
	end
	local pack = require("pack")
	if not (pack.native_pack and pack.native_pack.update) then
		return
	end
	local A = require("pack.async")
	local plugins = state.get_plugins()
	local known, had_pending, locals = {}, {}, {}
	for _, name in ipairs(names) do
		local p = plugins[name]
		if p and p.is_local then
			-- A `dir` plugin is the user's own checkout: neither vim.pack nor
			-- background git manages it, so there is nothing to update.
			table.insert(locals, name)
		elseif p then
			table.insert(known, name)
			-- A real update (pending commits) gets a grace window; native is
			-- silent for a no-op, so that one is finished on the first tick.
			had_pending[name] = (p.behind or 0) > 0
		end
	end

	if #locals > 0 then
		vim.notify(
			"pack: skipping local plugin(s) (updates are not managed for `dir` plugins): " .. table.concat(locals, ", "),
			vim.log.levels.INFO
		)
	end

	local ticks, via_native = {}, {}
	local id, accepted, rejected = job.request("update", known, {
		timeout_ms = A.update_recover_ms,
		on_timeout = function(jid, pending)
			local rearm = false
			for name, phase in pairs(pending) do
				if phase == "running" and via_native[name] then
					ticks[name] = (ticks[name] or 0) + 1
					if had_pending[name] and ticks[name] < 2 then
						rearm = true
					else
						job.finish(jid, name, { ok = not had_pending[name], err = "timed out" })
					end
				else
					rearm = true -- still queued, or a background transfer in flight
				end
			end
			return rearm
		end,
	})
	if #rejected > 0 then
		require("pack.status").notify_busy(rejected)
	end
	if not id then
		return
	end

	local merged = {}
	local function pending_here(name)
		return select(3, job.phase(name)) == id
	end
	-- Finish a member native cannot take: a background clone from this session
	-- is not in native's session cache, and vim.pack.update throws
	-- "Plugin `x` is not installed" for the WHOLE batch if it is passed one.
	local function finish_unknown(name, unknown, get_err)
		if merged[name] then
			job.finish(id, name, { ok = true, changed = true, lockfile = true })
		elseif get_err then
			-- vim.pack.get failed for another reason: a restart won't help.
			vim.notify("pack: update failed for " .. name .. ": " .. get_err, vim.log.levels.ERROR)
			job.finish(id, name, { ok = false, err = get_err })
		else
			table.insert(unknown, name)
			job.finish(id, name, { ok = false, err = "not known to vim.pack until restart" })
		end
	end
	local function run_native(batch)
		local call, unknown, before, mark = {}, {}, {}, {}
		for _, name in ipairs(batch) do
			via_native[name] = not merged[name]
			job.start(id, name)
			local knows, get_err = native.knows(pack, name)
			if knows then
				table.insert(call, name)
				mark[name] = git.fetch_mark(plugins[name].dir)
				if had_pending[name] and not merged[name] then
					before[name] = native.head(plugins[name])
				end
			else
				finish_unknown(name, unknown, get_err)
			end
		end
		local ok, err = native.update(pack, call, function(name)
			finish_unknown(name, unknown)
		end)
		if not ok then
			vim.notify(
				"pack: update failed for " .. table.concat(call, ", ") .. ": " .. tostring(err),
				vim.log.levels.ERROR
			)
		end
		local stuck = {}
		for _, name in ipairs(call) do
			if merged[name] then
				job.finish(id, name, { ok = true, changed = true, lockfile = true })
			elseif not ok then
				job.finish(id, name, { ok = false, err = tostring(err) })
			elseif before[name] and pending_here(name) and before[name] == native.head(plugins[name]) then
				-- Native logs per-plugin failures to nvim-pack.log and returns
				-- normally: pending commits + no PackChanged + HEAD unmoved means
				-- the update failed. Keep the behind badge.
				table.insert(stuck, name)
				job.finish(id, name, { ok = false, err = "HEAD did not move" })
			else
				-- No PackChanged and nothing was pending: up to date, or native could
				-- not fetch, which it only logs. No-op when PackChanged finished it.
				local now = git.fetch_mark(plugins[name].dir)
				job.finish(id, name, { ok = true, changed = false, fetched = now ~= nil and now ~= mark[name] })
			end
		end
		native.warn(stuck, unknown)
		-- Native rewrote the lockfile from its session cache; put back the
		-- entries our background adapters wrote that the cache lacks.
		require("pack.job.steps").reassert_lockfile_entries()
	end

	if not A.use_git_enabled() then
		local batches = M.split_batches(accepted, A.update_batch_size)
		local i = 1
		local function next_batch()
			if i > #batches then
				return
			end
			run_native(batches[i])
			i = i + 1
			vim.defer_fn(next_batch, 10)
		end
		next_batch()
		return id
	end

	-- Background git handles plain tracking-branch worktrees; everything else
	-- (pins, unknown) rides the final native pass for its transfer.
	local bg_names, native_names = {}, {}
	for _, name in ipairs(accepted) do
		table.insert(bg_git.update_supported(plugins[name]) and bg_names or native_names, name)
	end
	local function reconcile()
		for _, batch in ipairs(M.split_batches(native_names, A.update_batch_size)) do
			run_native(batch)
		end
	end
	if #bg_names == 0 then
		reconcile()
		return id
	end
	local completed = 0
	A.run_queued(bg_names, function(name, done)
		job.start(id, name)
		bg_git.update_one(plugins[name], function(ok, moved)
			if ok and moved then
				merged[name] = true
				table.insert(native_names, name)
			elseif ok then
				job.finish(id, name, { ok = true, changed = false, fetched = true })
			else
				vim.notify(
					"pack: background update failed for " .. name .. " - see the plugin's log",
					vim.log.levels.ERROR
				)
				job.finish(id, name, { ok = false })
			end
			completed = completed + 1
			done()
			if completed == #bg_names then
				reconcile()
			end
		end)
	end, A.max_concurrency)
	return id
end

return M
