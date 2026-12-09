-- The one status vocabulary shared by the engine and the dashboard.
--
-- A plugin has two independent facts:
--   * base status  -- `plugin.status`: missing | installed | loaded | error.
--     Written by state (registration), loader (load/fail), reconcile and
--     pack.job when a job finishes (install success/failure, build failure).
--     Never borrowed for transient work.
--   * phase        -- owned by pack.job: nil | queued | running | building,
--     tagged with the job kind install | update | build.
--
-- The dashboard shows a single *display* word derived from both, so the
-- visible labels are unchanged: queued, queued_update, installing, updating,
-- building, or the base status when no job owns the plugin.
local M = {}

M.BASE = { missing = true, installed = true, loaded = true, error = true }

-- display word by job kind and phase
local DISPLAY = {
	install = { queued = "queued", running = "installing", building = "building" },
	update = { queued = "queued_update", running = "updating", building = "building" },
	build = { queued = "queued", running = "building", building = "building" },
}

-- Display words where a worker is actively doing something right now.
M.RUNNING = { installing = true, updating = true, building = true }

-- Display word -> All-tab group key. "queued_update" shares the Queued group;
-- the two are only kept apart so the Updates tab can ignore queued installs.
local GROUP = { queued_update = "queued" }
M.GROUPS = { "loaded", "installed", "missing", "queued", "installing", "updating", "building", "error" }

local function job()
	return require("pack.job")
end

local function name_of(p)
	if type(p) == "table" then
		return p.name
	end
	return p
end

-- Display word for a plugin record.
function M.display(p)
	if not p then
		return nil
	end
	local phase, kind = job().phase(p.name)
	if phase then
		return (DISPLAY[kind] or DISPLAY.install)[phase]
	end
	return p.status
end

-- True when a job owns the plugin (record or name). Every entry point that
-- would start work (U, u, s, S, :Pack update/sync, `c`) asks this.
function M.is_busy(p)
	local name = name_of(p)
	return name ~= nil and job().is_busy(name)
end

-- The one notice for plugins an entry point skipped because a job owns them
-- (`busy` is a name or a list of names). Every entry point reports through it.
M.BUSY_NOTICE = "pack: Skipping plugin(s) already in progress: "
function M.notify_busy(busy)
	if type(busy) == "string" then
		busy = { busy }
	end
	if busy and #busy > 0 then
		vim.notify(M.BUSY_NOTICE .. table.concat(busy, ", "), vim.log.levels.INFO)
	end
end

-- True when the plugin's log is live (worker running or an update check in flight).
function M.is_running(p)
	return p ~= nil and (M.RUNNING[M.display(p)] == true or p.checking == true)
end

-- Listed on the Updates tab: behind upstream, or owned by an UPDATE job in
-- any phase (queued_update, updating, or building after an update). A build
-- that is part of an install or of `:Pack build` is not an update.
function M.is_outdated_listed(p)
	if p.behind ~= nil and p.behind > 0 then
		return true
	end
	local phase, kind = job().phase(p.name)
	return phase ~= nil and kind == "update"
end

-- All-tab group key (unknown base statuses fall back to "installed").
function M.group(p)
	local word = M.display(p)
	word = GROUP[word] or word
	for _, g in ipairs(M.GROUPS) do
		if g == word then
			return g
		end
	end
	return "installed"
end

-- Status-line label, by priority of what the user cares most about.
function M.activity_label(plugins)
	local seen = {}
	for _, p in pairs(plugins) do
		seen[M.display(p) or ""] = true
		if p.checking then
			seen.checking = true
		end
	end
	if seen.installing or seen.queued then
		return "installing…"
	elseif seen.updating or seen.queued_update then
		return "updating…"
	elseif seen.building then
		return "building…"
	end
	return "checking for updates…"
end

return M
