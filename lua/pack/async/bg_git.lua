-- Background-git adapter (config.use_git): clone and fast-forward plugins
-- with vim.system so the UI never blocks on a big transfer. It only moves
-- worktrees; completion (lockfile entry, submodules, build hook, status) is
-- reported to pack.job, which runs the shared post-change steps.
local state = require("pack.state")
local runtime = require("pack.async.runtime")

local M = {}

local SHA_PATTERN = "^%x%x%x%x%x%x%x[%x]*$"

-- A ref name passed to `git clone --branch` must never start with "-": git
-- would parse it as an option (argument injection), not a branch/tag.
local function safe_ref_name(value)
	if type(value) ~= "string" or value == "" or value:sub(1, 1) == "-" then
		return nil
	end
	return value
end

-- A plugin can be updated with background git only when nothing pins it to a
-- fixed revision and its directory is a real git worktree we can fast-forward.
function M.update_supported(p)
	if not p or p.disabled or p.is_local or p.managed == false then
		return false
	end
	if p.tag or p.commit or p.version or p.sem_version then
		return false
	end
	local dir = p.dir
	if not dir or dir == "" or vim.fn.isdirectory(dir) == 0 then
		return false
	end
	return vim.uv.fs_stat(vim.fs.joinpath(dir, ".git")) ~= nil
end

-- True when an install spec can be satisfied by a background `git clone`.
-- Branch/tag pins clone via --branch; commit hashes checkout after the clone.
-- Semver RANGES need native's resolution logic, so they are excluded.
function M.install_supported(spec)
	if type(spec) ~= "table" or not spec.src or not spec.name then
		return false
	end
	return spec.version == nil or type(spec.version) == "string"
end

-- Clone `spec` into native's opt dir; cb(ok, dir). A failed clone leaves no
-- directory behind (a half-cloned target would look "installed" to
-- normalize() on the next startup); only what we created is removed.
function M.clone(spec, cb)
	local dir = vim.fs.joinpath(state.native_opt_dir(), spec.name)
	local existed_before = vim.fn.isdirectory(dir) == 1
	local version = type(spec.version) == "string" and safe_ref_name(spec.version) or nil
	if type(spec.version) == "string" and not version then
		vim.notify(
			("pack: ignoring unsafe version %q for %s; cloning the default branch"):format(spec.version, spec.name),
			vim.log.levels.WARN
		)
	end
	local args = { "clone" }
	if version and not version:match(SHA_PATTERN) then
		-- Branches ("main") and tags ("v1.2.0"). Hex-like values are commits:
		-- clone the default branch, then check out the revision below.
		vim.list_extend(args, { "--branch", version })
	end
	vim.list_extend(args, { "--", spec.src, dir })

	local log_target = state.get_plugins()[spec.name] or { name = spec.name }
	local function fail(what)
		vim.notify(
			("pack: background git %s failed for %s - see the plugin's log"):format(what, spec.name),
			vim.log.levels.ERROR
		)
		if not existed_before and vim.fn.isdirectory(dir) == 1 then
			pcall(vim.fn.delete, dir, "rf")
		end
		cb(false, dir)
	end

	runtime.git(log_target, args, nil, function(code)
		if code ~= 0 then
			return fail(("clone (exit %d)"):format(code))
		end
		if not (version and version:match(SHA_PATTERN)) then
			return cb(true, dir)
		end
		runtime.git(log_target, { "checkout", "--detach", version }, dir, function(co_code)
			if co_code ~= 0 then
				return fail("checkout")
			end
			cb(true, dir)
		end)
	end)
end

-- Install `spec` as a member of job `job_id` (or of a job of its own when
-- nil): clone, then finish with changed=true so the job writes the lockfile
-- entry, initializes submodules and runs the build hook before done(ok).
function M.install(spec, done, job_id)
	done = done or function() end
	local job = require("pack.job")
	local id = job_id or job.request("install", { spec.name })
	if not id then
		require("pack.status").notify_busy(spec.name)
		return done(false)
	end
	job.start(id, spec.name)
	M.clone(spec, function(ok, dir)
		local took = job.finish(id, spec.name, {
			ok = ok,
			changed = ok,
			lockfile = true,
			src = spec.src,
			dir = dir,
		}, function(outcome)
			done(outcome.ok)
		end)
		if not took then
			done(ok)
		end
	end)
end

-- HEAD sha of `dir`, or nil when it cannot be read; cb(sha|nil).
local function head(p, dir, cb)
	runtime.git(p, { "rev-parse", "HEAD" }, dir, function(code, out)
		local sha = code == 0 and type(out) == "string" and out:match("^%s*(%x+)%s*$") or nil
		cb(sha and #sha >= 7 and sha or nil)
	end)
end

-- Fast-forward ONE plugin (fetch + ff-only merge); cb(ok, moved). `moved` is
-- false only when HEAD is known to be unchanged (a no-op update: nothing to
-- build, no lockfile entry to rewrite); an unreadable HEAD counts as moved.
function M.update_one(p, cb)
	local dir = p.dir
	head(p, dir, function(before)
		runtime.git(p, { "fetch" }, dir, function(fetch_code)
			if fetch_code ~= 0 then
				return cb(false, false)
			end
			require("pack.async").upstream_ref(p, dir, function(ref)
				if not ref then
					return cb(false, false)
				end
				runtime.git(p, { "merge", "--ff-only", ref }, dir, function(merge_code)
					if merge_code ~= 0 then
						return cb(false, false)
					end
					head(p, dir, function(after)
						cb(true, not (before and after and before == after))
					end)
				end)
			end)
		end)
	end)
end

return M
