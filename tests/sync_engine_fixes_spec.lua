local H = require("tests.helpers")
local S = require("pack.status").display
-- Regression tests for the sync/transition engine fixes (background git
-- install/update completion, busy-plugin rejection, request-bound recovery
-- timers, auto_open-once, dash-leading versions, lockfile write failures).
local state = require("pack.state")
local async = require("pack.async")
local pack = require("pack")
local helpers = require("tests.helpers")

local function git(dir, ...)
	local out = vim.fn.system(vim.list_extend({ "git", "-C", dir }, { ... }))
	assert(vim.v.shell_error == 0, "git failed: " .. table.concat({ ... }, " ") .. "\n" .. out)
	return vim.trim(out)
end

local function make_upstream()
	local dir = vim.fn.tempname() .. "-upstream"
	vim.fn.mkdir(dir, "p")
	vim.fn.system({ "git", "init", "-q", "-b", "main", dir })
	git(dir, "config", "user.email", "t@t")
	git(dir, "config", "user.name", "t")
	vim.fn.writefile({ "1" }, dir .. "/f")
	git(dir, "add", "-A")
	git(dir, "commit", "-qm", "one")
	return dir
end

local function add_commit(dir, content)
	vim.fn.writefile({ content }, dir .. "/f")
	git(dir, "commit", "-qam", content)
	return git(dir, "rev-parse", "HEAD")
end

-- Minimal vim.system stand-in: records argv/cwd, optional per-command hook,
-- completes with `code`.
local function fake_system(commands, code, on_cmd)
	return function(cmd, opts, on_exit)
		table.insert(commands, { cmd = vim.deepcopy(cmd), cwd = opts and opts.cwd or nil })
		if on_cmd then
			on_cmd(cmd, opts)
		end
		vim.schedule(function()
			on_exit({ code = code })
		end)
		return {}
	end
end

local function capture_notify()
	local msgs = {}
	local orig = vim.notify
	vim.notify = function(msg, level)
		table.insert(msgs, { msg = tostring(msg), level = level })
	end
	return msgs, function()
		vim.notify = orig
	end
end

describe("engine fixes", function()
	local orig_system, orig_recover, orig_update, orig_lock_path, lock_path
	local lockfile = require("pack.lockfile")

	before_each(function()
		helpers.reset()
		orig_system = vim.system
		orig_recover = async.update_recover_ms
		orig_update = pack.native_pack.update
		orig_lock_path = lockfile.path
		lock_path = vim.fn.tempname() .. "-nvim-pack-lock.json"
		lockfile.path = function()
			return lock_path
		end
		if pack.config.ui then
			pack.config.ui.auto_open = false
		end
	end)

	after_each(function()
		vim.system = orig_system
		async.update_recover_ms = orig_recover
		pack.native_pack.update = orig_update
		lockfile.path = orig_lock_path
		pack.config.use_git = false
	end)

	describe("AC1 background-git update completes itself", function()
		it("restores status, clears behind, runs build, writes lockfile rev without PackChanged", function()
			pack.config.use_git = true
			async.update_recover_ms = 60000 -- recovery must NOT be what rescues it
			local upstream = make_upstream()
			local dir = vim.fn.tempname() .. "-bgdone"
			vim.fn.system({ "git", "clone", "-q", upstream, dir })
			local new_head = add_commit(upstream, "two")

			local built = 0
			state.init({
				plugins = {
					{
						upstream,
						name = "bgdone.nvim",
						branch = "main",
						build = function()
							built = built + 1
						end,
					},
				},
			})
			local p = state.get_plugins()["bgdone.nvim"]
			p.status = "loaded"
			p.dir = dir
			state.set_behind("bgdone.nvim", 1)
			state.set_outdated_detail("bgdone.nvim", { pending_commits = { "abc │ two" } })

			-- Native sees HEAD already at target: no PackChanged, no work.
			pack.native_pack.update = function() end

			async.update_plugins({ "bgdone.nvim" })
			local ok = vim.wait(5000, function()
				return p.status == "loaded" and built == 1
			end, 20)

			assert.is_true(ok, "update must complete without waiting for PackChanged (status=" .. tostring(S(p)) .. ")")
			assert.equals(new_head, git(dir, "rev-parse", "HEAD"))
			assert.equals(0, p.behind)
			assert.is_nil(p.pending_commits)
			assert.is_nil(require("pack.job").phase("bgdone.nvim"), "the update job released the plugin")
			assert.equals(1, built, "build hook runs exactly once")
			vim.wait(1000, function()
				local l = lockfile.read()
				return l and l.plugins["bgdone.nvim"] ~= nil
			end)
			local lock = lockfile.read()
			assert.is_not_nil(lock)
			assert.equals(new_head, lock.plugins["bgdone.nvim"].rev)
		end)

		it("does not run the build hook twice if PackChanged(update) also fires", function()
			pack.config.use_git = true
			async.update_recover_ms = 60000
			async.setup_build_hooks()
			local upstream = make_upstream()
			local dir = vim.fn.tempname() .. "-bgtwice"
			vim.fn.system({ "git", "clone", "-q", upstream, dir })
			add_commit(upstream, "two")

			local built = 0
			state.init({
				plugins = {
					{
						upstream,
						name = "bgtwice.nvim",
						branch = "main",
						build = function()
							built = built + 1
						end,
					},
				},
			})
			local p = state.get_plugins()["bgtwice.nvim"]
			H.clear_phase(p.name)
			p.status = "installed"
			p.dir = dir
			state.set_behind("bgtwice.nvim", 1)

			pack.native_pack.update = function(names)
				for _, n in ipairs(names) do
					vim.api.nvim_exec_autocmds("PackChanged", {
						data = { kind = "update", spec = { name = n, src = upstream }, path = dir },
					})
				end
			end

			async.update_plugins({ "bgtwice.nvim" })
			vim.wait(3000, function()
				return p.status == "installed" and built >= 1
			end, 20)
			vim.wait(200)
			assert.equals("installed", p.status)
			assert.equals(1, built)
		end)

		it("keeps the behind badge when the background merge fails", function()
			pack.config.use_git = true
			local dir = vim.fn.tempname() .. "-bgfailkeep"
			vim.fn.mkdir(dir .. "/.git", "p")
			state.init({ plugins = { { "user/bgfailkeep.nvim", branch = "main" } } })
			local p = state.get_plugins()["bgfailkeep.nvim"]
			H.clear_phase(p.name)
			p.status = "installed"
			p.dir = dir
			state.set_behind("bgfailkeep.nvim", 3)
			vim.system = fake_system({}, 1)
			local _, restore = capture_notify()
			async.update_plugins({ "bgfailkeep.nvim" })
			vim.wait(2000, function()
				return S(p) ~= "updating"
			end)
			restore()
			assert.equals("installed", p.status)
			assert.equals(3, p.behind)
		end)
	end)

	describe("AC2 background-git install", function()
		it("initializes submodules and runs the build hook before marking done", function()
			pack.config.use_git = true
			local built_with_submodules = nil
			local saw_submodule = false
			state.init({
				plugins = {
					{
						"user/bgsub.nvim",
						branch = "main",
						build = function()
							built_with_submodules = saw_submodule
						end,
					},
				},
			})
			local ns = state.to_native_spec(state.get_plugins()["bgsub.nvim"])
			local commands = {}
			vim.system = fake_system(commands, 0, function(cmd)
				if cmd[2] == "clone" then
					local d = cmd[#cmd]
					vim.fn.mkdir(d, "p")
					vim.fn.writefile({ "[submodule]" }, d .. "/.gitmodules")
				elseif cmd[2] == "submodule" then
					saw_submodule = true
				end
			end)

			local done_status
			local orig_load = require("pack.loader").load_fn
			require("pack.loader").load_fn = function(opts)
				done_status = built_with_submodules
				return orig_load(opts)
			end
			pack._install_and_load({ ns }, false)
			vim.wait(3000, function()
				local s = S(state.get_plugins()["bgsub.nvim"])
				return s ~= "installing" and s ~= "queued" and s ~= "building"
			end)
			require("pack.loader").load_fn = orig_load

			local want_dir = vim.fs.joinpath(state.native_opt_dir(), "bgsub.nvim")
			local sub
			for _, c in ipairs(commands) do
				if c.cmd[2] == "submodule" then
					sub = c
				end
			end
			assert.is_not_nil(sub, "submodule update must run when .gitmodules exists")
			assert.same({ "git", "submodule", "update", "--init", "--recursive" }, sub.cmd)
			assert.equals(want_dir, sub.cwd)
			assert.is_true(built_with_submodules, "build hook runs after submodules")
			assert.is_true(done_status, "build completes before the install is finalized/loaded")
		end)

		it("skips submodule update when there is no .gitmodules", function()
			pack.config.use_git = true
			state.init({ plugins = { { "user/bgnosub.nvim", branch = "main" } } })
			local ns = state.to_native_spec(state.get_plugins()["bgnosub.nvim"])
			local commands = {}
			vim.system = fake_system(commands, 0)
			pack._install_and_load({ ns }, false)
			vim.wait(3000, function()
				local s = S(state.get_plugins()["bgnosub.nvim"])
				return s ~= "installing" and s ~= "queued"
			end)
			for _, c in ipairs(commands) do
				assert.are_not.equal("submodule", c.cmd[2])
			end
		end)
	end)

	describe("AC3 busy plugins", function()
		for _, busy in ipairs({ "queued_update", "updating", "installing", "queued", "building" }) do
			it("update_plugins rejects a plugin already '" .. busy .. "' with a notice", function()
				state.init({ plugins = { { "user/busy.nvim" } } })
				local p = state.get_plugins()["busy.nvim"]
				p.status = "loaded"
				H.set_phase("busy.nvim", busy)
				local called = false
				pack.native_pack.update = function()
					called = true
				end
				local msgs, restore = capture_notify()
				async.update_plugins({ "busy.nvim" })
				restore()
				assert.is_false(called)
				assert.equals(busy, S(p))
				assert.equals("loaded", p.status, "base status must not be overwritten")
				local noticed = false
				for _, m in ipairs(msgs) do
					if m.msg:find("busy.nvim", 1, true) then
						noticed = true
					end
				end
				assert.is_true(noticed, "a skipped busy plugin must be reported")
			end)
		end

		it("every entry point reports a busy plugin with the same notice (R1-4)", function()
			state.init({ plugins = { { "user/busy.nvim", build = function() end } } })
			local p = state.get_plugins()["busy.nvim"]
			p.status = "loaded"
			p.behind = 1
			H.set_phase("busy.nvim", "updating")
			pack.native_pack.update = function()
				error("native update must not run for a busy plugin")
			end
			require("pack.commands").setup_user_command(pack)
			local expected = require("pack.status").BUSY_NOTICE .. "busy.nvim"
			local entry_points = {
				["async.update_plugins"] = function()
					async.update_plugins({ "busy.nvim" })
				end,
				["async.run_build_hook"] = function()
					async.run_build_hook(p)
				end,
				["bg_git.install"] = function()
					require("pack.async.bg_git").install({ name = "busy.nvim", src = "x" })
				end,
				[":Pack update"] = function()
					vim.cmd("Pack update busy.nvim")
				end,
				[":Pack build"] = function()
					vim.cmd("Pack build busy.nvim")
				end,
				["sync.run"] = function()
					require("pack.sync").run()
				end,
			}
			for label, fn in pairs(entry_points) do
				local msgs, restore = capture_notify()
				local ok, err = pcall(fn)
				restore()
				assert(ok, label .. ": " .. tostring(err))
				local found = false
				for _, m in ipairs(msgs) do
					if m.msg:find("busy.nvim", 1, true) then
						assert.equals(expected, m.msg, label)
						found = true
					end
				end
				assert.is_true(found, label .. " must report the busy plugin")
				assert.equals("updating", S(p), label .. " must leave the owning job alone")
			end
		end)

		it("check_outdated does not fetch a plugin that is mid-update", function()
			local dir = vim.fn.tempname() .. "-midupd"
			vim.fn.mkdir(dir .. "/.git", "p")
			state.init({ plugins = { { "user/midupd.nvim" } } })
			local p = state.get_plugins()["midupd.nvim"]
			p.dir = dir
			-- base status is probe-able; only the in-flight job may stop the fetch
			p.status = "installed"
			for _, s in ipairs({ "updating", "queued_update" }) do
				H.set_phase("midupd.nvim", s)
				local commands = {}
				vim.system = fake_system(commands, 0)
				local done = false
				async.check_outdated(p, function()
					done = true
				end)
				vim.wait(200, function()
					return done
				end)
				assert.is_true(done)
				assert.equals(0, #commands, "no git fetch for a plugin in " .. s)
			end
		end)
	end)

	describe("AC8 request-bound recovery timers", function()
		it("a stale timer from an earlier request cannot finish a newer update", function()
			state.init({ plugins = { { "user/stale.nvim" } } })
			local p = state.get_plugins()["stale.nvim"]
			H.clear_phase(p.name)
			p.status = "installed"
			-- Request 2's native call is a slow real update: it pumps the event
			-- loop (as vim.pack's own wait does) for longer than request 1's
			-- timeout, so request 1's timer would fire in the middle of it.
			local calls, during = 0, nil
			pack.native_pack.update = function()
				calls = calls + 1
				if calls == 2 then
					vim.wait(250)
					during = S(p)
				end
			end

			async.setup_build_hooks()
			async.update_recover_ms = 100
			async.update_plugins({ "stale.nvim" })
			-- Request 1 completes as soon as native returns, well before its timer.
			assert.equals("installed", S(p))

			async.update_recover_ms = 60000
			async.update_plugins({ "stale.nvim" })
			assert.equals(2, calls)
			assert.equals("updating", during, "request 1's timer must not touch request 2's update")
			H.clear_phase(p.name)
			p.status = "installed"
		end)

		it("schedules one fallback timer per request, not one per pending plugin", function()
			state.init({ plugins = { { "user/t1.nvim" }, { "user/t2.nvim" }, { "user/t3.nvim" } } })
			local names = { "t1.nvim", "t2.nvim", "t3.nvim" }
			for _, n in ipairs(names) do
				state.get_plugins()[n].status = "installed"
				state.set_behind(n, 2)
			end
			-- A slow native call (pumps the loop past two timer windows) so the
			-- safety-net timer and its single grace re-arm both fire mid-call.
			pack.native_pack.update = function()
				vim.wait(200)
			end
			async.update_recover_ms = 37
			local timers = 0
			local orig_defer = vim.defer_fn
			vim.defer_fn = function(fn, ms)
				if ms == 37 then
					timers = timers + 1
				end
				return orig_defer(fn, ms)
			end
			async.update_plugins(names)
			vim.wait(1000, function()
				for _, n in ipairs(names) do
					if S(state.get_plugins()[n]) == "updating" then
						return false
					end
				end
				return true
			end)
			vim.defer_fn = orig_defer
			assert.equals(2, timers, "initial timer + a single grace-window retry")
			for _, n in ipairs(names) do
				assert.equals("installed", state.get_plugins()[n].status)
			end
		end)
	end)

	describe("R1-3 native update finishes when the native call returns", function()
		it("a no-op member is finished right away with changed=false, not by the timer", function()
			async.setup_build_hooks()
			local built = 0
			state.init({
				plugins = {
					{
						"user/nnoop.nvim",
						build = function()
							built = built + 1
						end,
					},
				},
			})
			local p = state.get_plugins()["nnoop.nvim"]
			H.clear_phase(p.name)
			p.status = "installed"
			state.set_behind("nnoop.nvim", 1)
			local during
			pack.native_pack.update = function()
				during = S(p)
			end
			async.update_recover_ms = 60000
			async.update_plugins({ "nnoop.nvim" })
			assert.equals("updating", during)
			assert.equals("installed", S(p), "settled on return, not after update_recover_ms")
			assert.is_nil(require("pack.job").phase("nnoop.nvim"))
			assert.equals(0, p.behind)
			vim.wait(100)
			assert.equals(0, built, "no build hook for a no-op update")
		end)

		it("PackChanged during the call finishes the member with changed=true exactly once", function()
			async.setup_build_hooks()
			local built = 0
			state.init({
				plugins = {
					{
						"user/nchg.nvim",
						build = function()
							built = built + 1
						end,
					},
					{ "user/nsame.nvim" },
				},
			})
			local p = state.get_plugins()["nchg.nvim"]
			local q = state.get_plugins()["nsame.nvim"]
			for _, r in ipairs({ p, q }) do
				H.clear_phase(r.name)
				r.status = "installed"
				state.set_behind(r.name, 2)
			end
			pack.native_pack.update = function(names)
				for _, n in ipairs(names) do
					if n == "nchg.nvim" then
						vim.api.nvim_exec_autocmds("PackChanged", {
							data = { kind = "update", spec = { name = n }, path = p.dir },
						})
					end
				end
			end
			async.update_recover_ms = 60000
			async.update_plugins({ "nchg.nvim", "nsame.nvim" })
			vim.wait(2000, function()
				return not require("pack.job").is_busy()
			end, 10)
			vim.wait(100)
			assert.equals(1, built, "build hook runs once for the changed member")
			assert.equals("installed", S(p))
			assert.equals("installed", S(q))
			assert.equals(0, p.behind)
			assert.equals(0, q.behind)
		end)
	end)

	describe("R1-1 no-op background-git update", function()
		it("finishes changed=false: no build, no submodule update, no lockfile write", function()
			pack.config.use_git = true
			async.update_recover_ms = 60000
			local upstream = make_upstream()
			local dir = vim.fn.tempname() .. "-bgnoop"
			vim.fn.system({ "git", "clone", "-q", upstream, dir })
			-- Would trigger a submodule update if the update counted as a change.
			vim.fn.writefile({ "[submodule]" }, dir .. "/.gitmodules")
			local head = git(dir, "rev-parse", "HEAD")

			local built = 0
			state.init({
				plugins = {
					{
						upstream,
						name = "bgnoop.nvim",
						branch = "main",
						build = function()
							built = built + 1
						end,
					},
				},
			})
			local p = state.get_plugins()["bgnoop.nvim"]
			p.status = "loaded"
			p.dir = dir
			state.set_behind("bgnoop.nvim", 1) -- stale badge: upstream has nothing new

			local cmds, native_calls, phases = {}, 0, {}
			vim.system = function(cmd, ...)
				table.insert(cmds, vim.deepcopy(cmd))
				return orig_system(cmd, ...)
			end
			pack.native_pack.update = function()
				native_calls = native_calls + 1
			end

			async.update_plugins({ "bgnoop.nvim" })
			local ok = vim.wait(5000, function()
				phases[tostring(require("pack.job").phase("bgnoop.nvim"))] = true
				return require("pack.job").phase("bgnoop.nvim") == nil
			end, 5)
			vim.system = orig_system

			assert.is_true(ok, "the no-op update settles promptly (status=" .. tostring(S(p)) .. ")")
			assert.equals(head, git(dir, "rev-parse", "HEAD"))
			assert.equals("loaded", p.status)
			assert.equals(0, p.behind)
			assert.equals(0, built, "no build hook when HEAD did not move")
			assert.is_nil(phases["building"])
			for _, c in ipairs(cmds) do
				assert.are_not.equal("submodule", c[2], "no submodule update when HEAD did not move")
			end
			assert.equals(0, native_calls, "nothing moved, so no native reconcile pass")
			vim.wait(100)
			local lock = lockfile.read()
			assert.is_true(lock == nil or lock.plugins["bgnoop.nvim"] == nil, "no lockfile rewrite")
		end)
	end)

	describe("R1-2 background lockfile entries survive later native passes", function()
		-- Native vim.pack reads the lockfile once per session and rewrites the
		-- whole file from that cache; this stub does the same with a snapshot.
		local function native_writes(snapshot)
			return function()
				vim.fn.writefile({ vim.json.encode(snapshot) }, lock_path)
			end
		end

		local function lock_rev(name)
			local l = lockfile.read()
			local e = l and l.plugins[name]
			return e and e.rev or nil
		end

		local function setup_alpha()
			local up = make_upstream()
			local dir = vim.fs.joinpath(state.native_opt_dir(), "alpha")
			vim.fn.system({ "git", "clone", "-q", up, dir })
			assert(lockfile.update_entry("alpha", up, dir))
			return up, dir
		end

		it("re-adds a plugin bg-cloned after native primed its cache", function()
			pack.config.use_git = true
			local up_alpha, alpha_dir = setup_alpha()
			local cache = lockfile.read() -- native primes its cache (vim.pack.get) here
			local up_bad = make_upstream()
			state.init({ plugins = { { up_alpha, name = "alpha" }, { up_bad, name = "bad" } } })
			local alpha = state.get_plugins()["alpha"]
			alpha.status = "installed"
			alpha.dir = alpha_dir

			local result
			async.install_via_git({ name = "bad", src = up_bad }, function(ok)
				result = ok
			end)
			vim.wait(5000, function()
				return result ~= nil and lock_rev("bad") ~= nil
			end)
			assert.is_true(result)
			local bad_head = git(vim.fs.joinpath(state.native_opt_dir(), "bad"), "rev-parse", "HEAD")
			assert.equals(bad_head, lock_rev("bad"))

			-- A later native update pass (alpha) in the same session.
			pack.config.use_git = false
			pack.native_pack.update = native_writes(cache)
			async.update_plugins({ "alpha" })
			vim.wait(2000, function()
				return lock_rev("bad") ~= nil and not require("pack.job").is_busy()
			end)
			assert.equals(bad_head, lock_rev("bad"), "bg-cloned entry must survive the native rewrite")
			assert.is_not_nil(lock_rev("alpha"))
		end)

		it("restores the new rev of a bg-updated plugin that native's cache holds stale", function()
			pack.config.use_git = true
			async.update_recover_ms = 60000
			local up_alpha, alpha_dir = setup_alpha()
			local up_beta = make_upstream()
			local beta_dir = vim.fs.joinpath(state.native_opt_dir(), "beta")
			vim.fn.system({ "git", "clone", "-q", up_beta, beta_dir })
			assert(lockfile.update_entry("beta", up_beta, beta_dir))
			local cache = lockfile.read() -- native's cache: alpha at its OLD rev
			local new_head = add_commit(up_alpha, "two")
			state.init({
				plugins = { { up_alpha, name = "alpha", branch = "main" }, { up_beta, name = "beta", branch = "main" } },
			})
			for name, d in pairs({ alpha = alpha_dir, beta = beta_dir }) do
				local r = state.get_plugins()[name]
				r.status = "installed"
				r.dir = d
			end
			state.set_behind("alpha", 1)
			pack.native_pack.update = native_writes(cache)

			async.update_plugins({ "alpha" }) -- bg fast-forward, then the native pass
			vim.wait(5000, function()
				return not require("pack.job").is_busy() and lock_rev("alpha") == new_head
			end)
			assert.equals(new_head, lock_rev("alpha"))

			-- A later native pass for another plugin rewrites the stale cache.
			pack.config.use_git = false
			async.update_plugins({ "beta" })
			vim.wait(2000, function()
				return not require("pack.job").is_busy() and lock_rev("alpha") == new_head
			end)
			assert.equals(new_head, lock_rev("alpha"), "bg-updated rev must survive the native rewrite")
		end)

		it("forgets an entry whose plugin directory was removed", function()
			pack.config.use_git = true
			local up_alpha, alpha_dir = setup_alpha()
			local cache = lockfile.read()
			local up_bad = make_upstream()
			state.init({ plugins = { { up_alpha, name = "alpha" }, { up_bad, name = "bad" } } })
			local alpha = state.get_plugins()["alpha"]
			alpha.status = "installed"
			alpha.dir = alpha_dir
			local result
			async.install_via_git({ name = "bad", src = up_bad }, function(ok)
				result = ok
			end)
			vim.wait(5000, function()
				return result ~= nil and lock_rev("bad") ~= nil
			end)
			vim.fn.delete(vim.fs.joinpath(state.native_opt_dir(), "bad"), "rf")

			pack.config.use_git = false
			pack.native_pack.update = native_writes(cache)
			async.update_plugins({ "alpha" })
			vim.wait(300)
			assert.is_nil(lock_rev("bad"), "a removed plugin is not written back")
		end)
	end)

	describe("R2-1 plugins bg-cloned this session skip the native pass", function()
		local orig_get
		before_each(function()
			orig_get = pack.native_pack.get
		end)
		after_each(function()
			pack.native_pack.get = orig_get
		end)

		-- bgnew: bg-cloned this session (unknown to native), upstream moved.
		-- pinned: version-pinned sibling behind by one, updated by native.
		local function setup()
			pack.config.use_git = true
			async.update_recover_ms = 60000
			async.setup_build_hooks()
			local up_new = make_upstream()
			local new_dir = vim.fs.joinpath(state.native_opt_dir(), "bgnew")
			vim.fn.system({ "git", "clone", "-q", up_new, new_dir })
			local new_head = add_commit(up_new, "two")
			local up_pin = make_upstream()
			local pin_dir = vim.fs.joinpath(state.native_opt_dir(), "pinned")
			vim.fn.system({ "git", "clone", "-q", up_pin, pin_dir })
			local pin_head = add_commit(up_pin, "two")
			state.init({
				plugins = {
					{ up_new, name = "bgnew", branch = "main" },
					{ up_pin, name = "pinned", version = "main" },
				},
			})
			for name, d in pairs({ bgnew = new_dir, pinned = pin_dir }) do
				local r = state.get_plugins()[name]
				H.clear_phase(name)
				r.status = "loaded"
				r.dir = d
				state.set_behind(name, 1)
			end
			local calls = {}
			-- Real vim.pack.update: unknown name -> throws for the whole batch.
			pack.native_pack.update = function(names)
				table.insert(calls, vim.deepcopy(names))
				for _, n in ipairs(names) do
					if n == "bgnew" then
						error("Plugin `bgnew` is not installed")
					end
				end
				for _, n in ipairs(names) do
					if n == "pinned" then
						git(pin_dir, "fetch", "-q", "origin")
						git(pin_dir, "merge", "-q", "--ff-only", "origin/main")
						vim.api.nvim_exec_autocmds("PackChanged", {
							data = { kind = "update", spec = { name = n }, path = pin_dir },
						})
					end
				end
			end
			return { new_dir = new_dir, new_head = new_head, pin_dir = pin_dir, pin_head = pin_head, calls = calls }
		end

		local function assert_outcome(t, msgs)
			local ok = vim.wait(5000, function()
				return not require("pack.job").is_busy()
			end, 10)
			vim.wait(200)
			assert.is_true(ok, "update settles")
			for _, m in ipairs(msgs) do
				assert.are_not.equal(vim.log.levels.ERROR, m.level, "unexpected ERROR: " .. m.msg)
			end
			local plugins = state.get_plugins()
			assert.equals(t.new_head, git(t.new_dir, "rev-parse", "HEAD"))
			assert.equals("loaded", plugins.bgnew.status)
			assert.equals(0, plugins.bgnew.behind)
			local lock = lockfile.read()
			assert.equals(
				t.new_head,
				lock and lock.plugins.bgnew and lock.plugins.bgnew.rev,
				"bg lockfile entry written"
			)
			assert.equals(t.pin_head, git(t.pin_dir, "rev-parse", "HEAD"), "pinned sibling updated by native")
			assert.equals("loaded", plugins.pinned.status)
			assert.equals(0, plugins.pinned.behind)
		end

		it("excludes names native does not know (get probe) from the native batch", function()
			local t = setup()
			pack.native_pack.get = function(names)
				for _, n in ipairs(names) do
					if n == "bgnew" then
						error("Plugin `bgnew` is not installed")
					end
				end
				return {}
			end
			local msgs, restore = capture_notify()
			async.update_plugins({ "bgnew", "pinned" })
			local ok, err = pcall(assert_outcome, t, msgs)
			restore()
			assert(ok, err)
			for _, c in ipairs(t.calls) do
				assert.is_false(vim.tbl_contains(c, "bgnew"), "bgnew never reaches vim.pack.update")
			end
		end)

		it("retries the batch without a name native rejects as not installed", function()
			local t = setup()
			pack.native_pack.get = nil -- no probe available: rely on the retry
			local msgs, restore = capture_notify()
			async.update_plugins({ "bgnew", "pinned" })
			local ok, err = pcall(assert_outcome, t, msgs)
			restore()
			assert(ok, err)
			assert.same({ "pinned" }, t.calls[#t.calls])
		end)
		it("a pinned plugin native does not know yet keeps its badge with a warning", function()
			local t = setup()
			pack.native_pack.get = function(names)
				for _, n in ipairs(names) do
					if n == "pinned" then
						error("Plugin `pinned` is not installed")
					end
				end
				return {}
			end
			local head = git(t.pin_dir, "rev-parse", "HEAD")
			local msgs, restore = capture_notify()
			async.update_plugins({ "pinned" })
			restore()
			local p = state.get_plugins().pinned
			assert.is_nil(require("pack.job").phase("pinned"))
			assert.equals("loaded", p.status)
			assert.equals(1, p.behind, "badge kept until native can update it")
			assert.equals(head, git(t.pin_dir, "rev-parse", "HEAD"))
			assert.equals(0, #t.calls, "never handed to vim.pack.update")
			local warned = false
			for _, m in ipairs(msgs) do
				assert.are_not.equal(vim.log.levels.ERROR, m.level, "unexpected ERROR: " .. m.msg)
				warned = warned or (m.level == vim.log.levels.WARN and m.msg:find("pinned", 1, true) ~= nil)
			end
			assert.is_true(warned)
		end)

		-- R3-1: the "update after a restart" WARN only fits a background clone
		-- native has not seen yet; other causes must say what actually happened.
		for _, use_git in ipairs({ false, true }) do
			it(
				"a local `dir` plugin is skipped up front with an accurate notice (use_git=" .. tostring(use_git) .. ")",
				function()
					pack.config.use_git = use_git
					local d = vim.fn.tempname() .. "-localplug"
					vim.fn.mkdir(d, "p")
					state.init({ plugins = { { "me/localplug", dir = d } } })
					local p = state.get_plugins().localplug
					assert.is_true(p.is_local)
					p.status = "loaded"
					p.behind = 1
					local calls = 0
					pack.native_pack.update = function()
						calls = calls + 1
						error("Plugin `localplug` is not installed")
					end
					pack.native_pack.get = function()
						error("Plugin `localplug` is not installed")
					end
					local msgs, restore = capture_notify()
					local id = async.update_plugins({ "localplug" })
					restore()
					assert.is_nil(id, "no job for a local plugin")
					assert.is_nil(require("pack.job").phase("localplug"))
					assert.equals(0, calls, "never handed to vim.pack.update")
					assert.equals("loaded", p.status)
					local noticed = false
					for _, m in ipairs(msgs) do
						assert.is_nil(m.msg:find("restart", 1, true), "misleading restart hint: " .. m.msg)
						assert.are_not.equal(vim.log.levels.ERROR, m.level, "unexpected ERROR: " .. m.msg)
						if m.msg:find("localplug", 1, true) and m.msg:find("local", 1, true) then
							noticed = true
						end
					end
					assert.is_true(noticed, "the skip must be reported as a local plugin")
				end
			)
		end

		it("a vim.pack.get failure is reported as an error, not a restart hint", function()
			local t = setup()
			pack.native_pack.get = function(names)
				for _, n in ipairs(names) do
					if n == "pinned" then
						error("corrupt lockfile: unexpected token", 0) -- no position: the path may contain "restart"
					end
				end
				return {}
			end
			local msgs, restore = capture_notify()
			async.update_plugins({ "pinned" })
			restore()
			local p = state.get_plugins().pinned
			assert.is_nil(require("pack.job").phase("pinned"))
			assert.equals(1, p.behind, "a failed update keeps its badge")
			assert.equals(0, #t.calls, "never handed to vim.pack.update")
			local errored = false
			for _, m in ipairs(msgs) do
				assert.is_nil(m.msg:find("restart", 1, true), "misleading restart hint: " .. m.msg)
				if m.level == vim.log.levels.ERROR and m.msg:find("pinned", 1, true) then
					errored = m.msg:find("corrupt lockfile", 1, true) ~= nil
				end
			end
			assert.is_true(errored, "the get error must be reported for pinned")
		end)
	end)

	describe("R2-2 failed native update keeps the behind badge", function()
		it("pending commits + no PackChanged + HEAD unmoved -> ok=false, badge kept, warned", function()
			async.setup_build_hooks()
			local upstream = make_upstream()
			local dir = vim.fn.tempname() .. "-nfail"
			vim.fn.system({ "git", "clone", "-q", upstream, dir })
			local head = git(dir, "rev-parse", "HEAD")
			state.init({ plugins = { { upstream, name = "nfail.nvim" }, { "user/nfine.nvim" } } })
			local p = state.get_plugins()["nfail.nvim"]
			local q = state.get_plugins()["nfine.nvim"]
			for _, r in ipairs({ p, q }) do
				H.clear_phase(r.name)
				r.status = "installed"
			end
			p.dir = dir
			state.set_behind("nfail.nvim", 2)
			local commits = { "abc1234 two", "def5678 three" }
			state.set_outdated_detail("nfail.nvim", { pending_commits = commits })
			local during
			-- Native logs the per-plugin fetch failure and returns normally.
			pack.native_pack.update = function()
				during = S(p)
			end
			async.update_recover_ms = 60000
			local msgs, restore = capture_notify()
			async.update_plugins({ "nfail.nvim", "nfine.nvim" })
			restore()
			assert.equals("updating", during)
			assert.equals("installed", S(p), "status restored on return, not after update_recover_ms")
			assert.is_nil(require("pack.job").phase("nfail.nvim"))
			assert.equals(head, git(dir, "rev-parse", "HEAD"))
			assert.equals(2, p.behind, "behind badge kept")
			assert.same(commits, p.pending_commits)
			assert.equals("installed", S(q))
			assert.equals(0, q.behind, "no pending commits: settles ok (R1-3)")
			local warned = false
			for _, m in ipairs(msgs) do
				if
					m.level == vim.log.levels.WARN
					and m.msg:find("nfail.nvim", 1, true)
					and m.msg:find("nvim-pack.log", 1, true)
				then
					warned = true
				end
				assert.are_not.equal(vim.log.levels.ERROR, m.level, "unexpected ERROR: " .. m.msg)
			end
			assert.is_true(warned, "WARN points at nvim-pack.log")
		end)
	end)

	describe("AC4 auto_open once per install batch", function()
		it("opens the dashboard only after the first completion, not on every one", function()
			pack.config.ui = pack.config.ui or {}
			pack.config.ui.auto_open = true
			local opens = 0
			local fake_ui = {
				open = function()
					opens = opens + 1
				end,
				update = function() end,
				ensure_spinner = function() end,
				close = function() end,
			}
			local orig_ui = package.loaded["pack.ui"]
			package.loaded["pack.ui"] = fake_ui
			state.init({ plugins = { { "user/ao1.nvim" }, { "user/ao2.nvim" }, { "user/ao3.nvim" } } })
			local specs = {}
			for _, n in ipairs({ "ao1.nvim", "ao2.nvim", "ao3.nvim" }) do
				table.insert(specs, state.to_native_spec(state.get_plugins()[n]))
			end
			pack._install_and_load(specs, false)
			vim.wait(2000, function()
				for _, n in ipairs({ "ao1.nvim", "ao2.nvim", "ao3.nvim" }) do
					local s = S(state.get_plugins()[n])
					if s == "queued" or s == "installing" then
						return false
					end
				end
				return true
			end)
			package.loaded["pack.ui"] = orig_ui
			pack.config.ui.auto_open = false
			assert.equals(1, opens)
		end)
	end)

	describe("AC11 dash-leading versions", function()
		it("warns the user and separates options from src/dest with --", function()
			pack.config.use_git = true
			state.init({ plugins = { { "user/dashy2.nvim" } } })
			local p = state.get_plugins()["dashy2.nvim"]
			local ns = { src = p.url, name = p.name, version = "-oProxyCommand=evil", data = {} }
			local commands = {}
			vim.system = fake_system(commands, 0)
			local msgs, restore = capture_notify()
			pack._install_and_load({ ns }, false)
			vim.wait(3000, function()
				local s = S(state.get_plugins()["dashy2.nvim"])
				return s ~= "installing" and s ~= "queued"
			end)
			restore()
			local warned = false
			for _, m in ipairs(msgs) do
				if m.level == vim.log.levels.WARN and m.msg:find("dashy2.nvim", 1, true) then
					warned = true
				end
			end
			assert.is_true(warned, "a dropped dash-leading version must be warned about")
			local cmd = commands[1].cmd
			assert.equals("clone", cmd[2])
			assert.equals("--", cmd[#cmd - 2])
			assert.equals(p.url, cmd[#cmd - 1])
		end)
	end)

	describe("AC12 lockfile write failures", function()
		for _, mode in ipairs({ "throws", "returns false" }) do
			it("notifies when the background lockfile write " .. mode, function()
				local orig_entry = lockfile.update_entry
				lockfile.update_entry = function()
					if mode == "throws" then
						error("disk full")
					end
					return false
				end
				vim.system = fake_system({}, 0)
				local msgs, restore = capture_notify()
				local result
				async.install_via_git({ name = "lockfail.nvim", src = "https://example.invalid/x" }, function(ok)
					result = ok
				end)
				vim.wait(2000, function()
					return result ~= nil
				end)
				restore()
				lockfile.update_entry = orig_entry
				assert.is_true(result, "the clone itself succeeded")
				local reported = false
				for _, m in ipairs(msgs) do
					if m.msg:find("lockfail.nvim", 1, true) and m.msg:find("lockfile", 1, true) then
						reported = true
					end
				end
				assert.is_true(reported, "a failed lockfile write must be reported")
			end)
		end
	end)
end)
