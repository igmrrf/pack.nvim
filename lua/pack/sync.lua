-- Shared sync planner/executor used by `S` / `:Pack sync` (all plugins) and
-- `s` (selected/cursor plugins). `plan` is pure: it classifies plugins into
-- install / update / clean / skipped_busy. `run` waits for in-flight outdated
-- checks, plans, executes, and notifies.
local state = require("pack.state")

local M = {}

-- A plugin a pack.job owns already has work in flight and must not be
-- re-queued by any update/sync entry point.
function M.is_busy(p)
	return p ~= nil and require("pack.status").is_busy(p)
end

local function eligible(p)
	return p and not p.disabled and p.managed ~= false and not p.is_local
end

-- Installed/loaded and either behind or never checked (behind == nil): sync
-- must not silently skip a plugin just because no outdated check ran yet. An
-- "up to date" restored from an earlier session counts only while it is recent.
function M.is_updatable(p)
	if p.status ~= "installed" and p.status ~= "loaded" then
		return false
	end
	if p.behind == nil or p.behind > 0 then
		return true
	end
	return p.check_restored == true and not require("pack.async.queue").in_cooldown(p.checked_at)
end

local function default_dir_exists(dir)
	return type(dir) == "string" and dir ~= "" and vim.fn.isdirectory(dir) == 1
end

local function sorted(t)
	table.sort(t)
	return t
end

-- plugins: list or name-keyed map of plugin records (the sync targets).
-- opts.dir_exists(dir) -> bool       (default: vim.fn.isdirectory)
-- opts.native_entries: list of native vim.pack.get() entries, for the clean pass
-- opts.configured: name-keyed map of ALL configured plugins (clean is global,
--                  never scoped to `plugins`)
function M.plan(plugins, opts)
	opts = opts or {}
	local dir_exists = opts.dir_exists or default_dir_exists
	local plan = { install = {}, update = {}, clean = {}, skipped_busy = {} }
	for _, p in pairs(plugins or {}) do
		if eligible(p) then
			if M.is_busy(p) then
				table.insert(plan.skipped_busy, p.name)
			elseif p.status == "missing" or (p.status == "error" and not dir_exists(p.dir)) then
				-- "error" with no directory is a failed install: retry it.
				table.insert(plan.install, p.name)
			elseif M.is_updatable(p) then
				table.insert(plan.update, p.name)
			end
		end
	end
	local configured = opts.configured or {}
	for _, entry in ipairs(opts.native_entries or {}) do
		local name = entry.spec and entry.spec.name
		if name and not (configured[name] and configured[name].managed) then
			table.insert(plan.clean, name)
		end
	end
	sorted(plan.install)
	sorted(plan.update)
	sorted(plan.clean)
	sorted(plan.skipped_busy)
	return plan
end

-- Split `names` into (accepted, busy) against `plugins` (default: state).
function M.partition_busy(names, plugins)
	plugins = plugins or state.get_plugins()
	local accepted, busy = {}, {}
	for _, name in ipairs(names) do
		if M.is_busy(plugins[name]) then
			table.insert(busy, name)
		else
			table.insert(accepted, name)
		end
	end
	return accepted, busy
end

local function refresh_ui()
	if package.loaded["pack.ui"] then
		pcall(require("pack.ui").update)
	end
end

local function native_entries()
	local pack = require("pack")
	local np = pack.native_pack
	if not (np and type(np.get) == "function") then
		return {}
	end
	local ok, list = pcall(np.get, nil, { info = false })
	if not ok then
		vim.notify("pack: could not list installed plugins: " .. tostring(list), vim.log.levels.WARN)
		return {}
	end
	return vim.tbl_filter(function(entry)
		return not (entry.spec and require("pack.broken").is_foreign(entry.spec.name))
	end, type(list) == "table" and list or {})
end

-- Remove `names` through the native wrapper, one at a time so a failure is
-- reported per plugin. Returns removed, failed name lists.
function M.clean(names)
	local pack = require("pack")
	local removed, failed = {}, {}
	for _, name in ipairs(names) do
		local del = pack.native_pack and pack.native_pack.del
		if pack.native_call("clean " .. name, del, { name }, { force = true }) then
			local p = state.get_plugins()[name]
			if p and not p.managed then
				state.remove_plugin(name)
			end
			require("pack.state.checks").forget(name)
			table.insert(removed, name)
			vim.notify("pack: Removed unused plugin " .. name)
		else
			table.insert(failed, name)
		end
	end
	if #failed > 0 then
		vim.notify("pack: Failed to remove unused plugin(s): " .. table.concat(failed, ", "), vim.log.levels.WARN)
	end
	if #names > 0 then
		refresh_ui()
	end
	return removed, failed
end

-- Plan the unused-plugin set from native state (used by :Pack clean / dashboard clean).
function M.unused()
	return M.plan({}, { native_entries = native_entries(), configured = state.get_plugins() }).clean
end

local function execute(plan, opts)
	local plugins = state.get_plugins()
	require("pack.status").notify_busy(plan.skipped_busy)
	M.clean(plan.clean)

	local specs = {}
	for _, name in ipairs(plan.install) do
		local ns = plugins[name] and state.to_native_spec(plugins[name])
		if ns then
			table.insert(specs, ns)
		end
	end
	if #specs > 0 then
		require("pack")._install_and_load(specs, false)
	end
	if #plan.update > 0 then
		require("pack.async").update_plugins(plan.update)
	end

	local queued = #specs > 0 or #plan.update > 0
	if queued or (not opts.names and #plan.clean > 0) then
		return
	end
	if #plan.skipped_busy > 0 then
		vim.notify("pack: Nothing to sync (remaining plugins are already in progress)", vim.log.levels.INFO)
	elseif opts.names and #opts.names == 1 then
		vim.notify("pack: '" .. opts.names[1] .. "' is already up to date", vim.log.levels.INFO)
	elseif opts.names then
		vim.notify("pack: selected plugins are already up to date", vim.log.levels.INFO)
	else
		vim.notify("pack: everything is up to date", vim.log.levels.INFO)
	end
end

local function targets(names)
	local all = state.get_plugins()
	if not names then
		return all
	end
	local out = {}
	for _, name in ipairs(names) do
		if all[name] then
			out[name] = all[name]
		end
	end
	return out
end

-- opts.names: plugin names to sync (nil = every configured plugin). Clean of
-- unused plugins always runs, regardless of scope.
-- opts.on_done(): called after the plan executes.
function M.run(opts)
	opts = opts or {}
	local function attempt(notified)
		for _, p in pairs(targets(opts.names)) do
			if eligible(p) and p.checking then
				if not notified then
					vim.notify("pack: Waiting for plugin checks to finish before syncing...", vim.log.levels.INFO)
				end
				vim.defer_fn(function()
					attempt(true)
				end, 200)
				return
			end
		end
		state.refresh_checks(opts.names) -- stored results, possibly from another session
		local plan = M.plan(targets(opts.names), {
			native_entries = native_entries(),
			configured = state.get_plugins(),
		})
		execute(plan, opts)
		if opts.on_done then
			opts.on_done(plan)
		end
	end
	attempt(false)
end

return M
