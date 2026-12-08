local H = require("tests.helpers")
local S = require("pack.status").display
-- Regression tests for dashboard transition fixes:
--   AC4 ui.open on an already-open dashboard keeps filter/selection/focus, and
--       the auto_opened flag never auto-closes a dashboard the user owns.
--   AC6 the Outdated tab never runs a blocking vim.fn.system per repaint.
--   AC7 the spinner animates during installs/builds with an activity label.
local helpers = require("tests.helpers")
local ui = require("pack.ui")
local state = require("pack.state")

local function config_with(plugins, filter_fn)
	return {
		install_path = vim.fn.tempname() .. "-pack-install",
		ui = {
			border = "rounded",
			icons = { loaded = "*", not_loaded = "o", error = "x", sync = "~", queued = "q" },
			filter = filter_fn,
		},
		plugins = plugins,
	}
end

local function dashboard_text()
	local buf = vim.api.nvim_get_current_buf()
	return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function find_line(buf, pattern)
	for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
		if line:match(pattern) then
			return i
		end
	end
	error("pattern not found in buffer: " .. pattern)
end

local function close_all_but_one_window()
	local wins = vim.api.nvim_list_wins()
	for i = 2, #wins do
		pcall(vim.api.nvim_win_close, wins[i], true)
	end
end

describe("ui transition fixes", function()
	before_each(function()
		helpers.reset()
	end)

	after_each(function()
		pcall(ui.close)
		close_all_but_one_window()
	end)

	describe("AC4: ui.open on an already-open dashboard", function()
		it("keeps the search filter and selection", function()
			local config = config_with({ "user/foo.nvim", "user/bar.nvim" }, function(_, cb)
				cb("foo")
			end)
			state.init(config)
			ui.open(config)
			ui.filter()
			local buf = vim.api.nvim_get_current_buf()
			vim.api.nvim_win_set_cursor(0, { find_line(buf, "foo%.nvim"), 0 })
			ui.toggle_select()
			assert.is_nil(dashboard_text():match("bar%.nvim"))

			ui.open(config)
			ui.update() -- any later repaint (spinner tick, install progress)

			local text = dashboard_text()
			assert.is_nil(text:match("bar%.nvim"), "filter must survive a re-open:\n" .. text)
			assert.is_truthy(text:match("%[✓%] [^\n]*foo%.nvim"), "selection must survive a re-open:\n" .. text)
		end)

		it("does not steal focus when called with auto_opened", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local origin = vim.api.nvim_get_current_win()
			ui.open(config)
			local dash = vim.api.nvim_get_current_win()
			assert.are_not.equal(origin, dash)
			vim.api.nvim_set_current_win(origin)

			ui.open(config, { auto_opened = true })

			assert.equals(origin, vim.api.nvim_get_current_win())
			assert.is_true(vim.api.nvim_win_is_valid(dash))
		end)

		it("still focuses the dashboard when the user explicitly re-opens it", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local origin = vim.api.nvim_get_current_win()
			ui.open(config)
			local dash = vim.api.nvim_get_current_win()
			vim.api.nvim_set_current_win(origin)

			ui.open(config)

			assert.equals(dash, vim.api.nvim_get_current_win())
		end)
	end)

	describe("AC4: auto-close only for an untouched auto-opened dashboard", function()
		it("a dashboard the user re-opened explicitly is not auto-closed", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local p = state.get_plugins()["foo.nvim"]
			H.set_phase(p.name, "installing")
			ui.open(config, { auto_opened = true })
			local win = vim.api.nvim_get_current_win()

			ui.open(config) -- user presses :Pack while it is up: it is theirs now

			H.clear_phase(p.name)
			p.status = "installed"
			ui.update()
			vim.wait(50)
			assert.is_true(vim.api.nvim_win_is_valid(win))
		end)

		it("an auto-open after the batch already settled does not close on a later update", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local p = state.get_plugins()["foo.nvim"]
			H.clear_phase(p.name)
			p.status = "installed"
			ui.open(config, { auto_opened = true })
			local win = vim.api.nvim_get_current_win()

			-- Much later the user updates a plugin from the dashboard.
			H.set_phase(p.name, "updating")
			ui.update()
			H.clear_phase(p.name)
			p.status = "installed"
			ui.update()
			vim.wait(50)
			assert.is_true(vim.api.nvim_win_is_valid(win))
		end)

		it("a user who interacted with the auto-opened dashboard keeps it open", function()
			local config = config_with({ "user/foo.nvim", "user/bar.nvim" }, function(_, cb)
				cb("foo")
			end)
			state.init(config)
			local p = state.get_plugins()["foo.nvim"]
			H.set_phase(p.name, "installing")
			ui.open(config, { auto_opened = true })
			local win = vim.api.nvim_get_current_win()
			ui.filter()

			H.clear_phase(p.name)
			p.status = "installed"
			ui.update()
			vim.wait(50)
			assert.is_true(vim.api.nvim_win_is_valid(win))
			assert.is_nil(dashboard_text():match("bar%.nvim"))
		end)

		it("still auto-closes an untouched auto-opened dashboard after the batch", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local p = state.get_plugins()["foo.nvim"]
			H.set_phase(p.name, "installing")
			ui.open(config, { auto_opened = true })
			local win = vim.api.nvim_get_current_win()

			H.clear_phase(p.name)
			p.status = "installed"
			ui.update()
			vim.wait(100)
			assert.is_false(vim.api.nvim_win_is_valid(win))
		end)
	end)

	describe("AC6: Outdated tab never blocks on git", function()
		local repo

		before_each(function()
			repo = vim.fn.tempname() .. "-repo"
			vim.fn.mkdir(repo, "p")
			vim.fn.system({ "git", "-C", repo, "init", "-q" })
			vim.fn.system({
				"git",
				"-C",
				repo,
				"-c",
				"user.email=t@t",
				"-c",
				"user.name=t",
				"commit",
				"-q",
				"--allow-empty",
				"-m",
				"initial marker commit",
			})
		end)

		after_each(function()
			vim.fn.delete(repo, "rf")
		end)

		it("repaints an expanded building plugin without vim.fn.system and loads commits async", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local p = state.get_plugins()["foo.nvim"]
			p.dir = repo
			H.set_phase(p.name, "update_building")
			ui.open(config)
			ui.cycle_tab() -- all -> outdated

			local orig_system = vim.fn.system
			local calls = 0
			vim.fn.system = function(...)
				calls = calls + 1
				return orig_system(...)
			end
			local ok, err = pcall(function()
				for _ = 1, 5 do
					ui.update()
				end
			end)
			vim.fn.system = orig_system
			assert(ok, err)
			assert.equals(0, calls, "render must not call blocking vim.fn.system")

			local loaded = vim.wait(2000, function()
				ui.update()
				return dashboard_text():match("initial marker commit") ~= nil
			end, 20)
			assert.is_true(loaded, "recent commits should appear once loaded async:\n" .. dashboard_text())
		end)

		it("loads the commit log at most once across repaints", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local p = state.get_plugins()["foo.nvim"]
			p.dir = repo
			H.set_phase(p.name, "update_building")
			ui.open(config)
			ui.cycle_tab()

			local orig = vim.system
			local log_calls = 0
			vim.system = function(cmd, ...)
				if type(cmd) == "table" and vim.tbl_contains(cmd, "log") then
					log_calls = log_calls + 1
				end
				return orig(cmd, ...)
			end
			local ok, err = pcall(function()
				vim.wait(500, function()
					ui.update()
					return false
				end, 20)
			end)
			vim.system = orig
			assert(ok, err)
			assert.is_true(log_calls <= 1, "expected at most one git log, got " .. log_calls)
		end)
	end)

	describe("AC7: spinner", function()
		local function status_line()
			local buf = vim.api.nvim_get_current_buf()
			for _, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, 4, false)) do
				if l:match("…") then
					return l
				end
			end
			return nil
		end

		it("animates while a plugin installs even though only ui.update() was called", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			H.set_phase("foo.nvim", "installing")
			ui.open(config)
			local first = status_line()
			assert.is_truthy(first)
			local changed = vim.wait(1000, function()
				local now = status_line()
				return now ~= nil and now ~= first
			end, 20)
			assert.is_true(changed, "spinner frame should advance during install")
		end)

		it("labels installs, updates, builds and checks by activity", function()
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local p = state.get_plugins()["foo.nvim"]
			ui.open(config)

			H.set_phase(p.name, "installing")
			ui.update()
			assert.is_truthy(status_line():lower():match("installing…"))

			H.set_phase(p.name, "queued")
			ui.update()
			assert.is_truthy(status_line():lower():match("installing…"))

			H.set_phase(p.name, "building")
			ui.update()
			assert.is_truthy(status_line():lower():match("building…"))

			H.set_phase(p.name, "updating")
			ui.update()
			assert.is_truthy(status_line():lower():match("updating…"))

			H.clear_phase(p.name)
			p.status = "installed"
			p.checking = true
			ui.update()
			local l = status_line()
			p.checking = nil
			assert.is_truthy(l and l:lower():match("checking for updates…"), tostring(l))
		end)
	end)

	describe("R1-5: Updates tab and builds", function()
		local job = require("pack.job")
		local tabbar = require("pack.ui.render.tabbar")

		-- Drive a real job into its build phase: finish(changed=true) runs the
		-- post-change steps, which hold the member in "building" until the
		-- (scheduled) build hook runs.
		local function into_build_phase(kind)
			local config = config_with({ "user/foo.nvim" })
			state.init(config)
			local p = state.get_plugins()["foo.nvim"]
			p.dir = vim.fn.tempname()
			vim.fn.mkdir(p.dir, "p")
			p.status = "installed"
			p.build = function() end
			local id = job.request(kind, { "foo.nvim" })
			job.start(id, "foo.nvim")
			job.finish(id, "foo.nvim", { ok = true, changed = true })
			return config, p
		end

		local function settle()
			assert.is_true(vim.wait(1000, function()
				return not job.is_busy("foo.nvim")
			end, 5))
		end

		it("a build during an install is not counted or listed on Updates", function()
			local config, p = into_build_phase("install")
			assert.equals("building", S(p))
			assert.equals("install", select(2, job.phase("foo.nvim")))
			assert.equals(0, tabbar.get_tab_counts().outdated)
			ui.open(config)
			ui.cycle_tab() -- all -> outdated
			assert.is_nil(dashboard_text():match("foo%.nvim"), dashboard_text())
			assert.is_truthy(dashboard_text():match("Updates %(0%)"), dashboard_text())
			settle()
		end)

		it("a build after an update is counted and listed on Updates", function()
			local config, p = into_build_phase("update")
			assert.equals("building", S(p))
			assert.equals(1, tabbar.get_tab_counts().outdated)
			ui.open(config)
			ui.cycle_tab() -- all -> outdated
			assert.is_truthy(dashboard_text():match("foo%.nvim — building…"), dashboard_text())
			settle()
		end)

		it("a :Pack build job is not listed on Updates", function()
			state.init(config_with({ "user/foo.nvim" }))
			H.set_phase("foo.nvim", "building")
			assert.equals("build", select(2, job.phase("foo.nvim")))
			assert.equals(0, tabbar.get_tab_counts().outdated)
		end)
	end)
end)
