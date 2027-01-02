-- Clones against REAL vim.pack that are kept: moved aside, still being written, or empty.
local H = require("tests.native_child")
local uv = vim.uv

describe("clones kept with real vim.pack", function()
	local run, write, upstream, age, healthy, broken = H.run, H.write, H.upstream, H.age, H.healthy, H.broken
	local start, assert_loaded = H.start, H.assert_loaded
	local sb, up, opt, env, lock

	before_each(function()
		H.setup()
		sb, up, opt, env, lock = H.sb, H.up, H.opt, H.env, H.lock
	end)
	after_each(H.clean)

	it("repairs a broken clone that is not configured, keeping its files", function()
		healthy("good")
		broken("stray")
		write(opt .. "/stray/.git/HEAD", "ref: refs/heads/.invalid\n") -- as git clone leaves it
		write(opt .. "/stray/notes.txt", "mine")
		age(opt .. "/stray")
		local out = start({ plugins = { "good" } })
		assert_loaded(out, "good")
		assert.is_nil(uv.fs_stat(opt .. "/stray"))
		local target = out.text:match("stray: moved to ([^\n]+)")
		assert.is_truthy(target, out.text)
		assert.is_truthy(uv.fs_stat(target .. "/notes.txt"))
	end)

	it("leaves a clone that git is still writing, and loads the rest", function()
		healthy("good")
		upstream("bad")
		local slow = sb .. "/slow-upload-pack"
		write(slow, "#!/bin/sh\nexec sleep 60\n")
		assert(uv.fs_chmod(slow, 493))
		-- Its own process group, so the helpers it starts are stopped with it.
		local clone = vim.system(
			{ "git", "clone", "-q", "-u", slow, "file://" .. up .. "/bad", opt .. "/bad" },
			{ env = env, clear_env = true, detach = true }
		)
		local out
		local ok, err = pcall(function()
			assert(vim.wait(5000, function()
				return uv.fs_stat(opt .. "/bad/.git/HEAD") ~= nil
			end))
			age(opt .. "/bad") -- the process must be enough
			out = start({ plugins = { "good", "bad" } })
			assert.equals(0, uv.kill(clone.pid, 0))
		end)
		uv.kill(-clone.pid, "sigkill")
		clone:wait(5000)
		assert(ok, err)
		assert_loaded(out, "good")
		assert.is_false(out.plugins.bad.ran)
		assert.are_not.equal("loaded", out.plugins.bad.status)
		assert.is_truthy(out.text:find("bad: not loaded, git is still cloning it", 1, true), out.text)
		assert.is_truthy(uv.fs_stat(opt .. "/bad/.git/HEAD"))
	end)

	it("reports an empty upstream and does not clone it again on the next start", function()
		healthy("good")
		run({ "git", "init", "-q", "--bare", "-b", "main", up .. "/hollow" })
		local first = start({ plugins = { "good", "hollow" }, use_git = true })
		assert.is_truthy(first.text:find("hollow was cloned, but its upstream has no commits", 1, true), first.text)
		local before = assert(uv.fs_stat(opt .. "/hollow/.git"))
		age(opt .. "/hollow")
		local second = start({ plugins = { "good", "hollow" }, use_git = true })
		assert_loaded(second, "good")
		assert.are_not.equal("loaded", second.plugins.hollow.status)
		assert.is_truthy(second.text:find("hollow: not loaded, its upstream has no commits", 1, true), second.text)
		assert.equals(before.ino, assert(uv.fs_stat(opt .. "/hollow/.git")).ino)
	end)
end)
