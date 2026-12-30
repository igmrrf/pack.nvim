-- Install + load pipeline behind pack._install_and_load: already-present
-- plugins are (re)registered with native vim.pack in chunks; missing ones
-- become ONE "install" pack.job, drained through async/queue.run_queued by
-- either the background-git adapter or native vim.pack.add.
local state = require("pack.state")
local loader = require("pack.loader")
local job = require("pack.job")
local broken = require("pack.broken")

local M = {}

local function on_disk(name)
	return vim.fn.isdirectory(vim.fs.joinpath(state.native_opt_dir(), name)) == 1
end

local function is_no_version_error(err)
	return type(err) == "string" and err:find("No versions fit constraint", 1, true) ~= nil
end

-- lazy.nvim treats `version = "*"` (or any range) as "prefer a tagged release
-- if the repo has one" and silently tracks the default branch when it
-- doesn't. Native vim.pack hard-errors instead ("No versions fit
-- constraint"), so retry with the constraint dropped. Native's error never
-- names the failing spec, so a multi-spec batch falls back to one call PER
-- spec (native.add is idempotent for specs that already succeeded) rather
-- than stripping valid pins off co-batched siblings.
function M.add_with_version_fallback(specs, opts)
	local native = require("pack").native_pack
	local ok, err = pcall(native.add, specs, opts)
	if ok or not is_no_version_error(err) then
		return ok, err
	end

	if #specs > 1 then
		local final_ok, final_err = true, nil
		for _, spec in ipairs(specs) do
			local spec_ok, spec_err = M.add_with_version_fallback({ spec }, opts)
			if not spec_ok then
				final_ok, final_err = spec_ok, spec_err
			end
		end
		return final_ok, final_err
	end

	local spec = specs[1]
	if not spec or spec.version == nil then
		return ok, err
	end
	local stripped = vim.tbl_extend("force", {}, spec)
	stripped.version = nil
	local retry_ok, retry_err = pcall(native.add, { stripped }, opts)
	if retry_ok then
		vim.notify(
			("pack: '%s' has no tagged releases matching its version constraint; tracking its default branch instead"):format(
				spec.name
			),
			vim.log.levels.WARN
		)
		return true, nil
	end
	return retry_ok, retry_err
end

-- Native's session cache can still list a clone we removed; it then "loads"
-- the absent directory.
local function load_fn(data)
	local name = data.spec and data.spec.name
	if not (broken.repaired[name] and vim.fn.isdirectory(data.path) == 0) then
		loader.load_fn(data)
	end
end

local function native_add(specs, confirm)
	local pack = require("pack")
	local opts = { load = load_fn, confirm = confirm, silent = true }
	pack._in_pack_op = true
	local ok, err = M.add_with_version_fallback(specs, opts)
	local drop = not ok and broken.recover()
	if ok then
		broken.scan_passed()
	elseif drop then
		specs = vim.tbl_filter(function(spec)
			return not drop[spec.name]
		end, specs)
		ok, err = M.add_with_version_fallback(specs, opts)
	end
	pack._in_pack_op = false
	-- Native may have rewritten the lockfile from its session cache.
	require("pack.job.steps").reassert_lockfile_entries()
	if not ok then
		vim.notify("pack: native vim.pack.add failed: " .. tostring(err), vim.log.levels.WARN)
	end
	return ok, err
end

-- Install one missing plugin. When native reports success for a clone we removed
-- but nothing is on disk, it was called before the removal and still takes the
-- plugin for installed: make it forget the plugin, then add it once more.
local function native_install(spec, confirm)
	local ok, err = native_add({ spec }, confirm)
	if not broken.repaired[spec.name] then
		return ok, err
	end
	if ok and not on_disk(spec.name) then
		pcall(require("pack").native_pack.del, { spec.name }, { force = true })
		ok, err = native_add({ spec }, confirm)
		if ok and not on_disk(spec.name) then
			ok, err = false, "restart Neovim to install it"
		end
	end
	if not ok then
		-- pack.silence drops messages that name native's module.
		local reason = tostring(err):gsub("vim%.pack", "native")
		vim.notify(("pack: could not reinstall %s: %s"):format(spec.name, reason), vim.log.levels.WARN)
	end
	return ok, err
end

local function refresh_ui(opts)
	if package.loaded["pack.ui"] then
		pcall(function()
			require("pack.ui").update(opts)
		end)
	end
end

-- Load a background-cloned plugin directly: native's in-memory lockfile
-- cache doesn't know the new directory (an add() would try to re-clone);
-- native adopts it from the lockfile on the next startup.
local function load_cloned(spec)
	if broken.hold_if_empty(spec.name, vim.fs.joinpath(state.native_opt_dir(), spec.name)) then
		return
	end
	if not loader.load_fn then
		pcall(vim.cmd.packadd, spec.name)
		return
	end
	local ok, err = pcall(loader.load_fn, { spec = spec, path = vim.fs.joinpath(state.native_opt_dir(), spec.name) })
	if not ok then
		vim.notify(
			"pack: failed to load " .. spec.name .. " after background clone: " .. tostring(err),
			vim.log.levels.ERROR
		)
		state.update_status(spec.name, "error")
	end
end

local function install_missing(id, specs, confirm)
	local pack = require("pack")
	local async = require("pack.async")
	local use_git = async.use_git_enabled()
	local auto_open = pack.config and pack.config.ui and (pack.config.ui.auto_open ~= false)
	local total, completed = #specs, 0
	-- Auto-open at most ONCE per install batch: re-opening on every completion
	-- would steal focus back (or reopen a dashboard the user closed).
	local auto_opened = false

	local function advance(done)
		completed = completed + 1
		if auto_open and not auto_opened then
			auto_opened = true
			pcall(function()
				require("pack.ui").open(pack.config, { auto_opened = true })
			end)
		end
		refresh_ui()
		if completed == total then
			loader.flush_pending()
			refresh_ui({ jump_to_first = true })
		end
		done()
	end

	local function worker(spec, done)
		job.start(id, spec.name)
		if use_git and async.bg_install_supported(spec) then
			async.install_via_git(spec, function(cloned)
				if cloned then
					load_cloned(spec)
				end
				advance(done)
			end, id)
			return
		end
		-- Native: PackChanged(install) fired inside add() already finished the
		-- member with changed=true; this is the fallback (failure / no event).
		local ok, err = native_install(spec, confirm)
		job.finish(id, spec.name, { ok = ok, err = err })
		-- Pace synchronous native installs so they don't lock the UI.
		if #vim.api.nvim_list_uis() == 0 then
			advance(done)
		else
			vim.defer_fn(function()
				advance(done)
			end, 10)
		end
	end

	-- Native add() blocks until its clone finishes, so native-only specs get a
	-- limit=1 queue; background clones run up to max_concurrency at once.
	local bg_specs, native_specs = {}, {}
	for _, spec in ipairs(specs) do
		table.insert((use_git and async.bg_install_supported(spec)) and bg_specs or native_specs, spec)
	end
	async.run_queued(bg_specs, worker, use_git and async.max_concurrency or 1)
	async.run_queued(native_specs, worker, 1)
end

-- Hand a batch of native specs to native vim.pack (which clones/checks out and
-- calls loader.load_fn per plugin instead of sourcing), then run our ordered
-- loader. Native never touches runtimepath - we own all loading.
function M.install_and_load(native_specs, confirm)
	local pack = require("pack")
	if pack.native_pack and pack.native_pack.add and #native_specs > 0 then
		broken.repair(native_specs)
		native_specs = broken.without_held(native_specs)
		local missing, present = {}, {}
		for _, spec in ipairs(native_specs) do
			local p = state.find_plugin(spec.name, spec.src)
			if p and (not p.dir or p.dir == "" or vim.fn.isdirectory(p.dir) == 0) then
				-- An entry with an empty revision makes native check out nothing.
				require("pack.lockfile").drop_empty_rev(spec.name)
				table.insert(missing, spec)
			else
				table.insert(present, spec)
			end
		end

		for _, chunk in ipairs(require("pack.delegate").chunk_array(present, 10)) do
			-- The first call may have uncovered another clone to hold back.
			native_add(broken.without_held(chunk), confirm)
		end

		-- Native's first call can itself install plugins that have a lockfile
		-- entry, and can uncover a broken clone: look at the disk again.
		local n_missing, candidates = #missing, vim.list_extend(missing, present)
		missing = {}
		for i, spec in ipairs(candidates) do
			local was_missing = i <= n_missing
			local phase = job.phase(spec.name)
			if was_missing and on_disk(spec.name) and phase ~= "queued" and phase ~= "running" then
				native_add({ spec }, confirm)
			elseif was_missing or (broken.repaired[spec.name] and not on_disk(spec.name)) then
				table.insert(missing, spec)
			end
		end

		if #missing > 0 then
			local names = {}
			for _, spec in ipairs(missing) do
				table.insert(names, spec.name)
			end
			-- Plugins another job already installs are rejected, not re-queued.
			local id, accepted = job.request("install", names)
			if id then
				local wanted = {}
				for _, name in ipairs(accepted) do
					wanted[name] = true
				end
				local specs = vim.tbl_filter(function(spec)
					return wanted[spec.name]
				end, missing)
				if vim.v.vim_did_init == 0 then
					vim.api.nvim_create_autocmd("VimEnter", {
						once = true,
						callback = function()
							vim.defer_fn(function()
								install_missing(id, specs, confirm)
							end, 50)
						end,
					})
				else
					install_missing(id, specs, confirm)
				end
			end
		end
	end
	-- Local (dir=) plugins never reach native; enqueue them for the same ordered
	-- load pass so they load at startup like everything else.
	loader.queue_local_plugins()
	loader.flush_pending()
end

return M
