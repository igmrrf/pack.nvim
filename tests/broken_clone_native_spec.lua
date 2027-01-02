-- Broken clones against REAL vim.pack: every lockfile state is repaired and loaded.
-- See also broken_clone_{left_alone,restart,owner}_spec.lua. They are separate files
-- because each test starts Neovim, and plenary limits the time per FILE.
local H = require("tests.native_child")

describe("broken clones with real vim.pack", function()
	local healthy, broken = H.healthy, H.broken
	local start, assert_loaded = H.start, H.assert_loaded
	local sb, up, opt, env, lock

	before_each(function()
		H.setup()
		sb, up, opt, env, lock = H.sb, H.up, H.opt, H.env, H.lock
	end)
	after_each(H.clean)

	for _, use_git in ipairs({ false, true }) do
		for _, entry in ipairs({ "absent", "corrupt", "valid", "empty_rev" }) do
			it(("loads the healthy and reinstalls the broken (lock %s, use_git=%s)"):format(entry, use_git), function()
				healthy("good1")
				healthy("good2")
				local rev = broken("bad")
				lock.bad = ({
					corrupt = vim.empty_dict(),
					valid = { src = up .. "/bad", rev = rev },
					empty_rev = { src = up .. "/bad", rev = "" },
				})[entry]
				local out = start({ plugins = { "good1", "good2", "bad" }, use_git = use_git })
				assert_loaded(out, "good1", "good2", "bad")
				assert.is_truthy(out.text:find("bad: deleted", 1, true), out.text)
			end)
		end

		it(("really reinstalls after native was called before setup (use_git=%s)"):format(use_git), function()
			healthy("good")
			broken("bad")
			local out = start({ plugins = { "good", "bad" }, use_git = use_git, native_first = true })
			assert.is_false(out.first_ok) -- the native failure this is about
			assert_loaded(out, "good", "bad")
		end)
	end
end)
