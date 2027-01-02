-- Directories without a commit whose owner is known only after the scan, against
-- REAL vim.pack: a local plugin's repository stays, a plugin's clone is repaired.
local H = require("tests.native_child")

describe("broken clones registered after the scan", function()
	local run, write, age, healthy, broken = H.run, H.write, H.age, H.healthy, H.broken
	local start, assert_loaded = H.start, H.assert_loaded
	local opt

	before_each(function()
		H.setup()
		opt = H.opt
	end)
	after_each(H.clean)

	for _, order in ipairs({ "spec", "later", "again" }) do
		it("never moves the user's own repository, registered after the scan: " .. order, function()
			healthy("good")
			run({ "git", "init", "-q", "-b", "main", opt .. "/mine" })
			run({ "git", "-C", opt .. "/mine", "remote", "add", "origin", "https://x.invalid/me/mine" })
			write(opt .. "/mine/plugin/mine.lua", "vim.g.ran_mine = 1\n")
			age(opt .. "/mine")
			local out = start({ plugins = {}, import = { "good" }, own = { name = "mine", order = order } })
			-- A second setup() does not run the import file again, so "good" is unknown to it.
			assert_loaded(out, "mine", order ~= "again" and "good" or nil)
			assert.is_nil(out.text:find("mine", 1, true), out.text)
		end)
	end

	for _, use_git in ipairs({ false, true }) do
		it(("reinstalls a broken plugin declared after an import ran the scan (use_git=%s)"):format(use_git), function()
			healthy("good")
			broken("bad")
			local out = start({ plugins = { "bad" }, import = { "good" }, use_git = use_git })
			assert_loaded(out, "good", "bad")
			assert.is_truthy(out.text:find("bad: deleted", 1, true), out.text)
			assert.is_nil(out.text:find("left alone", 1, true), out.text)
		end)
	end
end)
