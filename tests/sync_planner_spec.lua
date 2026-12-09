local pack = require("pack")
local state = require("pack.state")
local ui = require("pack.ui")
local helpers = require("tests.helpers")

local BUSY = { "queued", "queued_update", "installing", "updating", "building" }
-- Busy = a pack.job owns the plugin; the test helper puts a plugin into the
-- in-flight phase the dashboard shows as each of these words.

-- Capture vim.notify for the duration of fn; returns { {msg=, level=} }.
local function capture_notify(fn)
	local seen = {}
	local orig = vim.notify
	vim.notify = function(msg, level)
		table.insert(seen, { msg = tostring(msg), level = level })
	end
	local ok, err = pcall(fn)
	vim.notify = orig
	assert(ok, err)
	return seen
end

local function any_msg(seen, pattern)
	for _, n in ipairs(seen) do
		if n.msg:find(pattern) then
			return n
		end
	end
	return nil
end

-- Stub async.update_plugins / update_plugin and pack._install_and_load; returns
-- a record table and a restore function.
local function stub_engine()
	local async = require("pack.async")
	local rec = { updated = nil, update_calls = 0, installed = nil }
	local orig_up, orig_one, orig_inst = async.update_plugins, async.update_plugin, pack._install_and_load
	async.update_plugins = function(names)
		rec.update_calls = rec.update_calls + 1
		rec.updated = vim.deepcopy(names)
		table.sort(rec.updated)
	end
	async.update_plugin = function(p)
		rec.update_calls = rec.update_calls + 1
		rec.updated = { p.name }
	end
	pack._install_and_load = function(specs)
		rec.installed = {}
		for _, s in ipairs(specs) do
			table.insert(rec.installed, s.name)
		end
		table.sort(rec.installed)
	end
	return rec,
		function()
			async.update_plugins, async.update_plugin, pack._install_and_load = orig_up, orig_one, orig_inst
		end
end

describe("pack.sync planner (pure)", function()
	local sync = require("pack.sync")
	after_each(function()
		require("pack.job")._reset()
	end)
	local function P(name, fields)
		return vim.tbl_extend("force", { name = name, managed = true, status = "installed" }, fields or {})
	end
	local no_dir = function()
		return false
	end
	local has_dir = function()
		return true
	end

	it("installs missing plugins and updates installed/loaded ones that are behind or never checked", function()
		local plan = sync.plan({
			P("a", { status = "missing" }),
			P("b", { status = "loaded", behind = nil }),
			P("c", { status = "installed", behind = 2 }),
			P("d", { status = "installed", behind = 0 }),
		}, { dir_exists = has_dir })
		assert.same({ "a" }, plan.install)
		assert.same({ "b", "c" }, plan.update)
		assert.same({}, plan.clean)
		assert.same({}, plan.skipped_busy)
	end)

	it("re-attempts a failed install (status error, directory absent) -- AC5", function()
		local plan = sync.plan({ P("x", { status = "error", dir = "/nonexistent/x" }) }, { dir_exists = no_dir })
		assert.same({ "x" }, plan.install)
	end)

	it("does not reinstall an errored plugin whose directory exists", function()
		local plan = sync.plan({ P("x", { status = "error", dir = "/some/x" }) }, { dir_exists = has_dir })
		assert.same({}, plan.install)
		assert.same({}, plan.update)
	end)

	it("skips every busy status instead of re-queueing it -- AC3", function()
		local plugins = {}
		for _, s in ipairs(BUSY) do
			table.insert(plugins, P(s .. "-p", { behind = 3 }))
			helpers.set_phase(s .. "-p", s)
		end
		local plan = sync.plan(plugins, { dir_exists = no_dir })
		assert.same({}, plan.install)
		assert.same({}, plan.update)
		local expected = {}
		for _, s in ipairs(BUSY) do
			table.insert(expected, s .. "-p")
		end
		table.sort(expected)
		assert.same(expected, plan.skipped_busy)
	end)

	it("ignores disabled, unmanaged and local plugins", function()
		local plan = sync.plan({
			P("dis", { status = "missing", disabled = true }),
			P("nat", { status = "missing", managed = false }),
			P("loc", { status = "missing", is_local = true }),
		}, { dir_exists = no_dir })
		assert.same({}, plan.install)
		assert.same({}, plan.update)
	end)

	it("plans clean for native entries no longer configured, independent of the target scope", function()
		local plan = sync.plan({ P("a", { behind = 0 }) }, {
			dir_exists = has_dir,
			native_entries = { { spec = { name = "a" } }, { spec = { name = "gone" } }, { spec = { name = "nat" } } },
			configured = { a = P("a"), nat = P("nat", { managed = false }) },
		})
		assert.same({ "gone", "nat" }, plan.clean)
	end)

	it("partition_busy splits names into accepted and busy", function()
		local plugins = { a = P("a"), b = P("b"), c = P("c") }
		helpers.set_phase("b", "updating")
		helpers.set_phase("c", "queued")
		local accepted, busy = sync.partition_busy({ "a", "b", "c" }, plugins)
		assert.same({ "a" }, accepted)
		assert.same({ "b", "c" }, busy)
	end)
end)

describe("sync entry points", function()
	local rec, restore
	local orig_get, orig_del

	before_each(function()
		helpers.reset()
		pack.setup({
			plugins = { { "user/foo.nvim" }, { "user/bar.nvim" } },
			ui = { auto_open = false },
		})
		orig_get, orig_del = pack.native_pack.get, pack.native_pack.del
		pack.native_pack.get = function()
			return {}
		end
		rec, restore = stub_engine()
	end)

	after_each(function()
		restore()
		pack.native_pack.get, pack.native_pack.del = orig_get, orig_del
		pcall(ui.close)
	end)

	local function set(name, status, behind)
		if vim.tbl_contains(BUSY, status) then
			helpers.set_phase(name, status)
		else
			state.get_plugins()[name].status = status
		end
		state.get_plugins()[name].behind = behind
	end

	for _, busy in ipairs(BUSY) do
		it(":Pack sync skips a plugin in status '" .. busy .. "' with a notice", function()
			set("foo.nvim", busy, 3)
			set("bar.nvim", "loaded", nil)
			local seen = capture_notify(function()
				vim.cmd("Pack sync")
			end)
			assert.same({ "bar.nvim" }, rec.updated)
			assert.is_nil(rec.installed)
			assert.truthy(any_msg(seen, "foo%.nvim"), "busy plugin must be named in a notice")
		end)
	end

	it(":Pack sync with every target busy notifies nothing to do and queues nothing -- AC10", function()
		set("foo.nvim", "updating", 1)
		set("bar.nvim", "installing", nil)
		local seen = capture_notify(function()
			vim.cmd("Pack sync")
		end)
		assert.equals(0, rec.update_calls)
		assert.is_nil(rec.installed)
		assert.truthy(any_msg(seen, "[Nn]othing to"), "must say there is nothing to do")
	end)

	it(":Pack sync never says nothing/up to date when work was queued -- AC10", function()
		set("foo.nvim", "loaded", 2)
		set("bar.nvim", "loaded", 0)
		local seen = capture_notify(function()
			vim.cmd("Pack sync")
		end)
		assert.same({ "foo.nvim" }, rec.updated)
		assert.is_nil(any_msg(seen, "[Nn]othing to"))
		assert.is_nil(any_msg(seen, "up to date"))
	end)

	it(":Pack sync retries a failed install (error + no directory) -- AC5", function()
		set("foo.nvim", "error", nil)
		set("bar.nvim", "loaded", 0)
		vim.fn.delete(state.get_plugins()["foo.nvim"].dir, "rf")
		vim.cmd("Pack sync")
		assert.same({ "foo.nvim" }, rec.installed)
	end)

	it("s retries a failed install (error + no directory) -- AC5", function()
		set("foo.nvim", "error", nil)
		vim.fn.delete(state.get_plugins()["foo.nvim"].dir, "rf")
		ui.open(pack.config)
		local actions = require("pack.ui.actions")
		actions.sync_one({ ["foo.nvim"] = true }, function() end)
		assert.same({ "foo.nvim" }, rec.installed)
	end)

	it("s skips a busy target with a notice and does not claim it is up to date", function()
		set("foo.nvim", "queued_update", 2)
		local seen = capture_notify(function()
			require("pack.ui.actions").sync_one({ ["foo.nvim"] = true }, function() end)
		end)
		assert.equals(0, rec.update_calls)
		assert.truthy(any_msg(seen, "foo%.nvim"))
		assert.is_nil(any_msg(seen, "up to date"))
	end)

	it("s also cleans unused plugins through the native wrapper -- AC9", function()
		set("foo.nvim", "loaded", 0)
		local deleted = {}
		pack.native_pack.get = function()
			return { { spec = { name = "foo.nvim" } }, { spec = { name = "stale.nvim" } } }
		end
		pack.native_pack.del = function(names)
			assert.is_true(pack._in_pack_op, "del must run inside native_call")
			vim.list_extend(deleted, names)
		end
		local seen = capture_notify(function()
			require("pack.ui.actions").sync_one({ ["foo.nvim"] = true }, function() end)
		end)
		assert.same({ "stale.nvim" }, deleted)
		assert.truthy(any_msg(seen, "Removed unused plugin stale%.nvim"))
	end)

	it("clean failure is reported, not announced as Removed, and the UI is refreshed -- AC9", function()
		set("foo.nvim", "loaded", 0)
		set("bar.nvim", "loaded", 0)
		pack.native_pack.get = function()
			return { { spec = { name = "stale.nvim" } } }
		end
		pack.native_pack.del = function()
			error("boom")
		end
		local refreshed = false
		local orig_update = ui.update
		ui.update = function()
			refreshed = true
		end
		local seen = capture_notify(function()
			vim.cmd("Pack sync")
		end)
		ui.update = orig_update
		assert.is_nil(any_msg(seen, "Removed unused plugin"))
		local failure = any_msg(seen, "stale%.nvim")
		assert.truthy(failure, "failure must name the plugin")
		assert.truthy(failure.level >= vim.log.levels.WARN)
		assert.is_true(refreshed, "dashboard must refresh after clean")
	end)

	it(":Pack clean reports failure instead of Removed", function()
		pack.native_pack.get = function()
			return { { spec = { name = "stale.nvim" } } }
		end
		pack.native_pack.del = function()
			error("boom")
		end
		local seen = capture_notify(function()
			vim.cmd("Pack clean")
		end)
		assert.is_nil(any_msg(seen, "Removed unused plugin"))
		assert.truthy(any_msg(seen, "stale%.nvim"))
	end)

	it(":Pack update <name> skips a busy plugin with a notice -- AC3", function()
		set("foo.nvim", "updating", 2)
		set("bar.nvim", "loaded", 2)
		local seen = capture_notify(function()
			vim.cmd("Pack update foo.nvim bar.nvim")
		end)
		assert.same({ "bar.nvim" }, rec.updated)
		assert.truthy(any_msg(seen, "foo%.nvim"))
	end)

	it(":Pack update <busy-only> queues nothing", function()
		set("foo.nvim", "building", 2)
		capture_notify(function()
			vim.cmd("Pack update foo.nvim")
		end)
		assert.equals(0, rec.update_calls)
	end)

	it("U (update all outdated) skips busy plugins -- AC3", function()
		set("foo.nvim", "queued_update", 2)
		set("bar.nvim", "loaded", 2)
		local seen = capture_notify(function()
			require("pack.ui.actions").update_all_outdated("outdated")
		end)
		assert.same({ "bar.nvim" }, rec.updated)
		assert.truthy(any_msg(seen, "foo%.nvim"))
	end)

	it("u on a selection skips busy plugins -- AC3", function()
		set("foo.nvim", "installing", nil)
		set("bar.nvim", "loaded", 2)
		capture_notify(function()
			require("pack.ui.actions").update_one(
				"all",
				{ ["foo.nvim"] = true, ["bar.nvim"] = true },
				function() end,
				function() end
			)
		end)
		assert.same({ "bar.nvim" }, rec.updated)
	end)

	it("u on a busy cursor plugin does nothing but notify -- AC3", function()
		set("foo.nvim", "updating", 2)
		local seen = capture_notify(function()
			require("pack.ui.actions").update_one("outdated", {}, function()
				return state.get_plugins()["foo.nvim"]
			end, function() end)
		end)
		assert.equals(0, rec.update_calls)
		assert.truthy(any_msg(seen, "foo%.nvim"))
	end)
end)
