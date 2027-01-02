-- Repairs against REAL vim.pack together with auto_restart and the outdated checks.
local H = require("tests.native_child")
local uv = vim.uv

describe("repairs, restarts and checks with real vim.pack", function()
	local run, write, age, healthy, broken = H.run, H.write, H.age, H.healthy, H.broken
	local store, fetched, start, assert_loaded = H.store, H.fetched, H.start, H.assert_loaded
	local sb, up, opt, env, lock

	before_each(function()
		H.setup()
		sb, up, opt, env, lock = H.sb, H.up, H.opt, H.env, H.lock
	end)
	after_each(H.clean)

	for _, use_git in ipairs({ false, true }) do
		it(("restarts once for a repaired plugin, not again on the next start (use_git=%s)"):format(use_git), function()
			healthy("good")
			broken("bad")
			local spec = { plugins = { "good", "bad" }, use_git = use_git, auto_restart = true }
			local first = start(spec)
			assert_loaded(first, "good", "bad")
			assert.equals(1, first.restarts, first.text)
			spec.restarted_for = first.restarted_for
			local second = start(spec)
			assert_loaded(second, "good", "bad")
			assert.equals(0, second.restarts, second.text)
		end)

		it(("never loops on plugins that cannot be installed (use_git=%s)"):format(use_git), function()
			healthy("good")
			run({ "git", "init", "-q", "--bare", "-b", "main", up .. "/hollow" }) -- no commits
			broken("gone")
			vim.fn.delete(up .. "/gone", "rf")
			local spec = { plugins = { "good", "hollow", "gone" }, use_git = use_git, auto_restart = true }
			local restarts = {}
			for i = 1, 3 do
				local out = start(spec)
				assert_loaded(out, "good")
				restarts[i] = out.restarts
				spec.restarted_for = out.restarted_for or spec.restarted_for
				age(opt)
			end
			assert.is_true(restarts[1] <= 1, vim.inspect(restarts))
			assert.same({ 0, 0 }, { restarts[2], restarts[3] })
		end)
	end

	it("neither restarts for a held clone nor fetches it or stores a result", function()
		healthy("good")
		broken("bad")
		uv.fs_utime(opt .. "/bad/.git/HEAD", os.time(), os.time()) -- may still be written to
		local out = start({ plugins = { "good", "bad" }, auto_restart = true, check = true })
		assert_loaded(out, "good")
		assert.is_truthy(out.text:find("bad: not loaded, it was written to", 1, true), out.text)
		assert.equals(0, out.restarts)
		assert.same({ "good" }, fetched())
		assert.same({ "good" }, vim.tbl_keys(store()))
	end)

	it("does not give a reinstalled plugin the result stored for its broken predecessor", function()
		healthy("good")
		local rev = broken("bad")
		local old = { head = rev, checked_at = os.time() - 10, behind = 3, pending_commits = { "abc │ old" } }
		write(
			sb .. "/state/nvim/nvim-pack-outdated.json",
			vim.json.encode({ version = 1, plugins = { bad = old, good = vim.tbl_extend("force", old, { head = lock.good.rev }) } })
		)
		local out = start({ plugins = { "good", "bad" }, check = true })
		assert_loaded(out, "good", "bad")
		assert.same({ good = 3, bad = 0 }, out.behind)
		assert.same({ "bad" }, fetched())
		assert.equals(0, store().bad.behind)
	end)
end)
