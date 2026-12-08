local H = require("tests.helpers")
local S = require("pack.status").display
local state = require("pack.state")
local loader = require("pack.loader")
local async = require("pack.async")
local pack = require("pack")

describe("pack.loader packadd failure (2.1)", function()
	it("marks a plugin 'error' on packadd failure and does not retry", function()
		state.init({ plugins = { "u/ghostplug" } }) -- never installed / not on packpath
		local errors = 0
		local orig = vim.notify
		vim.notify = function(msg, lvl)
			if lvl == vim.log.levels.ERROR and tostring(msg):find("ghostplug", 1, true) then
				errors = errors + 1
			end
		end

		loader.load("ghostplug")
		vim.notify = orig
		assert.equals("error", state.get_plugins()["ghostplug"].status)
		assert.equals(1, errors)

		-- Second load must be a no-op (guarded on "error"), not another failed attempt.
		vim.notify = function(msg, lvl)
			if lvl == vim.log.levels.ERROR and tostring(msg):find("ghostplug", 1, true) then
				errors = errors + 1
			end
		end
		loader.load("ghostplug")
		vim.notify = orig
		assert.equals(1, errors, "must not retry a plugin already marked error")
	end)
end)

describe("pack.async bounded concurrency (2.2)", function()
	it("runs queued work with at most `limit` in flight", function()
		local items = {}
		for i = 1, 12 do
			items[i] = i
		end
		local active, max_active, done_count = 0, 0, 0
		async.run_queued(items, function(_, done)
			active = active + 1
			max_active = math.max(max_active, active)
			vim.defer_fn(function()
				active = active - 1
				done_count = done_count + 1
				done()
			end, 10)
		end, 3)

		vim.wait(3000, function()
			return done_count == #items
		end)
		assert.equals(#items, done_count, "every item must complete")
		assert.is_true(max_active <= 3, "max concurrent was " .. max_active)
	end)

	it("excludes recently-checked plugins from outdated targets (cooldown)", function()
		state.init({ plugins = { "u/fresh.nvim", "u/stale.nvim" } })
		local plugins = state.get_plugins()
		plugins["fresh.nvim"].status = "installed"
		plugins["stale.nvim"].status = "installed"
		plugins["fresh.nvim"].checked_at = os.time()
		plugins["stale.nvim"].checked_at = os.time() - 100000
		async.outdated_cooldown = 300

		local names = {}
		for _, p in ipairs(async.outdated_targets()) do
			names[p.name] = true
		end
		assert.is_nil(names["fresh.nvim"], "fresh plugin is within cooldown, skip it")
		assert.is_true(names["stale.nvim"], "stale plugin is past cooldown, include it")
	end)
end)

describe("pack.async stuck-updating recovery (2.3)", function()
	local orig_native
	before_each(function()
		orig_native = pack.native_pack
	end)
	after_each(function()
		pack.native_pack = orig_native
	end)

	it("restores status if native update throws synchronously", function()
		state.init({ plugins = { "u/foo.nvim" } })
		local p = state.get_plugins()["foo.nvim"]
		H.clear_phase(p.name)
		p.status = "installed"
		pack.native_pack = {
			update = function()
				error("boom")
			end,
		}
		local orig_notify = vim.notify
		vim.notify = function() end
		async.update_plugins({ "foo.nvim" })
		vim.notify = orig_notify
		assert.equals("installed", p.status, "must not be left stuck in 'updating'")
	end)

	it("recovers plugins stuck in updating when no PackChanged event fires", function()
		state.init({ plugins = { "u/bar.nvim" } })
		local p = state.get_plugins()["bar.nvim"]
		H.clear_phase(p.name)
		p.status = "installed"
		local during
		pack.native_pack = {
			-- succeeds silently, emits no PackChanged(update)
			update = function()
				during = S(p)
			end,
		}
		async.update_recover_ms = 60000
		async.update_plugins({ "bar.nvim" })
		assert.equals("updating", during, "status flips to updating up front")
		-- Native update is synchronous: no PackChanged by the time it returns
		-- means nothing changed, so the plugin is restored right away -- the
		-- (here 60s) recovery timer is only a safety net.
		assert.equals("installed", S(p), "native's return must restore the prior status")
	end)

	it("does not prematurely flip a plugin with pending commits (real update in flight)", function()
		state.init({ plugins = { "u/slow.nvim" } })
		local p = state.get_plugins()["slow.nvim"]
		H.clear_phase(p.name)
		p.status = "installed"
		state.set_behind("slow.nvim", 3) -- had real pending work -> a genuine update
		local after_one_tick, after_deadline
		pack.native_pack = {
			-- Simulate a slow-but-real update: native pumps the event loop while
			-- its git jobs run (as vim.pack's own wait does), so the recover
			-- timer fires while the call is still in flight.
			update = function()
				vim.wait(70)
				after_one_tick = S(p)
				vim.wait(300, function()
					return S(p) ~= "updating"
				end)
				after_deadline = S(p)
			end,
		}
		async.update_recover_ms = 50
		local orig_notify = vim.notify
		vim.notify = function() end
		async.update_plugins({ "slow.nvim" })
		vim.notify = orig_notify

		-- Within 1 tick window: plugin with pending commits stays updating
		assert.equals("updating", after_one_tick, "a real in-flight update is granted 1 tick grace period")

		-- After second tick window (2 ticks total): max deadline forces recovery even if PackChanged never fired
		assert.equals("installed", after_deadline, "max recovery deadline forces recovery after 2 ticks")
		assert.equals("installed", p.status)
	end)
end)
