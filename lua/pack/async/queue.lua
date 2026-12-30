local state = require("pack.state")

local M = {}

M.max_concurrency = 5

-- The one bounded concurrency pump: run worker(item, done) for every item,
-- at most `limit` at a time. done() is idempotent per item.
function M.run_queued(items, worker, limit)
	limit = limit or M.max_concurrency
	local idx, inflight = 0, 0
	local pumping = false
	local function pump()
		if pumping then
			return
		end
		pumping = true
		while inflight < limit and idx < #items do
			idx = idx + 1
			inflight = inflight + 1
			local item = items[idx]
			local finished = false
			worker(item, function()
				if finished then
					return
				end
				finished = true
				inflight = inflight - 1
				pump()
			end)
		end
		pumping = false
	end
	pump()
end

-- Whether the time `t` of a check (or nil) is recent enough not to repeat it.
-- A time in the future (the clock was set back) is not.
function M.in_cooldown(t)
	local age = t and os.time() - t
	return age ~= nil and age >= 0 and age < require("pack.async").outdated_cooldown
end

-- Whether `p` should be fetched now, considering checks by other sessions.
function M.is_due(p)
	state.refresh_check(p)
	return not (M.in_cooldown(p.checked_at) or M.in_cooldown(p.check_failed_at))
end

function M.outdated_targets()
	local targets = {}
	for _, p in pairs(state.get_plugins()) do
		local probeable = (p.status == "installed" or p.status == "loaded") and not p.checking
		if not p.disabled and probeable and not require("pack.status").is_busy(p) then
			if M.is_due(p) then
				targets[#targets + 1] = p
			end
		end
	end
	return targets
end

return M
