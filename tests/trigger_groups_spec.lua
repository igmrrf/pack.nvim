-- Issue #9: tearing down triggers must not leave E367 in v:errmsg, which
-- Neovim records inside :silent! even when the Lua call is wrapped in pcall.
local H = require("tests.helpers")
local loader = require("pack.loader")
local state = require("pack.state")

local NAME = "groupfix.nvim"

local function group_exists(name)
	return (pcall(vim.api.nvim_get_autocmds, { group = name }))
end

-- Run fn(...) inside :silent! and return what Neovim left in v:errmsg.
local function errmsg_of(fn, ...)
	local args = { ... }
	_G.PACK_SILENT_FN = function()
		fn(unpack(args))
	end
	vim.v.errmsg = ""
	vim.cmd("silent! lua PACK_SILENT_FN()")
	_G.PACK_SILENT_FN = nil
	return vim.v.errmsg
end

describe("trigger augroup teardown (issue #9)", function()
	local dir

	local function register(spec)
		dir = vim.fn.tempname()
		vim.fn.mkdir(dir .. "/plugin", "p")
		local full = vim.tbl_extend("force", { NAME, dir = dir }, spec)
		state.init({ plugins = { full } })
		local p = state.get_plugins()[NAME]
		loader.setup_triggers(p)
		return p
	end

	before_each(H.reset)

	local cases = {
		{ "event + keys, no ft", { event = "User PackGroupFix", keys = { { "<Plug>(gf)", "<Nop>" } } } },
		{ "keys only", { keys = { { "<Plug>(gf)", "<Nop>" } } } },
		{ "cmd only", { cmd = "PackGroupFix" } },
		{ "ft + keys", { ft = "packgroupfix", keys = { { "<Plug>(gf)", "<Nop>" } } } },
	}
	for _, case in ipairs(cases) do
		it("loading a plugin with " .. case[1] .. " leaves v:errmsg empty", function()
			local p = register(case[2])
			assert.equals("", errmsg_of(loader.load, NAME))
			assert.equals("loaded", p.status)
			assert.is_false(group_exists("pack_trigger_" .. NAME))
		end)

		it("disabling a plugin with " .. case[1] .. " leaves v:errmsg empty", function()
			local p = register(case[2])
			assert.equals("", errmsg_of(loader.remove_triggers, p))
			assert.is_false(group_exists("pack_trigger_" .. NAME))
			assert.is_false(group_exists("pack_trigger_keys_ft_" .. NAME))
		end)
	end

	it("removes the group of the post-load rebind of ft-scoped keys", function()
		local p = register({ ft = "packgroupfix", keys = { { "<Plug>(gf)", "<Nop>" } } })
		loader.load(NAME)
		assert.is_true(group_exists("pack_trigger_keys_ft_" .. NAME), "rebind watches future buffers")
		assert.equals("", errmsg_of(loader.remove_triggers, p))
		assert.is_false(group_exists("pack_trigger_keys_ft_" .. NAME))
	end)

	it("removes groups left by an earlier setup whose spec has since lost ft and event", function()
		register({ ft = "packgroupfix", event = "User PackGroupFix", keys = { { "<Plug>(gf)", "<Nop>" } } })
		assert.is_true(group_exists("pack_trigger_" .. NAME))
		assert.is_true(group_exists("pack_trigger_keys_ft_" .. NAME))
		loader._reset_for_testing()
		local p = register({ keys = { { "<Plug>(gf)", "<Nop>" } } })
		assert.equals("", errmsg_of(loader.remove_triggers, p))
		assert.is_false(group_exists("pack_trigger_" .. NAME))
		assert.is_false(group_exists("pack_trigger_keys_ft_" .. NAME))
	end)
end)
