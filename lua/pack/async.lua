-- Async engine facade: tunables plus the public entry points. The work lives
-- in submodules:
--   async/runtime.lua  log capture, debounced repaint, git runner, activity
--   async/check.lua    read-only outdated probe
--   async/update.lua   update adapter (native batches + background git)
--   async/bg_git.lua   background clone / fast-forward (config.use_git)
--   async/build.lua    build steps + PackChanged -> pack.job
--   async/queue.lua    the one bounded concurrency pump (run_queued)
-- In-flight phases are owned by pack.job; see lua/pack/job.lua.
local M = {}

M.max_log_lines = 500

-- Hard timeout (ms) for a single git process. Without it a hung fetch
-- (network black-hole, a credential prompt with no tty) would never call
-- back, wedging run_queued and the dashboard spinner. vim.system kills the
-- process on timeout and still invokes on_exit (non-zero code).
M.git_timeout = 60000

-- How long (s) after an outdated check, completed or failed, a plugin is not
-- fetched again. Results are stored, so this also holds across restarts.
M.outdated_cooldown = 300

-- How long (ms) an update job waits for native's PackChanged(update) before
-- its timer finishes still-running native members (native is silent for a
-- no-op update).
M.update_recover_ms = 30000

-- Maximum number of plugin names handed to native vim.pack.update per call,
-- so each native progress job stays small (U, S and :Pack update all funnel here).
M.update_batch_size = 5

local runtime = require("pack.async.runtime")
local git_mod = require("pack.async.git")
local queue_mod = require("pack.async.queue")
local check_mod = require("pack.async.check")
local bg_git = require("pack.async.bg_git")
local update_mod = require("pack.async.update")
local build_mod = require("pack.async.build")

M.max_concurrency = queue_mod.max_concurrency

M.parse_behind_count = git_mod.parse_behind_count
M.parse_revision_pair = git_mod.parse_revision_pair
M.parse_upstream_branch_name = git_mod.parse_upstream_branch_name
M.parse_pending_commits = git_mod.parse_pending_commits
M.is_throttled = git_mod.is_throttled

function M.upstream_ref(plugin, dir, cb)
	return git_mod.upstream_ref(plugin, dir, runtime.git, cb)
end

-- True while a read-only probe (outdated check) is in flight.
function M.is_busy()
	return runtime.is_active()
end

function M.check_outdated(plugin, done)
	return check_mod.check_outdated(plugin, done)
end

function M.check_all_outdated()
	return check_mod.check_all_outdated()
end

-- The same, asked for by the user: says so when nothing is due.
function M.check_now()
	return check_mod.check_now()
end

function M.run_queued(items, worker, limit)
	return queue_mod.run_queued(items, worker, limit)
end

function M.outdated_targets()
	return queue_mod.outdated_targets()
end

function M.use_git_enabled()
	local pack = require("pack")
	return pack.config and pack.config.use_git == true
end

function M.bg_install_supported(spec)
	return bg_git.install_supported(spec)
end

-- Clone `spec` in the background as an install job member (job_id) or a job
-- of its own; done(ok) after lockfile, submodules and build hook.
function M.install_via_git(spec, done, job_id)
	return bg_git.install(spec, done, job_id)
end

function M.bg_update_one(p, done)
	return bg_git.update_one(p, done or function() end)
end

function M.split_update_batches(items, max_per_call)
	return update_mod.split_batches(items, max_per_call)
end

-- Update plugins via native vim.pack (force=true: the dashboard IS the
-- confirmation). Busy plugins are skipped with a notice. Returns the job id.
function M.update_plugins(names)
	require("pack.state").refresh_checks(names) -- another session may have updated them
	return update_mod.update_plugins(names)
end

function M.update_plugin(plugin)
	return M.update_plugins({ plugin.name })
end

-- Run a plugin's build hook as a "build" job (`:Pack build`); done(skipped)
-- once, with skipped=true when another job owns the plugin (nothing ran).
function M.run_build_hook(plugin, done_cb)
	done_cb = done_cb or function() end
	if not plugin.build then
		return done_cb()
	end
	local job = require("pack.job")
	local id = job.request("build", { plugin.name }, { records = { [plugin.name] = plugin } })
	if not id then
		require("pack.status").notify_busy(plugin.name)
		return done_cb(true)
	end
	job.start(id, plugin.name)
	build_mod.run(plugin, runtime.append_log, function(ok)
		job.finish(id, plugin.name, { ok = ok }, function()
			done_cb()
		end)
	end)
end

function M.setup_build_hooks()
	return build_mod.setup_build_hooks()
end

function M.show_diff()
	require("pack.state").refresh_checks()
	return require("pack.async.diff").show_diff()
end

return M
