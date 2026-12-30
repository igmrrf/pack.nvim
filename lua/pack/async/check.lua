-- Read-only outdated probe: fetch, then record behind count, revisions and
-- pending commits. Never mutates the base status.
local state = require("pack.state")
local runtime = require("pack.async.runtime")
local git_mod = require("pack.async.git")
local queue = require("pack.async.queue")

local M = {}

local function async()
	return require("pack.async")
end

-- done(throttled) is invoked exactly once when the check finishes on any path, so
-- callers can pair it with end_activity for accurate busy tracking. throttled is
-- true when the server refused the fetch for sending too many.
function M.check_outdated(plugin, done)
	done = done or function() end
	local finished = false
	local function finish(throttled)
		if finished then
			return
		end
		finished = true
		plugin.checking = nil
		done(throttled)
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

	if git_mod.is_pinned(plugin) then
		-- Never "outdated", whatever upstream has: no need to ask it.
		state.set_behind(plugin.name, 0)
		state.set_outdated_detail(plugin.name, {})
		runtime.ui_update()
		return finish()
	end
	plugin.checking = true

	runtime.git(plugin, { "fetch" }, dir, function(fetch_code, fetch_out)
		if fetch_code ~= 0 then
			-- A read-only outdated probe must NEVER mutate load status. A transient
			-- fetch failure (offline, DNS, private-repo auth prompt) would otherwise
			-- flip a not-yet-loaded lazy plugin to "error", and loader.load
			-- early-returns on "error" -- permanently killing that plugin's lazy
			-- triggers for the session. Record the probe error only; "error" stays
			-- reserved for real packadd/load failures. What an earlier check found
			-- (badge, pending commits) stays: it is still the best we know.
			local throttled = git_mod.is_throttled(fetch_out)
			state.set_check_failed(
				plugin.name,
				throttled and "Upstream is rate-limiting requests" or "Upstream fetch failed"
			)
			runtime.ui_update()
			return finish(throttled)
		end
		-- The commit this check compares; the stored result is tied to it.
		local head = git_mod.rev_of(dir, "HEAD")

		async().upstream_ref(plugin, dir, function(ref)
			if not ref then
				-- No resolvable upstream: not "outdated".
				state.set_behind(plugin.name, 0)
				state.set_outdated_detail(plugin.name, { head = head })
				runtime.ui_update()
				return finish()
			end

			runtime.git(plugin, { "rev-list", "--count", "HEAD.." .. ref }, dir, function(count_code, count_out)
				local behind = count_code == 0 and git_mod.parse_behind_count(count_out)
				if not behind then
					-- E.g. a configured branch upstream does not have. Delay this like
					-- a failed fetch, or every dashboard open would fetch it again.
					state.set_check_failed(plugin.name, "Could not compare with " .. ref)
					runtime.ui_update()
					return finish()
				end
				state.set_behind(plugin.name, behind)
				runtime.ui_update()

				if behind == 0 then
					state.set_outdated_detail(plugin.name, { head = head })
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
								head = head,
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

-- Check every plugin that is due. Once the server throttles one fetch, the
-- plugins still waiting are not fetched (more requests only prolong it) but
-- delayed like the one that failed.
function M.check_all_outdated()
	local A = async()
	local throttled = false
	A.run_queued(A.outdated_targets(), function(p, done)
		-- Asked again at its turn: another batch or session may have done it.
		if p.checking or not queue.is_due(p) then
			return done()
		end
		if throttled and not git_mod.is_pinned(p) then
			state.set_check_failed(p.name, "Skipped: upstream is rate-limiting requests")
			return done()
		end
		runtime.begin_activity()
		A.check_outdated(p, function(refused)
			if refused and not throttled then
				throttled = true
				vim.notify(
					("pack: %s was refused by upstream rate-limiting; skipping the remaining update checks for now"):format(
						p.name
					),
					vim.log.levels.WARN
				)
			end
			runtime.end_activity()
			done()
		end)
	end, A.max_concurrency)
	runtime.ui_update() -- outdated_targets may have restored stored results
end

-- Why a check asked for now would fetch nothing, or nil when it would.
local function nothing_due()
	local waiting, busy = false, false
	for _, p in pairs(state.get_plugins()) do
		local checkable = (p.status == "installed" or p.status == "loaded")
			and not p.disabled
			and not git_mod.is_pinned(p)
			and vim.uv.fs_stat((p.dir or "") .. "/.git") ~= nil
		if checkable then
			local owned = require("pack.status").is_busy(p)
			if not owned and not p.checking and queue.is_due(p) then
				return nil
			end
			waiting, busy = true, busy or owned
		end
	end
	if runtime.is_active() then
		return "an update check is already running"
	elseif busy then
		return "nothing to check yet: plugins are still being installed or updated"
	elseif not waiting then
		return "nothing to check: no installed plugin follows a branch"
	end
	local s = async().outdated_cooldown
	local every = s % 60 == 0 and ("%d minute%s"):format(s / 60, s == 60 and "" or "s") or ("%d seconds"):format(s)
	return "nothing to check yet: every plugin was checked, or its check failed, recently (at most once every "
		.. every
		.. ")"
end

-- The `c` key: check_all_outdated, but never without a visible reaction.
function M.check_now()
	local reason = nothing_due()
	M.check_all_outdated()
	if reason then
		vim.notify("pack: " .. reason, vim.log.levels.INFO)
	end
end

return M
