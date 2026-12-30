-- config.auto_restart: what happens to the session after an install job.
-- Every case drives pack.setup() in a child nvim with an attached UI, so the
-- real main loop decides when a restart may run. Only :restart, native
-- vim.pack and vim.ui.select are replaced.
local job = require("pack.job")

local children = {}

local function lua(child, code, ...)
	return vim.rpcrequest(child, "nvim_exec_lua", code, { ... })
end

-- opts.site: 'packpath' entry shared with an earlier child ("next start").
-- opts.env: environment, as :restart passes it on to the new server.
local function start(opts)
	opts = opts or {}
	local child = vim.fn.jobstart(
		{ vim.v.progpath, "--embed", "--noplugin", "-u", "tests/minimal_init.lua" },
		{ rpc = true, cwd = vim.fn.getcwd(), env = opts.env }
	)
	table.insert(children, child)
	vim.rpcrequest(child, "nvim_ui_attach", 80, 24, {})
	lua(
		child,
		[[
		local site = ...
		local opt_dir = site .. "/pack/core/opt"
		require("tests.helpers").reset()
		_G.log, _G.notices, _G.asked, _G.failing, _G.quiet = {}, {}, {}, {}, {}
		require("pack.state")._set_native_opt_dir_for_testing(opt_dir)
		vim.opt.packpath:prepend(site)
		-- Like native: report the install from inside add(), keep the event loop
		-- running afterwards, raise on a failed clone.
		vim.pack.add = function(specs, o)
			for _, s in ipairs(specs) do
				local dir = opt_dir .. "/" .. s.name
				local is_new = vim.fn.isdirectory(dir) == 0
				if is_new then
					table.insert(log, "clone " .. s.name)
					if failing[s.name] then
						error("clone failed: " .. s.name)
					end
					vim.fn.mkdir(dir, "p")
					if not quiet[s.name] then
						vim.api.nvim_exec_autocmds("PackChanged", { data = { kind = "install", spec = s, path = dir } })
					end
					vim.wait(30)
				end
				o.load({ spec = s, path = dir })
			end
		end
		vim.notify = function(msg, level)
			table.insert(notices, { msg = msg, level = level })
		end
		_G.builtin_select = vim.ui.select
		vim.ui.select = function(items, _, cb)
			table.insert(asked, items)
			_G.answer = function(i) cb(i and items[i] or nil, i) end
		end
		local ok, restart = pcall(require, "pack.restart")
		if ok then
			restart._native.run = function()
				table.insert(log, "restart")
				if _G.restart_error then
					error(_G.restart_error)
				end
			end
		end
		_G.setup = function(auto_restart, plugins)
			require("pack").setup({ auto_restart = auto_restart, plugins = plugins, ui = { auto_open = false } })
		end
	]],
		opts.site or vim.fn.tempname()
	)
	return child
end

local function log(child)
	return lua(child, "return log")
end

local function count(child, what)
	return #vim.tbl_filter(function(l)
		return l == what
	end, log(child))
end

local function notice(child, text)
	for _, n in ipairs(lua(child, "return notices")) do
		if n.msg:find(text, 1, true) then
			return n
		end
	end
end

local function eventually(msg, cond)
	assert.is_true(vim.wait(5000, cond, 20), msg)
end

-- Long enough for a restart that should not happen to have happened.
local function linger()
	vim.wait(500, function()
		return false
	end)
end

local function idle(child)
	eventually("jobs settle", function()
		return not lua(child, "return require('pack.job').is_busy()")
	end)
	linger()
end

describe("config.auto_restart", function()
	after_each(function()
		for _, child in ipairs(children) do
			vim.fn.jobstop(child)
		end
		vim.fn.jobwait(children, 2000)
		children = {}
	end)

	it("restarts once, after every installed plugin is loaded", function()
		local child = start()
		lua(
			child,
			[[
			local function config(p) vim.wait(200) table.insert(log, "loaded " .. p.spec.name) end
			setup(true, { { "u/one", config = config }, { "u/two", config = config } })
		]]
		)
		eventually("restarted", function()
			return count(child, "restart") > 0
		end)
		linger()
		local events = log(child)
		assert.equals("restart", table.remove(events))
		table.sort(events)
		assert.same({ "clone one", "clone two", "loaded one", "loaded two" }, events)
	end)

	it("waits for the installer's deferred last step", function()
		local child = start()
		lua(
			child,
			[[
			local function config(p) table.insert(log, "loaded " .. p.spec.name) end
			setup(true, { { "u/one", config = config }, { "u/two", config = config } })
		]]
		)
		eventually("restarted", function()
			return count(child, "restart") > 0
		end)
		assert.equals("restart", log(child)[5], vim.inspect(log(child)))
	end)

	it("does nothing by default", function()
		local child = start()
		lua(child, [[setup(nil, { "u/one" })]])
		idle(child)
		assert.same({ "clone one" }, log(child))
		assert.same({}, lua(child, "return asked"))
		assert.same({}, lua(child, "return notices"))
	end)

	it("warns about an invalid value and treats it as false", function()
		local child = start()
		lua(child, [[setup("always", { "u/one" })]])
		idle(child)
		assert.equals(0, count(child, "restart"))
		local n = notice(child, "auto_restart")
		assert.is_not_nil(n)
		assert.equals(vim.log.levels.WARN, n.level)
	end)

	it("waits for the build hook", function()
		local child = start()
		lua(child, [[setup(true, { { "u/one", build = "for i in $(seq 200); do [ -e go ] && exit; sleep 0.05; done; exit 1" } })]])
		linger()
		assert.equals("building", lua(child, "return (require('pack.job').phase('one'))"))
		assert.equals(0, count(child, "restart"))
		lua(child, [[vim.fn.writefile({}, require("pack.state").native_opt_dir() .. "/one/go")]])
		eventually("restarted", function()
			return count(child, "restart") == 1
		end)
	end)

	it("waits for other jobs", function()
		local child = start()
		lua(
			child,
			[[
			_G.other = require("pack.job").request("update", { "busy" })
			setup(true, { "u/one" })
		]]
		)
		linger()
		assert.equals(1, count(child, "clone one"))
		assert.equals(0, count(child, "restart"))
		lua(child, [[require("pack.job").finish(other, "busy", { ok = false })]])
		eventually("restarted", function()
			return count(child, "restart") == 1
		end)
	end)

	it("waits until the user is back in normal mode", function()
		local child = start()
		vim.rpcrequest(child, "nvim_input", "i")
		lua(child, [[setup(true, { "u/one" })]])
		idle(child)
		assert.equals(0, count(child, "restart"))
		vim.rpcrequest(child, "nvim_input", "<Esc>")
		eventually("restarted", function()
			return count(child, "restart") == 1
		end)
	end)

	it("never restarts when every install failed", function()
		local child = start()
		lua(child, [[failing.bad = true setup(true, { "u/bad" })]])
		idle(child)
		assert.same({ "clone bad" }, log(child))
	end)

	it("does not loop when one plugin of the batch always fails", function()
		local site = vim.fn.tempname()
		local spec = [[failing.bad = true setup(true, { "u/bad", "u/good" })]]
		local first = start({ site = site })
		lua(first, spec)
		eventually("restarted", function()
			return count(first, "restart") == 1
		end)

		local second = start({ site = site })
		lua(second, spec)
		idle(second)
		assert.same({ "clone bad" }, log(second), "only the failing plugin is retried; no further restart")
	end)

	it("restarts only once for a plugin that has to be installed on every start", function()
		local first = start()
		lua(first, [[setup(true, { "u/ghost" })]])
		eventually("restarted", function()
			return count(first, "restart") == 1
		end)

		local env = lua(first, "return vim.fn.environ()")
		local second = start({ env = env })
		lua(second, [[setup(true, { "u/ghost" })]])
		eventually("notified", function()
			return notice(second, "ghost")
		end)
		linger()
		assert.equals(0, count(second, "restart"))

		-- A plugin that was not part of that restart still gets one.
		lua(second, [[require("pack").add({ "u/new" })]])
		eventually("restarted", function()
			return count(second, "restart") == 1
		end)
	end)

	it("ignores an install that reports success without installing anything", function()
		local child = start()
		lua(child, [[quiet.one = true setup(true, { "u/one" })]])
		idle(child)
		assert.same({ "clone one" }, log(child))
	end)

	it("keeps the session and says so when a buffer has unsaved changes", function()
		local child = start()
		lua(
			child,
			[[
			vim.o.hidden = true
			vim.cmd("edit draft.txt")
			vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
			vim.cmd("enew")
			setup(true, { "u/one" })
		]]
		)
		eventually("notified", function()
			return notice(child, "draft.txt")
		end)
		linger()
		assert.equals(0, count(child, "restart"))
		assert.same({ "unsaved" }, lua(child, [[return vim.api.nvim_buf_get_lines(vim.fn.bufnr("draft.txt"), 0, -1, false)]]))
		assert.equals(1, #lua(child, "return notices"))
	end)

	it("counts a running terminal job as unsaved work, a finished one not", function()
		local child = start()
		lua(
			child,
			[[
			vim.cmd("enew")
			_G.term = vim.fn.jobstart({ "sleep", "60" }, { term = true })
			vim.cmd("enew")
			setup(true, { "u/one" })
		]]
		)
		eventually("notified", function()
			return notice(child, "terminal")
		end)
		assert.equals(0, count(child, "restart"))
		lua(
			child,
			[[
			vim.fn.jobstop(term)
			vim.fn.jobwait({ term }, 2000)
			vim.api.nvim_open_term(vim.api.nvim_create_buf(false, true), {})
			require("pack").add({ "u/two" })
		]]
		)
		eventually("restarted", function()
			return count(child, "restart") == 1
		end)
	end)

	it("reports a failing :restart and carries on", function()
		local child = start()
		lua(child, [[restart_error = "E37: nope" setup(true, { "u/one" })]])
		eventually("notified", function()
			return notice(child, "E37: nope")
		end)
		linger()
		assert.equals(1, count(child, "restart"))
	end)

	for _, mode in ipairs({ "true", [["prompt"]] }) do
		it("asks for a manual restart when :restart does not exist, auto_restart = " .. mode, function()
			local child = start()
			lua(
				child,
				[[require("pack.restart")._native.available = function() return false end setup(]]
					.. mode
					.. [[, { "u/one" })]]
			)
			eventually("notified", function()
				return notice(child, "by hand")
			end)
			assert.equals(0, count(child, "restart"))
			assert.same({}, lua(child, "return asked"))
		end)

		it("does nothing without a UI, auto_restart = " .. mode, function()
			local child = start()
			vim.rpcrequest(child, "nvim_ui_detach")
			lua(child, "setup(" .. mode .. [[, { "u/one" })]])
			idle(child)
			assert.same({ "clone one" }, log(child))
			assert.same({}, lua(child, "return asked"))
			-- A UI attaching later does not trigger the old batch.
			vim.rpcrequest(child, "nvim_ui_attach", 80, 24, {})
			linger()
			assert.same({ "clone one" }, log(child))
			assert.same({}, lua(child, "return asked"))
		end)
	end

	it("does not stack when setup() runs again", function()
		local child = start()
		lua(child, [[setup(true, {}) setup(true, {}) setup("prompt", { "u/one" })]])
		eventually("asked", function()
			return #lua(child, "return asked") > 0
		end)
		linger()
		assert.equals(1, #lua(child, "return asked"))
		assert.equals(0, count(child, "restart"))
		lua(child, [[answer(nil) setup(false, {}) require("pack").add({ "u/two" })]])
		idle(child)
		assert.equals(1, #lua(child, "return asked"))
		assert.equals(0, count(child, "restart"))
	end)

	describe("prompt", function()
		local child
		before_each(function()
			child = start()
			lua(child, [[setup("prompt", { "u/one", "u/two" })]])
			eventually("asked", function()
				return #lua(child, "return asked") > 0
			end)
		end)

		it("asks once and restarts when accepted", function()
			linger()
			assert.equals(1, #lua(child, "return asked"))
			assert.equals(0, count(child, "restart"))
			lua(child, "answer(1)")
			eventually("restarted", function()
				return count(child, "restart") == 1
			end)
			assert.equals(1, #lua(child, "return asked"))
		end)

		it("restarts right after the answer to a blocking prompt, with no further key", function()
			lua(child, [[answer(nil) vim.ui.select = builtin_select require("pack").add({ "u/three" })]])
			-- No request to the child from here on: it would wake its main loop.
			linger()
			vim.rpcnotify(child, "nvim_input", "1<CR>")
			linger()
			assert.equals(1, count(child, "restart"))
		end)

		it("does nothing further when declined, and asks again for the next batch", function()
			lua(child, "answer(2)")
			linger()
			assert.equals(1, #lua(child, "return asked"))
			assert.equals(0, count(child, "restart"))
			lua(child, [[require("pack").add({ "u/three" })]])
			eventually("asked again", function()
				return #lua(child, "return asked") == 2
			end)
			assert.same({}, lua(child, "return notices"))
		end)

		it("does not discard changes made while the question was open", function()
			lua(child, [[vim.api.nvim_buf_set_lines(0, 0, -1, false, { "typed meanwhile" }) answer(1)]])
			eventually("notified", function()
				return notice(child, "unsaved")
			end)
			assert.equals(0, count(child, "restart"))
		end)
	end)
end)

describe("pack.job on_settled outcomes", function()
	it("reports what happened to each member", function()
		require("tests.helpers").reset()
		local got
		local unsubscribe = job.on_settled(function(_, _, outcomes)
			got = outcomes
		end)
		local id = job.request("install", { "new", "same", "bad" })
		job.finish(id, "new", { ok = true, changed = true })
		job.finish(id, "same", { ok = true })
		job.finish(id, "bad", { ok = false, changed = true, err = "boom" })
		unsubscribe()
		assert.same({
			new = { ok = true, changed = true },
			same = { ok = true, changed = false },
			bad = { ok = false, changed = false, err = "boom" },
		}, got)
	end)
end)
