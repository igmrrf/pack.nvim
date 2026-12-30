-- Outdated checks across sessions: stored results, the re-check delay after
-- success and failure, pinned plugins, throttling, and a damaged store.
-- Fetches are counted with a `git` shim on PATH in front of real git.
local H = require("tests.helpers")
local state = require("pack.state")
local async = require("pack.async")
local sync = require("pack.sync")

local uv = vim.uv
local T0 = 1800000000

describe("stored outdated checks", function()
	local root, store_file, orig_path, orig_time, orig_notify, now, notes

	local function git(dir, ...)
		local out = vim.fn.system({
			"git",
			"-C",
			dir,
			"-c",
			"user.email=t@example.com",
			"-c",
			"user.name=t",
			...,
		})
		assert.equals(0, vim.v.shell_error, out)
		return vim.trim(out)
	end

	local function commit(dir, msg)
		vim.fn.writefile({ msg }, dir .. "/f.txt", "a")
		git(dir, "add", "f.txt")
		git(dir, "commit", "-q", "-m", msg)
	end

	-- An upstream with one commit and a clone of it in native's opt dir.
	local function make(name)
		local up = root .. "/up/" .. name
		vim.fn.mkdir(up, "p")
		git(up, "init", "-q", "-b", "main")
		commit(up, "one " .. name)
		local clone = state.native_opt_dir() .. "/" .. name
		git(root, "clone", "-q", up, clone)
		return up, clone
	end

	local function fetches()
		local n = 0
		if vim.fn.filereadable(root .. "/git.log") == 1 then
			for _, l in ipairs(vim.fn.readfile(root .. "/git.log")) do
				n = n + (l:match("^fetch") and 1 or 0)
			end
		end
		return n
	end

	local function fail_fetch(message)
		if message then
			vim.fn.writefile({ message }, root .. "/fetch-fails")
		else
			vim.fn.delete(root .. "/fetch-fails")
		end
	end

	-- A new session: whatever is on disk is all it knows. Stored results are taken
	-- over when something first needs them (dashboard, sync, update, diff).
	local function new_session(specs)
		local checks = package.loaded["pack.state.checks"]
		if checks then
			checks.flush()
			checks._reset_for_testing()
			checks._set_path_for_testing(store_file)
		end
		state.init({ plugins = specs })
		state.refresh_checks()
		return state.get_plugins()
	end

	local function check_all()
		async.check_all_outdated()
		assert.is_true(vim.wait(10000, function()
			return not async.is_busy()
		end, 10))
	end

	before_each(function()
		H.reset()
		root = vim.fn.tempname()
		vim.fn.mkdir(root .. "/bin", "p")
		store_file = root .. "/state/outdated.json"
		local real = vim.fn.exepath("git")
		vim.fn.writefile({
			"#!/bin/sh",
			("echo \"$*\" >> '%s/git.log'"):format(root),
			("if [ \"$1\" = fetch ] && [ -f '%s/fetch-fails' ]; then cat '%s/fetch-fails' >&2; exit 128; fi"):format(
				root,
				root
			),
			("exec '%s' \"$@\""):format(real),
		}, root .. "/bin/git")
		uv.fs_chmod(root .. "/bin/git", 493)
		orig_path = vim.env.PATH
		vim.env.PATH = root .. "/bin:" .. orig_path
		now = T0
		orig_time = os.time
		os.time = function(t)
			return t and orig_time(t) or now
		end
		notes = {}
		orig_notify = vim.notify
		vim.notify = function(msg)
			notes[#notes + 1] = tostring(msg)
		end
		local ok, checks = pcall(require, "pack.state.checks")
		if ok then
			checks._reset_for_testing()
			checks._set_path_for_testing(store_file)
		end
	end)

	after_each(function()
		vim.env.PATH = orig_path
		os.time = orig_time
		vim.notify = orig_notify
		uv.fs_chmod(root .. "/state", 493)
		vim.fn.delete(root, "rf")
	end)

	describe("across sessions", function()
		it("does not fetch again inside the delay and restores the whole result", function()
			local up = make("a.nvim")
			commit(up, "two")
			new_session({ "u/a.nvim" })
			check_all()
			assert.equals(1, fetches())

			now = T0 + 200
			local p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.equals(1, p.behind)
			assert.equals(T0, p.checked_at)
			assert.equals("main", p.upstream_branch)
			assert.equals(7, #p.revision_before)
			assert.equals(git(up, "rev-parse", "HEAD"):sub(1, 7), p.revision_after)
			assert.equals(1, #p.pending_commits)
			assert.matches(" │ two$", p.pending_commits[1])
			check_all()
			assert.equals(1, fetches(), "still inside the delay")

			now = T0 + 301
			check_all()
			assert.equals(2, fetches(), "delay over")
		end)

		it("treats a plugin whose HEAD moved since the check as never checked", function()
			local up, clone = make("a.nvim")
			commit(up, "two")
			new_session({ "u/a.nvim" })
			check_all()
			git(clone, "pull", "-q")

			local p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.is_nil(p.behind)
			assert.is_nil(p.pending_commits)
			assert.is_true(sync.is_updatable(p))
			local before = fetches()
			check_all()
			assert.equals(before + 1, fetches())
			assert.equals(0, p.behind)
		end)

		it("ignores a result for another branch of the same HEAD", function()
			make("a.nvim")
			new_session({ "u/a.nvim" })
			check_all()
			local p = new_session({ { "u/a.nvim", branch = "dev" } })["a.nvim"]
			assert.is_nil(p.behind)
			assert.is_nil(p.checked_at)
		end)

		it("picks up a check another running session made meanwhile", function()
			make("a.nvim")
			local p = new_session({ "u/a.nvim" })["a.nvim"]
			local head = git(p.dir, "rev-parse", "HEAD")
			vim.fn.mkdir(root .. "/state", "p")
			vim.fn.writefile({
				vim.json.encode({
					version = 1,
					plugins = { ["a.nvim"] = { head = head, behind = 0, checked_at = T0 } },
				}),
			}, store_file)
			check_all()
			assert.equals(0, fetches())
			assert.equals(0, p.behind)
		end)

		it("does not let an old 'up to date' hide updates from sync", function()
			make("a.nvim")
			new_session({ "u/a.nvim" })
			check_all()

			now = T0 + 100
			local p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.is_false(sync.is_updatable(p), "fresh: nothing to update")
			now = T0 + 1000
			assert.is_true(sync.is_updatable(p), "restored result went out of date in this session")
			p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.is_nil(p.behind)
			assert.is_true(sync.is_updatable(p))
		end)

		it("keeps an old 'N behind' badge until the next check", function()
			local up = make("a.nvim")
			commit(up, "two")
			new_session({ "u/a.nvim" })
			check_all()
			now = T0 + 90000
			local p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.equals(1, p.behind)
			check_all()
			assert.equals(2, fetches())
		end)
	end)

	describe("after a job", function()
		local job = require("pack.job")
		local function update(name)
			local id = job.request("update", { name })
			job.finish(id, name, { ok = true, changed = true })
		end

		it("stores 'up to date' for an update that reached upstream", function()
			local up, clone = make("a.nvim")
			commit(up, "two")
			new_session({ "u/a.nvim" })
			check_all()
			git(clone, "pull", "-q")
			update("a.nvim")
			local before = fetches()
			local p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.equals(0, p.behind)
			assert.is_nil(p.pending_commits)
			check_all()
			assert.equals(before, fetches())
		end)

		describe("that found nothing to update", function()
			local pack = require("pack")
			local orig_use_git

			before_each(function()
				orig_use_git = pack.config.use_git
				-- Like native: fetch every plugin and only log a failure.
				pack.native_pack.update = function(names)
					for _, name in ipairs(names) do
						vim.system({ "git", "fetch", "-q" }, { cwd = state.get_plugins()[name].dir }):wait()
					end
				end
			end)
			after_each(function()
				pack.config.use_git = orig_use_git
			end)

			local function run_update()
				async.update_plugins({ "a.nvim" })
				assert.is_true(vim.wait(10000, function()
					return not job.is_busy() and not async.is_busy()
				end, 10))
			end

			for _, use_git in ipairs({ false, true }) do
				it(("does not hide an update from the next session when it was offline (use_git=%s)"):format(use_git), function()
					local up = make("a.nvim")
					pack.config.use_git = use_git
					new_session({ "u/a.nvim" })
					commit(up, "two")
					fail_fetch("fatal: Could not resolve host: x")
					run_update()

					fail_fetch(nil)
					local p = new_session({ "u/a.nvim" })["a.nvim"]
					assert.is_nil(p.behind)
					assert.is_true(sync.is_updatable(p))
					check_all()
					assert.equals(1, p.behind)
				end)

				it(("stores 'up to date' when upstream said so (use_git=%s)"):format(use_git), function()
					make("a.nvim")
					pack.config.use_git = use_git
					new_session({ "u/a.nvim" })
					run_update()
					local before = fetches()
					local p = new_session({ "u/a.nvim" })["a.nvim"]
					assert.equals(0, p.behind)
					check_all()
					assert.equals(before, fetches())
				end)
			end

			it("is no check: the next one is not delayed, and its failure does not store 'up to date'", function()
				make("a.nvim")
				local p = new_session({ "u/a.nvim" })["a.nvim"]
				fail_fetch("fatal: Could not resolve host: x")
				run_update()
				assert.equals(0, p.behind)
				local before = fetches()
				check_all()
				assert.equals(before + 1, fetches())
				p = new_session({ "u/a.nvim" })["a.nvim"]
				assert.is_nil(p.behind)
				assert.is_nil(p.checked_at)
				assert.equals("Upstream fetch failed", p.outdated_error)
			end)
		end)

		it("stores nothing for a change native made on its own, which may have been offline", function()
			local up, clone = make("a.nvim")
			commit(up, "two")
			new_session({ "u/a.nvim" })
			git(clone, "pull", "-q")
			commit(up, "three")
			async.setup_build_hooks()
			vim.api.nvim_exec_autocmds("PackChanged", {
				data = { kind = "update", spec = { name = "a.nvim", src = "u/a.nvim" }, path = clone },
			})
			local p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.is_nil(p.behind)
			check_all()
			assert.equals(1, p.behind)
		end)

		it("stores nothing when the job left HEAD away from upstream (:Pack restore)", function()
			local up, clone = make("a.nvim")
			commit(up, "two")
			new_session({ "u/a.nvim" })
			check_all()
			git(clone, "pull", "-q")
			git(clone, "checkout", "-q", "--detach", "HEAD~1")
			update("a.nvim")
			local p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.is_nil(p.behind)
			assert.is_nil(p.checked_at)
		end)

		it("forgets removed plugins", function()
			make("a.nvim")
			make("b.nvim")
			new_session({ "u/a.nvim", "u/b.nvim" })
			check_all()
			state.remove_plugin("a.nvim")
			sync.clean({ "b.nvim" })
			new_session({})
			local left = vim.json.decode(table.concat(vim.fn.readfile(store_file), "\n"))
			assert.is_nil(left.plugins["a.nvim"])
			assert.is_nil(left.plugins["b.nvim"])
		end)
	end)

	it("a failed fetch delays the next one, in this session and the next, and keeps the badge", function()
		local up = make("a.nvim")
		commit(up, "two")
		make("new.nvim")
		new_session({ "u/a.nvim" })
		check_all()
		now = T0 + 1000
		fail_fetch("fatal: unable to access 'https://x/': Could not resolve host: x")
		local plugins = new_session({ "u/a.nvim", "u/new.nvim" })
		check_all()
		assert.equals(3, fetches())
		local function verify(p, q)
			assert.equals(1, p.behind)
			assert.equals(1, #p.pending_commits)
			assert.equals(T0, p.checked_at, "a failure is not a check")
			assert.equals("Upstream fetch failed", p.outdated_error)
			assert.is_nil(q.behind)
			assert.is_nil(q.checked_at)
			assert.is_true(sync.is_updatable(q))
			assert.equals("installed", q.status)
		end
		verify(plugins["a.nvim"], plugins["new.nvim"])
		check_all()
		assert.equals(3, fetches())

		plugins = new_session({ "u/a.nvim", "u/new.nvim" })
		verify(plugins["a.nvim"], plugins["new.nvim"])
		check_all()
		assert.equals(3, fetches())

		now = T0 + 1301
		fail_fetch(nil)
		check_all()
		assert.equals(5, fetches())
		assert.is_nil(plugins["a.nvim"].outdated_error)
		assert.equals(0, plugins["new.nvim"].behind)
	end)

	describe("the `c` key", function()
		local ui = require("pack.ui")

		local function settled()
			assert.is_true(vim.wait(10000, function()
				return not async.is_busy()
			end, 10))
			vim.wait(50) -- the check at dashboard open is scheduled
		end
		local function press_c()
			vim.api.nvim_feedkeys("c", "mx", false)
		end
		after_each(ui.close)

		it("says why nothing is checked inside the delay; opening the dashboard stays silent", function()
			make("a.nvim")
			new_session({ "u/a.nvim" })
			check_all()
			ui.open(require("pack").config)
			settled()
			ui.set_tab(2)
			assert.same({}, notes)

			press_c()
			assert.equals(1, fetches())
			assert.equals(1, #notes, vim.inspect(notes))
			assert.is_truthy(notes[1]:find("at most once every 5 minutes", 1, true), notes[1])

			now = T0 + 300
			press_c()
			settled()
			assert.equals(2, fetches())
			assert.equals(1, #notes, "no notice when something is checked")
		end)

		it("says so after a failed check as well", function()
			make("a.nvim")
			new_session({ "u/a.nvim" })
			fail_fetch("fatal: unable to access")
			ui.open(require("pack").config)
			settled()
			press_c()
			assert.equals(1, fetches())
			assert.equals(1, #notes, vim.inspect(notes))
			assert.is_truthy(notes[1]:find("or its check failed", 1, true), notes[1])
		end)

		it("says so while a check is running, and when no plugin can be outdated", function()
			make("a.nvim")
			new_session({ "u/a.nvim" })
			ui.open(require("pack").config)
			vim.wait(5000, async.is_busy)
			press_c()
			assert.same({ "pack: an update check is already running" }, notes)
			settled()

			notes = {}
			H.set_phase("a.nvim", "updating")
			press_c()
			H.clear_phase("a.nvim")
			assert.equals(1, #notes, vim.inspect(notes))
			assert.is_truthy(notes[1]:find("still being installed or updated", 1, true), notes[1])

			notes = {}
			local plain = root .. "/plain" -- a local plugin that is no git clone
			vim.fn.mkdir(plain, "p")
			new_session({ { "u/a.nvim", tag = "v1" }, { "plain", dir = plain } })
			press_c()
			assert.equals(1, #notes, vim.inspect(notes))
			assert.is_truthy(notes[1]:find("no installed plugin follows a branch", 1, true), notes[1])
		end)
	end)

	it("never fetches for pinned plugins, but does for a branch that also has a tag", function()
		for _, n in ipairs({ "tag.nvim", "commit.nvim", "version.nvim", "branch.nvim" }) do
			make(n)
		end
		local plugins = new_session({
			{ "u/tag.nvim", tag = "v1" },
			{ "u/commit.nvim", commit = "abc1234" },
			{ "u/version.nvim", version = "1.x" },
			{ "u/branch.nvim", branch = "main", tag = "v1" },
		})
		check_all()
		assert.equals(1, fetches())
		for _, p in pairs(plugins) do
			assert.equals(0, p.behind, p.name)
		end
		-- A pin is free to re-evaluate, so nothing about it outlives the session.
		assert.is_nil(new_session({ { "u/tag.nvim", tag = "v1" } })["tag.nvim"].behind)
	end)

	it("uses async.outdated_cooldown as the one setting", function()
		make("a.nvim")
		new_session({ "u/a.nvim" })
		local orig = async.outdated_cooldown
		check_all()
		now = T0 + 20
		async.outdated_cooldown = 10
		check_all()
		async.outdated_cooldown = orig
		assert.equals(2, fetches())
	end)

	describe("throttled upstream", function()
		local specs = {}
		for i = 1, 12 do
			specs[i] = ("u/p%02d.nvim"):format(i)
		end

		it("stops the batch, tells the user once and delays every plugin of it", function()
			for i = 1, 12 do
				make(("p%02d.nvim"):format(i))
			end
			new_session(specs)
			fail_fetch("error: RPC failed; HTTP 429\nfatal: The requested URL returned error: 429")
			check_all()
			local n = fetches()
			assert.is_true(n >= 1 and n <= async.max_concurrency, "fetched " .. n)
			local told = vim.tbl_filter(function(m)
				return m:find("rate%-limit") ~= nil
			end, notes)
			assert.equals(1, #told, vim.inspect(notes))
			for _, p in pairs(state.get_plugins()) do
				assert.is_nil(p.behind)
			end
			check_all()
			assert.equals(n, fetches())
			new_session(specs)
			fail_fetch(nil)
			check_all()
			assert.equals(n, fetches(), "the delay holds in the next session")
			now = T0 + 301
			check_all()
			assert.equals(n + 12, fetches())
		end)

		it("still settles pinned plugins, which need no fetch", function()
			for _, n in ipairs({ "a.nvim", "t1.nvim", "t2.nvim" }) do
				make(n)
			end
			local plugins = new_session({ "u/a.nvim", { "u/t1.nvim", tag = "v1" }, { "u/t2.nvim", tag = "v1" } })
			fail_fetch("fatal: The requested URL returned error: 429")
			local limit, targets = async.max_concurrency, async.outdated_targets
			async.max_concurrency = 1
			async.outdated_targets = function()
				return { plugins["a.nvim"], plugins["t1.nvim"], plugins["t2.nvim"] }
			end
			check_all()
			vim.wait(3000, function()
				return plugins["t2.nvim"].behind ~= nil or plugins["t2.nvim"].outdated_error ~= nil
			end, 10)
			async.max_concurrency, async.outdated_targets = limit, targets
			assert.equals(0, plugins["t1.nvim"].behind)
			assert.equals(0, plugins["t2.nvim"].behind)
			assert.is_nil(plugins["t2.nvim"].outdated_error)
		end)

		it("recognizes throttling text but not a repository named after it", function()
			local is = async.is_throttled
			assert.is_true(is("fatal: unable to access 'https://h/x/': The requested URL returned error: 429"))
			assert.is_true(is("remote: You have exceeded a secondary rate limit."))
			assert.is_true(is("remote: Too Many Requests"))
			assert.is_false(is("fatal: repository 'https://h/u/rate limit 429.nvim/' not found"))
			assert.is_false(is("From https://github.com/u/too-many-requests\nfatal: error: 403"))
			assert.is_false(is("fatal: Could not resolve host: github.com"))
			assert.is_false(is(" * [new branch]  throttle -> origin/throttle\nerror: some local refs could not be updated"))
			assert.is_false(is(nil))
		end)
	end)

	describe("damaged or shared store", function()
		local function write_store(text)
			vim.fn.mkdir(root .. "/state", "p")
			vim.fn.writefile({ text }, store_file)
		end

		it("treats unusable content as never checked and repairs it at the next write", function()
			local _, clone = make("a.nvim")
			local head = git(clone, "rev-parse", "HEAD")
			local function entry(over)
				local e = vim.tbl_extend("force", { head = head, behind = 2, checked_at = T0 }, over)
				return vim.json.encode({ version = 1, plugins = { ["a.nvim"] = e } })
			end
			local bad = {
				"",
				"{ not json",
				"[]",
				"null",
				'{"version":1,"plugins":[1,2]}',
				'{"version":1,"plugins":{"a.nvim":7}}',
				'{"version":99,"plugins":{"a.nvim":{"head":"' .. head .. '","behind":2,"checked_at":1}}}',
				entry({ checked_at = T0 + 5000 }),
				entry({ checked_at = "soon" }),
				entry({ behind = -1 }),
				entry({ behind = 1.5 }),
				entry({ behind = vim.NIL }),
				entry({ head = 12 }),
			}
			for i, text in ipairs(bad) do
				write_store(text)
				local checks = require("pack.state.checks")
				checks._reset_for_testing()
				checks._set_path_for_testing(store_file)
				state.init({ plugins = { "u/a.nvim" } })
				state.refresh_checks()
				local p = state.get_plugins()["a.nvim"]
				assert.is_nil(p.behind, text)
				check_all()
				assert.equals(i, fetches(), text)
				assert.equals(0, p.behind)
				assert.equals(0, new_session({ "u/a.nvim" })["a.nvim"].behind, text)
			end
		end)

		it("drops commit lines that could not be drawn", function()
			local _, clone = make("a.nvim")
			write_store(vim.json.encode({
				version = 1,
				plugins = {
					["a.nvim"] = {
						head = git(clone, "rev-parse", "HEAD"),
						behind = 2,
						checked_at = T0,
						revision_before = "x\ny",
						pending_commits = { "ok", "a\nb", 5 },
					},
				},
			}))
			local p = new_session({ "u/a.nvim" })["a.nvim"]
			assert.equals(2, p.behind)
			assert.same({ "ok" }, p.pending_commits)
			assert.is_nil(p.revision_before)
		end)

		it("keeps working when the store cannot be written, with one warning", function()
			make("a.nvim")
			make("b.nvim")
			vim.fn.mkdir(root .. "/state", "p")
			uv.fs_chmod(root .. "/state", 320)
			new_session({ "u/a.nvim" })
			check_all()
			local checks = require("pack.state.checks")
			assert.is_false(checks.flush())
			assert.equals(0, state.get_plugins()["a.nvim"].behind)
			now = T0 + 400
			check_all()
			checks.flush()
			local warned = vim.tbl_filter(function(m)
				return m:find("could not save", 1, true) ~= nil
			end, notes)
			assert.equals(1, #warned, vim.inspect(notes))
		end)

		it("keeps entries another session wrote and leaves no temp or lock file", function()
			make("a.nvim")
			new_session({ "u/a.nvim" })
			check_all()
			write_store(vim.json.encode({
				version = 1,
				plugins = { ["other.nvim"] = { head = ("a"):rep(40), behind = 3, checked_at = T0 } },
			}))
			assert.is_true(require("pack.state.checks").flush())
			local got = vim.json.decode(table.concat(vim.fn.readfile(store_file), "\n")).plugins
			assert.equals(3, got["other.nvim"].behind)
			assert.equals(0, got["a.nvim"].behind)
			assert.same({ "outdated.json" }, vim.fn.readdir(root .. "/state"))
		end)

		it("waits for another session's lock and breaks an abandoned one", function()
			make("a.nvim")
			new_session({ "u/a.nvim" })
			check_all()
			local checks = require("pack.state.checks")
			vim.fn.mkdir(root .. "/state", "p")
			vim.fn.writefile({}, store_file .. ".lock")
			uv.fs_utime(store_file .. ".lock", now, now)
			assert.is_false(checks.flush())
			assert.equals(0, vim.fn.filereadable(store_file))
			now = now + 60
			assert.is_true(vim.wait(3000, function()
				return vim.fn.filereadable(store_file) == 1
			end, 10))
			assert.equals(0, #notes, vim.inspect(notes))
		end)

		it("writes a burst of results once", function()
			local specs = {}
			for i = 1, 10 do
				local n = ("w%02d.nvim"):format(i)
				make(n)
				specs[i] = "u/" .. n
			end
			new_session(specs)
			local renames, orig = 0, uv.fs_rename
			uv.fs_rename = function(...)
				renames = renames + 1
				return orig(...)
			end
			for _, p in pairs(state.get_plugins()) do
				state.set_behind(p.name, 1)
				state.set_outdated_detail(p.name, { head = git(p.dir, "rev-parse", "HEAD") })
			end
			vim.wait(3000, function()
				return renames > 0
			end, 10)
			vim.wait(100)
			uv.fs_rename = orig
			assert.equals(1, renames)
		end)
	end)

	it("an update does not trust a badge another session has already resolved", function()
		local up, clone = make("a.nvim")
		commit(up, "two")
		local p = new_session({ "u/a.nvim" })["a.nvim"]
		check_all()
		assert.equals(1, p.behind)
		git(clone, "pull", "-q") -- what the other session's update did
		async.update_plugins({ "a.nvim" })
		vim.wait(100)
		assert.is_false(vim.iter(notes):any(function(m)
			return m:find("did not move HEAD", 1, true) ~= nil
		end), vim.inspect(notes))
	end)

	it(":Pack diff and :Pack sync see stored results without a check in this session", function()
		local up = make("a.nvim")
		make("b.nvim")
		commit(up, "two")
		new_session({ "u/a.nvim", "u/b.nvim" })
		check_all()
		require("pack.state.checks").flush()
		state.init({ plugins = { "u/a.nvim", "u/b.nvim" } })
		assert.is_nil(state.get_plugins()["a.nvim"].behind, "startup itself reads nothing")
		async.show_diff()
		local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
		vim.cmd("silent! close")
		assert.truthy(text:find("a.nvim  (1 behind)", 1, true), text)

		state.init({ plugins = { "u/a.nvim", "u/b.nvim" } })
		local plan
		sync.run({
			on_done = function(p)
				plan = p
			end,
		})
		assert.same({ "a.nvim" }, plan.update)
		assert.equals(2, fetches())
	end)

	it("resolves commits from repository files exactly as git does", function()
		local rev_of = require("pack.async.git").rev_of
		local up, clone = make("a.nvim")
		commit(up, "two")
		local function same(dir, ref)
			assert.equals(git(dir, "rev-parse", ref), rev_of(dir, ref), dir .. " " .. ref)
		end
		same(clone, "HEAD")
		same(clone, "refs/remotes/origin/HEAD")
		git(clone, "pack-refs", "--all")
		same(clone, "HEAD")
		git(clone, "fetch", "-q")
		same(clone, "refs/remotes/origin/HEAD")
		git(clone, "checkout", "-q", "--detach", "origin/main")
		same(clone, "HEAD")
		git(clone, "worktree", "add", "-q", "-b", "side", root .. "/wt", "HEAD~1")
		same(root .. "/wt", "HEAD")
		git(clone, "pack-refs", "--all")
		same(root .. "/wt", "HEAD")
		assert.is_nil(rev_of(clone, "refs/heads/none"))
		assert.is_nil(rev_of(root .. "/nowhere", "HEAD"))
		vim.fn.system({ "git", "init", "-q", root .. "/empty" })
		assert.is_nil(rev_of(root .. "/empty", "HEAD"))
	end)

	it("reads the store without running git", function()
		local up, clone = make("a.nvim")
		commit(up, "two")
		new_session({ "u/a.nvim" })
		check_all()
		git(clone, "pack-refs", "--all")
		local log = #vim.fn.readfile(root .. "/git.log")
		assert.equals(1, new_session({ "u/a.nvim" })["a.nvim"].behind, "HEAD resolves through packed-refs")
		assert.equals(log, #vim.fn.readfile(root .. "/git.log"))
	end)
end)
