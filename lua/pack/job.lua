-- pack.job: owns all in-flight work (install / update / build) per plugin.
--
-- Interface
--   request(kind, names, opts) -> job_id|nil, accepted, rejected
--       kind: "install" | "update" | "build". Names already owned by another
--       job are rejected (never re-targeted). Accepted names start "queued".
--       opts.timeout_ms + opts.on_timeout(job_id, pending) arm ONE timer for
--       the job; pending maps unfinished names to their phase. on_timeout
--       returns true to re-arm (same job, still one timer). Without
--       on_timeout every pending member is finished with ok=false.
--       opts.records: name -> plugin record, for plugins not in pack.state.
--   start(job_id, name)        queued -> running.
--   finish(job_id, name, result, on_done?) -> took_effect
--       result = { ok, changed, fetched, err, lockfile, src, dir }. Takes effect once
--       per member; later calls, unknown or stale job ids are no-ops. Runs
--       pack.job.steps (base-status restore, behind clearing, and when
--       changed=true: lockfile entry, submodules, build hook), then releases
--       the plugin and calls on_done(outcome) when it took effect.
--   phase(name) -> nil | "queued" | "running" | "building", kind, job_id
--   is_busy(name?)             a job owns `name` (or any plugin when nil).
--   on_settled(cb)             cb(job_id, kind, outcomes) after every member
--       finished. outcomes: name -> { ok, changed, err, build_ok }; changed is
--       true only when the member succeeded and moved its worktree.
--
-- Invariants
--   * at most one active job per plugin;
--   * plugin.status (base status) is never used for transient phases -- the
--     dashboard derives its words through pack.status;
--   * each job owns at most one timer, cancelled when the job settles; a
--     timer that fires late (after settle or re-arm) does nothing;
--   * post-change steps run once per member whatever adapter reported the
--     change (native add/update via PackChanged, background clone or merge).
local M = {}

local jobs = {} -- id -> job
local active = {} -- plugin name -> job id
local next_id = 0
local settled_cbs = {}
local refresh_pending = false

-- Coalesced dashboard repaint: phase changes come in bursts.
local function refresh()
	if refresh_pending or not package.loaded["pack.ui"] then
		return
	end
	refresh_pending = true
	vim.schedule(function()
		refresh_pending = false
		local ui = package.loaded["pack.ui"]
		if ui and ui.update then
			pcall(ui.update)
		end
	end)
end

local function record(j, name)
	return (j.records and j.records[name]) or require("pack.state").get_plugins()[name]
end

local function cancel_timer(j)
	local t = j.timer
	j.timer = nil
	if t then
		pcall(function()
			if not t:is_closing() then
				t:stop()
				t:close()
			end
		end)
	end
end

local function default_timeout(job_id, pending)
	for name in pairs(pending) do
		M.finish(job_id, name, { ok = false, err = "timed out" })
	end
	return false
end

local function arm(j)
	local handle
	handle = vim.defer_fn(function()
		if jobs[j.id] ~= j or j.timer ~= handle then
			return -- late timer: job settled or re-armed meanwhile
		end
		j.timer = nil
		local pending = {}
		for name, m in pairs(j.members) do
			if not m.finished then
				pending[name] = m.phase
			end
		end
		local ok, rearm = pcall(j.opts.on_timeout or default_timeout, j.id, pending)
		if not ok then
			vim.notify("pack: job timeout handler failed: " .. tostring(rearm), vim.log.levels.ERROR)
			rearm = false
		end
		if rearm and jobs[j.id] == j and not j.timer then
			arm(j)
		end
	end, j.opts.timeout_ms)
	j.timer = handle
end

local function settle(j)
	cancel_timer(j)
	jobs[j.id] = nil
	for _, cb in ipairs(settled_cbs) do
		local ok, err = pcall(cb, j.id, j.kind, j.outcomes)
		if not ok then
			vim.notify("pack: on_settled callback failed: " .. tostring(err), vim.log.levels.ERROR)
		end
	end
	refresh()
end

function M.request(kind, names, opts)
	opts = opts or {}
	next_id = next_id + 1
	local j = {
		id = next_id,
		kind = kind,
		members = {},
		outcomes = {},
		left = 0,
		opts = opts,
		records = opts.records,
	}
	local accepted, rejected = {}, {}
	for _, name in ipairs(names or {}) do
		if active[name] then
			if not j.members[name] then
				table.insert(rejected, name)
			end
		else
			j.members[name] = { phase = "queued" }
			active[name] = j.id
			j.left = j.left + 1
			table.insert(accepted, name)
		end
	end
	if j.left == 0 then
		return nil, accepted, rejected
	end
	jobs[j.id] = j
	if opts.timeout_ms then
		arm(j)
	end
	refresh()
	return j.id, accepted, rejected
end

function M.start(job_id, name)
	local j = jobs[job_id]
	local m = j and j.members[name]
	if not m or m.finished or m.phase ~= "queued" then
		return false
	end
	m.phase = "running"
	refresh()
	return true
end

function M.finish(job_id, name, result, on_done)
	local j = jobs[job_id]
	local m = j and j.members[name]
	if not m or m.finished then
		return false
	end
	m.finished = true
	local function set_phase(phase)
		m.phase = phase
		refresh()
	end
	result = result or {}
	require("pack.job.steps").run(j.kind, name, record(j, name), result, set_phase, function(outcome)
		j.members[name] = nil
		j.outcomes[name] = {
			ok = outcome.ok,
			changed = (outcome.ok and result.changed) == true,
			err = outcome.err,
			build_ok = outcome.build_ok,
		}
		if active[name] == j.id then
			active[name] = nil
		end
		j.left = j.left - 1
		refresh()
		if on_done then
			local ok, err = pcall(on_done, outcome)
			if not ok then
				vim.notify("pack: completion of " .. name .. " failed: " .. tostring(err), vim.log.levels.ERROR)
			end
		end
		if j.left == 0 then
			settle(j)
		end
	end)
	return true
end

function M.phase(name)
	local id = active[name]
	local j = id and jobs[id]
	local m = j and j.members[name]
	if not m then
		return nil
	end
	return m.phase, j.kind, id
end

function M.is_busy(name)
	if name == nil then
		return next(active) ~= nil
	end
	return active[name] ~= nil
end

-- Returns an unsubscribe function.
function M.on_settled(cb)
	table.insert(settled_cbs, cb)
	return function()
		for i, f in ipairs(settled_cbs) do
			if f == cb then
				table.remove(settled_cbs, i)
				return
			end
		end
	end
end

-- Test seam: move the member `name` straight into `phase` (e.g. "building")
-- without running steps. No-op when no job owns it.
function M._set_phase(name, phase)
	local j = jobs[active[name]]
	local m = j and j.members[name]
	if m then
		m.phase = phase
		refresh()
	end
end

-- Test seam: drop `name` from its job without running any step (settling
-- the job if it was the last member), or every job when name is nil.
-- Timers are cancelled; on_settled subscribers are kept.
function M._reset(name)
	if name == nil then
		for _, j in pairs(jobs) do
			cancel_timer(j)
		end
		jobs, active = {}, {}
		require("pack.job.steps")._reset()
		return
	end
	local id = active[name]
	local j = id and jobs[id]
	active[name] = nil
	if j and j.members[name] then
		j.members[name] = nil
		j.left = j.left - 1
		if j.left == 0 then
			settle(j)
		end
	end
end

return M
