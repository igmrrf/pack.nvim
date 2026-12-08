-- Read-only outdated probe: fetch, then record behind count, revisions and
-- pending commits. Never mutates the base status.
local state = require("pack.state")
local runtime = require("pack.async.runtime")
local git_mod = require("pack.async.git")

local M = {}

local function async()
	return require("pack.async")
end

-- done() is invoked exactly once when the check finishes on any path, so callers
-- can pair it with end_activity for accurate busy tracking.
function M.check_outdated(plugin, done)
	done = done or function() end
	local finished = false
	local function finish()
		if finished then
			return
		end
		finished = true
		plugin.checking = nil
		done()
	end

	-- A plugin a job owns (mid-install/update/build) is never probed: its
	-- worktree is changing under us.
	if
		plugin.disabled
		or (plugin.status ~= "installed" and plugin.status ~= "loaded")
		or require("pack.status").is_busy(plugin)
	then
		return finish()
	end
	local dir = plugin.dir
	if not dir or dir == "" or vim.fn.isdirectory(dir) == 0 or not vim.uv.fs_stat(vim.fs.joinpath(dir, ".git")) then
		return finish()
	end
	-- Re-entrancy guard: a second check (double `c`, or `c` racing the auto-check
	-- on dashboard open) while this one is in flight would spawn a duplicate
	-- `git fetch` in the same worktree (lock contention, interleaved logs). Bail
	-- if one is already running; `checked_at` alone can't cover this because it's
	-- only set at the END of a successful check. Bail via done() directly, not
	-- finish() -- finish() clears `checking`, which belongs to the in-flight run.
	if plugin.checking then
		return done()
	end
	plugin.checking = true

	runtime.git(plugin, { "fetch" }, dir, function(fetch_code)
		if fetch_code ~= 0 then
			-- A read-only outdated probe must NEVER mutate load status. A transient
			-- fetch failure (offline, DNS, private-repo auth prompt) would otherwise
			-- flip a not-yet-loaded lazy plugin to "error", and loader.load
			-- early-returns on "error" -- permanently killing that plugin's lazy
			-- triggers for the session. Record the probe error only; "error" stays
			-- reserved for real packadd/load failures.
			state.set_outdated_detail(plugin.name, { error = "Upstream fetch failed" })
			runtime.ui_update()
			return finish()
		end

		async().upstream_ref(plugin, dir, function(ref)
			if not ref then
				-- Pinned (tag/commit/version) or no resolvable upstream: not "outdated".
				state.set_behind(plugin.name, 0)
				state.set_outdated_detail(plugin.name, {})
				runtime.ui_update()
				return finish()
			end

			runtime.git(plugin, { "rev-list", "--count", "HEAD.." .. ref }, dir, function(count_code, count_out)
				if count_code ~= 0 then
					return finish()
				end
				local behind = git_mod.parse_behind_count(count_out)
				if not behind then
					return finish()
				end
				state.set_behind(plugin.name, behind)
				runtime.ui_update()

				if behind == 0 then
					state.set_outdated_detail(plugin.name, {})
					return finish()
				end

				-- `--short` only tolerates one rev at a time; resolve full hashes and
				-- truncate ourselves.
				runtime.git(plugin, { "rev-parse", "HEAD", ref }, dir, function(rev_code, rev_out)
					local revision_before, revision_after
					if rev_code == 0 then
						local full_before, full_after = git_mod.parse_revision_pair(rev_out)
						revision_before = full_before and full_before:sub(1, 7)
						revision_after = full_after and full_after:sub(1, 7)
					end

					local upstream_branch = ref:gsub("^origin/", "")

					runtime.git(
						plugin,
						{ "log", "--format=%h │ %s", "HEAD.." .. ref },
						dir,
						function(log_code, log_out)
							local pending_commits = {}
							if log_code == 0 then
								pending_commits = git_mod.parse_pending_commits(log_out)
							end
							state.set_outdated_detail(plugin.name, {
								revision_before = revision_before,
								revision_after = revision_after,
								upstream_branch = upstream_branch,
								pending_commits = pending_commits,
							})
							runtime.ui_update()
							return finish()
						end
					)
				end)
			end)
		end) -- close M.upstream_ref callback
	end)
end

function M.check_all_outdated()
	local A = async()
	A.run_queued(A.outdated_targets(), function(p, done)
		runtime.begin_activity()
		A.check_outdated(p, function()
			runtime.end_activity()
			done()
		end)
	end, A.max_concurrency)
end

return M
