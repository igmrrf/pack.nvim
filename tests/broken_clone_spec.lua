-- Broken clones in native's opt dir: what counts as broken, what is deleted,
-- moved or left alone, and how often a failed native call is retried. The end
-- to end behaviour against real vim.pack is in broken_clone_native_spec.lua.
local helpers = require("tests.helpers")
local pack = require("pack")
local state = require("pack.state")

local uv = vim.uv
local SHA = "1111111111111111111111111111111111111111"

local function git(dir, ...)
	local cmd = { "git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", dir, ... }
	local res = vim.system(cmd, { text = true }):wait()
	assert(res.code == 0, table.concat(cmd, " ") .. "\n" .. (res.stderr or ""))
	return vim.trim(res.stdout)
end

local function write(path, text)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	local f = assert(io.open(path, "w"))
	f:write(text)
	f:close()
end

local function exists(path)
	return uv.fs_lstat(path) ~= nil
end

-- Make everything look untouched for an hour, so the grace period is over.
local function age(dir)
	local old = os.time() - 3600
	for name, kind in vim.fs.dir(dir, { depth = math.huge }) do
		if kind ~= "link" then
			uv.fs_utime(vim.fs.joinpath(dir, name), old, old)
		end
	end
	uv.fs_utime(dir, old, old)
end

local function opt(name)
	return vim.fs.joinpath(state.native_opt_dir(), name)
end

-- A repository the user started: HEAD on a branch without a commit, no origin.
local function own_repo(name, files)
	local dir = opt(name)
	vim.fn.mkdir(dir, "p")
	git(dir, "init", "-q", "-b", "main")
	for file, text in pairs(files or {}) do
		write(dir .. "/" .. file, text)
	end
	age(dir)
	return dir
end

-- What a killed `git clone` leaves: an origin, and HEAD on a placeholder.
local function unborn(name, files)
	local dir = own_repo(name)
	git(dir, "remote", "add", "origin", "/nowhere/" .. name)
	write(dir .. "/.git/HEAD", "ref: refs/heads/.invalid\n")
	for file, text in pairs(files or {}) do
		write(dir .. "/" .. file, text)
	end
	age(dir)
	return dir
end

local function healthy(name)
	local dir = opt(name)
	vim.fn.mkdir(dir, "p")
	git(dir, "init", "-q", "-b", "main")
	git(dir, "remote", "add", "origin", "/nowhere/" .. name)
	git(dir, "commit", "-q", "--allow-empty", "-m", "one")
	return dir
end

describe("broken clone classification", function()
	local classify = require("pack.broken.classify")
	before_each(helpers.reset)

	local function verdict(dir, deep)
		return (classify.check(dir, deep))
	end

	it("accepts every healthy layout without running a process", function()
		local dirs = {
			branch = healthy("branch"),
			detached = healthy("detached"),
			packed = healthy("packed"),
			loose_objects_gone = healthy("gc"),
			no_worktree = healthy("no_worktree"),
		}
		git(dirs.detached, "checkout", "-q", "--detach")
		git(dirs.packed, "pack-refs", "--all")
		git(dirs.loose_objects_gone, "gc", "-q")
		local wt = opt("gitfile")
		git(dirs.branch, "worktree", "add", "-q", "--detach", wt)
		dirs.git_is_a_file = wt

		local spawned, system = {}, vim.system
		vim.system = function(cmd, ...)
			spawned[#spawned + 1] = cmd
			return system(cmd, ...)
		end
		local got = vim.tbl_map(function(dir)
			return verdict(dir)
		end, dirs)
		vim.system = system
		for name, v in pairs(got) do
			assert.equals("ok", v, name)
		end
		assert.same({}, spawned)
		vim.fn.mkdir(opt("plain"), "p")
		assert.equals("not_git", verdict(opt("plain")))
	end)

	it("recognises each way HEAD can resolve to no commit", function()
		local heads = {
			unborn = "ref: refs/heads/main\n",
			interrupted = "ref: refs/heads/.invalid\n",
			missing_object = SHA .. "\n",
			garbage = "\0\0\0\0",
			empty = "",
		}
		for name, head in pairs(heads) do
			write(unborn(name) .. "/.git/HEAD", head)
			assert.equals("broken", verdict(opt(name)), name)
		end
		os.remove(unborn("no_head") .. "/.git/HEAD")
		assert.equals("broken", verdict(opt("no_head")))
		-- A crash can leave a ref file empty.
		write(healthy("empty_ref") .. "/.git/refs/heads/main", "")
		assert.equals("broken", verdict(opt("empty_ref")))
	end)

	it("treats a finished clone of an empty upstream as empty, not broken", function()
		local up = opt("up.git")
		vim.fn.mkdir(up, "p")
		git(up, "init", "-q", "--bare", "-b", "main")
		git(up, "clone", "-q", up, opt("clone"))
		assert.equals("empty", verdict(opt("clone")))
	end)

	it("never calls a clone broken because git failed", function()
		local dir, good = unborn("p"), healthy("g")
		git(good, "gc", "-q")
		local bin, path = vim.fn.tempname(), vim.env.PATH
		for _, script in ipairs({
			"echo 'fatal: detected dubious ownership in repository' >&2; exit 128",
			"echo 'xcrun: error' >&2; exit 69",
			"exit 1",
			"kill -9 $$",
		}) do
			write(bin .. "/git", "#!/bin/sh\n" .. script .. "\n")
			assert(uv.fs_chmod(bin .. "/git", 493))
			vim.env.PATH = bin .. ":" .. path
			local got, got_good = verdict(dir), verdict(good, true)
			vim.env.PATH = path
			assert.equals("unknown", got, script)
			assert.equals("unknown", got_good, script)
		end
		vim.env.PATH = "/nonexistent"
		local got = verdict(dir)
		vim.env.PATH = path
		assert.equals("unknown", got)
	end)

	it("is not misled by inherited GIT_* variables", function()
		local broken, good = unborn("b"), healthy("g")
		-- Force the git question for a healthy clone, with GIT_DIR at a broken one.
		vim.env.GIT_DIR = broken .. "/.git"
		local good_verdict = classify.check(good, true)
		vim.env.GIT_DIR = good .. "/.git"
		local broken_verdict = verdict(broken)
		vim.env.GIT_DIR = nil
		vim.env.GIT_OBJECT_DIRECTORY = broken .. "/.git/objects"
		local objects_verdict = classify.check(good, true)
		vim.env.GIT_OBJECT_DIRECTORY = nil
		assert.equals("ok", objects_verdict)
		assert.equals("ok", good_verdict)
		assert.equals("broken", broken_verdict)
	end)

	it("cannot tell when files are unreadable or borrowed", function()
		if uv.getuid() == 0 then
			return -- root reads everything
		end
		for _, file in ipairs({ "HEAD", "refs/heads/main", "refs/heads", "objects" }) do
			local dir = healthy("u" .. file:gsub("/", "_"))
			local path = dir .. "/.git/" .. file
			local mode = uv.fs_stat(path).mode
			assert(uv.fs_chmod(path, 0))
			local got = verdict(dir)
			uv.fs_chmod(path, mode)
			assert.equals("unknown", got, file)
		end
		local dir = unborn("borrowed")
		write(dir .. "/.git/HEAD", SHA)
		write(dir .. "/.git/objects/info/alternates", "/not/mounted\n")
		assert.equals("unknown", verdict(dir))
	end)
end)

describe("broken clone repair", function()
	local broken = require("pack.broken")
	local live = require("pack.broken.live")
	local notes, orig_notify, orig_clones

	before_each(function()
		helpers.reset()
		broken.reset()
		notes, orig_notify, orig_clones = {}, vim.notify, live.running_clones
		vim.notify = function(msg)
			notes[#notes + 1] = msg
		end
		live.running_clones = function()
			return {}
		end
	end)
	after_each(function()
		vim.notify, live.running_clones = orig_notify, orig_clones
	end)

	local function noted(text)
		return table.concat(notes, "\n"):find(text, 1, true) ~= nil
	end

	it("deletes a clone that holds nothing but .git and names every one", function()
		unborn("one")
		unborn("two")
		healthy("fine")
		broken.repair()
		assert.is_false(exists(opt("one")))
		assert.is_false(exists(opt("two")))
		assert.is_true(exists(opt("fine")))
		assert.is_true(noted("one: deleted") and noted("two: deleted"))
		assert.equals(1, #notes)
		assert.is_false(noted("fine"))
	end)

	it("moves a clone with other files, or with local branches, to a backup it names", function()
		unborn("files", { ["notes.txt"] = "mine", [".hidden"] = "x" })
		local dir = healthy("branches")
		git(dir, "checkout", "-q", "--orphan", "new")
		age(dir)
		state.add_plugin({ "/nowhere/branches" }, pack.config)
		broken.repair()
		for name, file in pairs({ files = "notes.txt", branches = ".git/refs/heads/main" }) do
			assert.is_false(exists(opt(name)))
			local target = table.concat(notes, "\n"):match(name .. ": moved to ([^\n]+)")
			assert.is_truthy(target, name)
			assert.is_true(vim.startswith(target, vim.fn.stdpath("state")))
			assert.is_true(exists(target .. "/" .. file), name)
		end
	end)

	it("leaves the clone and says so when the backup or the deletion fails", function()
		if uv.getuid() == 0 then
			return
		end
		unborn("files", { ["notes.txt"] = "mine" })
		unborn("bare")
		uv.fs_chmod(state.native_opt_dir(), 365) -- 0555: no entry can leave it
		broken.repair()
		uv.fs_chmod(state.native_opt_dir(), 493)
		assert.is_true(exists(opt("files") .. "/notes.txt"))
		assert.is_true(exists(opt("bare")))
		assert.is_true(noted("files: not loaded, it could not be moved to a backup"))
		assert.is_true(noted("bare: not loaded, it could not be deleted"))
		assert.is_truthy(broken.held.files and broken.held.bare)
	end)

	it("never touches links, plain directories, local plugins or clones of a running job", function()
		local elsewhere = unborn("elsewhere")
		local outside = vim.fn.tempname()
		assert(uv.fs_rename(elsewhere, outside))
		assert(uv.fs_symlink(outside, opt("link")))
		write(opt("plain") .. "/plugin/a.lua", "")
		unborn("mine")
		unborn("installing")
		state.add_plugin({ "mine", dir = opt("mine") }, pack.config)
		local job = require("pack.job")
		job.request("install", { "installing" })
		broken.repair()
		job._reset()
		assert.same({}, notes)
		for _, dir in ipairs({ outside, opt("link"), opt("plain"), opt("mine"), opt("installing") }) do
			assert.is_true(exists(dir), dir)
		end
		assert.is_true(exists(outside .. "/.git/HEAD"))
	end)

	describe("in a directory that may be the user's own repository", function()
		local function told()
			vim.wait(50) -- the notice waits until startup is over
			return #vim.tbl_filter(function(m)
				return m:find("mine: not loaded, it has no commit and may be your own repository", 1, true) ~= nil
			end, notes)
		end
		local function specs()
			return { { src = "/nowhere/mine", name = "mine" } }
		end
		-- Every way the directory can look without being provably a dead clone.
		local looks = {
			["git init"] = function()
				return own_repo("mine", { ["a.lua"] = "work" })
			end,
			["git init, no files yet"] = function()
				return own_repo("mine")
			end,
			["git init with an origin"] = function()
				local dir = own_repo("mine", { ["a.lua"] = "work" })
				git(dir, "remote", "add", "origin", "/nowhere/mine")
				return dir
			end,
			["git init with an origin and fetched data"] = function()
				local dir = own_repo("mine")
				git(dir, "remote", "add", "origin", "/nowhere/mine")
				write(dir .. "/.git/FETCH_HEAD", "")
				write(dir .. "/.git/objects/pack/tmp_pack_abc", "x")
				return dir
			end,
			["staged work"] = function()
				local dir = own_repo("mine", { ["a.lua"] = "work" })
				git(dir, "add", "-A")
				return dir
			end,
			["a damaged HEAD"] = function()
				local dir = healthy("mine")
				write(dir .. "/a.lua", "work")
				write(dir .. "/.git/HEAD", "")
				return dir
			end,
			["placeholder HEAD of a reftable repository"] = function()
				local dir = own_repo("mine")
				git(dir, "remote", "add", "origin", "/nowhere/mine")
				write(dir .. "/.git/HEAD", "ref: refs/heads/.invalid\n")
				vim.fn.mkdir(dir .. "/.git/reftable", "p")
				return dir
			end,
		}
		for look, make in pairs(looks) do
			it("leaves it alone while no spec names it: " .. look, function()
				local dir = make()
				age(dir)
				local before = assert(uv.fs_stat(dir)).ino
				broken.repair()
				assert.equals(before, (uv.fs_stat(dir) or {}).ino, table.concat(notes, "\n"))
				assert.is_truthy(broken.held.mine)
				assert.equals(1, told(), table.concat(notes, "\n"))
				assert.equals(1, #notes)
			end)

			it("says nothing when it is registered as a local plugin later: " .. look, function()
				local dir = make()
				age(dir)
				broken.repair()
				state.add_plugin({ "me/mine", dir = dir }, pack.config)
				broken.repair({})
				assert.equals(0, told())
				assert.same({}, notes)
				assert.is_true(exists(dir .. "/.git"))
				assert.equals("installed", state.get_plugins().mine.status)
			end)
		end

		it("is not cleaned up as an unused plugin", function()
			own_repo("mine", { ["a.lua"] = "work" })
			pack.native_pack.get = function()
				return { { spec = { name = "mine" } }, { spec = { name = "unused" } } }
			end
			broken.repair()
			assert.same({ "unused" }, require("pack.sync").unused())
		end)

		it("leaves files alone although a plugin of that name is configured, without a matching origin", function()
			for _, url in ipairs({ "", "/elsewhere/mine" }) do
				vim.fn.delete(opt("mine"), "rf")
				local dir = own_repo("mine", { ["a.lua"] = "work" })
				if url ~= "" then
					git(dir, "remote", "add", "origin", url)
					age(dir)
				end
				broken.reset()
				state.init({ plugins = { "/nowhere/mine" } })
				broken.repair(specs())
				assert.is_true(exists(dir .. "/a.lua"), url)
				assert.same({}, broken.without_held(specs()))
			end
		end)

		it("does not take a dependency's word for it: the full spec can still be a local one", function()
			local dir = own_repo("mine", { ["a.lua"] = "work" })
			git(dir, "remote", "add", "origin", "/nowhere/mine")
			age(dir)
			state.add_plugin({ "/nowhere/other", dependencies = { "/nowhere/mine" } }, pack.config)
			broken.repair(specs())
			assert.is_true(exists(dir .. "/a.lua"))
			state.add_plugin({ "/nowhere/mine", dir = dir }, pack.config)
			assert.equals(0, told())
			assert.is_true(state.get_plugins().mine.is_local)
		end)

		it("repairs it once a spec registered after the scan claims it for a plugin", function()
			local dir = own_repo("mine", { ["a.lua"] = "x" }) -- also what an older git leaves
			git(dir, "remote", "add", "origin", "/nowhere/mine")
			age(dir)
			broken.repair()
			assert.is_true(exists(dir))
			state.add_plugin({ "/nowhere/mine" }, pack.config)
			broken.repair(specs())
			assert.is_false(exists(dir))
			assert.is_true(noted("mine: moved to "))
			assert.equals(0, told())
			assert.equals("missing", state.get_plugins().mine.status)
			assert.same(specs(), broken.without_held(specs()))
		end)
	end)

	it("deletes a dead clone of an older git, whose HEAD names a branch", function()
		local dir = own_repo("old")
		git(dir, "remote", "add", "origin", "/nowhere/old")
		write(dir .. "/.git/objects/pack/tmp_pack_abc", "partial")
		age(dir)
		broken.repair()
		assert.is_false(exists(dir))
		assert.is_true(noted("old: deleted"))
	end)

	it("moves a clone whose own commits only the reflog or the index know", function()
		for name, damage in pairs({
			detached = function(dir)
				git(dir, "checkout", "-q", "--detach")
				git(dir, "commit", "-q", "--allow-empty", "-m", "mine")
				git(dir, "branch", "-q", "-D", "main")
				write(dir .. "/.git/HEAD", "")
			end,
			staged = function(dir)
				write(dir .. "/f", "w")
				git(dir, "add", "f")
				os.remove(dir .. "/f")
				write(dir .. "/.git/HEAD", "")
			end,
		}) do
			local dir = healthy(name)
			damage(dir)
			age(dir)
			state.add_plugin({ "/nowhere/" .. name }, pack.config)
		end
		broken.repair()
		assert.is_true(noted("detached: moved to ") and noted("staged: moved to "), table.concat(notes, "\n"))
	end)

	it("leaves a clone that may still be written to", function()
		local cases = {
			process = function()
				live.running_clones = function()
					return { "/usr/bin/git clone --quiet --origin origin https://x.org/a/p /other/spelling/opt/p" }
				end
			end,
			recent = function()
				uv.fs_utime(opt("p") .. "/.git/objects/pack", os.time(), os.time())
			end,
			no_process_list = function()
				live.running_clones = function()
					return nil
				end
			end,
		}
		local expected = { process = "git is still cloning it", recent = "last 30 seconds", no_process_list = "process list" }
		for name, arrange in pairs(cases) do
			vim.fn.delete(opt("p"), "rf")
			unborn("p")
			notes = {}
			broken.reset()
			live.running_clones = function()
				return {}
			end
			arrange()
			broken.repair()
			assert.is_true(exists(opt("p") .. "/.git/HEAD"), name)
			assert.is_true(noted("p: not loaded") and noted(expected[name]), name .. "\n" .. table.concat(notes, "\n"))
		end
	end)
end)

describe("native add after a failed first call", function()
	local live = require("pack.broken.live")
	local orig_clones
	local install = require("pack.install")
	local broken = require("pack.broken")
	local calls, orig_notify, orig_repair, orig_packpath, notes, lock

	-- Native with the first-call scan: `fail(n)` returns the error of call n.
	local function setup_native(fail)
		calls = {}
		pack.native_pack.add = function(specs, opts)
			calls[#calls + 1] = vim.tbl_map(function(s)
				return s.name
			end, specs)
			local err = fail(#calls, specs)
			if err then
				error(err, 0)
			end
			for _, s in ipairs(specs) do
				vim.fn.mkdir(opt(s.name), "p")
				opts.load({ spec = s, path = opt(s.name) })
			end
		end
	end

	local function configure(...)
		local specs = {}
		for _, name in ipairs({ ... }) do
			state.add_plugin({ "u/" .. name }, pack.config)
			specs[#specs + 1] = { src = "u/" .. name, name = name }
		end
		return specs
	end

	before_each(function()
		helpers.reset()
		broken.reset()
		orig_notify, orig_repair, notes = vim.notify, broken.repair, {}
		-- Specs that run in parallel really clone plugins with these names.
		orig_clones = live.running_clones
		live.running_clones = function()
			return {}
		end
		-- A real pack path, so :packadd finds the plugins.
		local root = vim.fn.tempname()
		orig_packpath = vim.o.packpath
		vim.opt.packpath:prepend(root)
		state._set_native_opt_dir_for_testing(root .. "/pack/core/opt")
		vim.notify = function(msg)
			notes[#notes + 1] = msg
		end
		-- As if the clone broke after the check at the start of setup().
		broken.repair = function() end
		lock = require("pack.lockfile").read_native
		require("pack.lockfile").read_native = function()
			return nil
		end
	end)
	after_each(function()
		vim.notify, broken.repair, live.running_clones = orig_notify, orig_repair, orig_clones
		vim.o.packpath = orig_packpath
		require("pack.lockfile").read_native = lock
	end)

	it("repairs and retries once, whatever the error text is", function()
		healthy("good")
		unborn("bad")
		local specs = configure("good", "bad")
		setup_native(function(n)
			return n == 1 and "Mehrdeutiges Argument" or nil
		end)
		install.install_and_load(specs, false)
		vim.wait(1000, function()
			return #calls >= 3
		end)
		table.sort(calls[1])
		assert.same({ { "bad", "good" }, { "good" }, { "bad" } }, calls)
		assert.equals("loaded", state.get_plugins().good.status)
		assert.is_truthy(table.concat(notes, "\n"):find("bad: deleted", 1, true))
	end)

	it("gives up after one retry when the error persists", function()
		healthy("good")
		unborn("bad", { file = "x" })
		configure("bad")
		local specs = configure("good")
		setup_native(function()
			return "fatal: ambiguous argument 'HEAD'"
		end)
		install.install_and_load(specs, false)
		assert.same({ { "good" }, { "good" } }, calls)
		assert.is_truthy(table.concat(notes, "\n"):find("native vim.pack.add failed: fatal: ambiguous", 1, true))
	end)

	it("does not retry an error that has another cause", function()
		healthy("good")
		setup_native(function()
			return "boom"
		end)
		install.install_and_load(configure("good"), false)
		assert.same({ { "good" } }, calls)
		assert.same({ "pack: native vim.pack.add failed: boom" }, notes)
	end)

	it("does not retry once a native call has succeeded: the scan is over", function()
		healthy("good")
		vim.fn.mkdir(opt("plain"), "p") -- would have stopped the scan
		local specs = configure("good", "gone")
		setup_native(function(_, s)
			return s[1].name == "gone" and "clone failed" or nil
		end)
		install.install_and_load(specs, false)
		assert.is_true(vim.wait(1000, function()
			return not require("pack.job").is_busy()
		end))
		assert.same({ { "good" }, { "gone" } }, calls)
	end)

	it("still falls back when no version matches after the repair", function()
		healthy("good")
		unborn("bad")
		local specs = configure("good")
		specs[1].version = vim.version.range("*")
		setup_native(function(n, s)
			return n == 1 and "scan failed" or (s[1].version and "No versions fit constraint" or nil)
		end)
		install.install_and_load(specs, false)
		assert.equals(3, #calls)
		assert.equals("loaded", state.get_plugins().good.status)
	end)
end)
