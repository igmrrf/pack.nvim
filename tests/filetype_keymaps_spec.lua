-- Filetype-specific keymaps: `ft` on a single `keys` entry and in map_keys().
local H = require("tests.helpers")
local loader = require("pack.loader")
local pack = require("pack")
local state = require("pack.state")

local notify = vim.notify

describe("filetype-specific keymaps", function()
	local bufs, plugins, globals, notes

	local function buffer(ft)
		local buf = vim.api.nvim_create_buf(true, false)
		table.insert(bufs, buf)
		if ft then
			vim.bo[buf].filetype = ft
		end
		return buf
	end

	-- The buffer-local mapping of lhs in buf, or nil (global ones don't count).
	local function local_map(buf, lhs, mode)
		return vim.api.nvim_buf_call(buf, function()
			local m = vim.fn.maparg(lhs, mode or "n", false, true)
			return m.buffer == 1 and m or nil
		end)
	end

	local function global_map(lhs, mode)
		for _, m in ipairs(vim.api.nvim_get_keymap(mode or "n")) do
			if m.lhs == lhs then
				return m
			end
		end
	end

	local function desc_in(buf, lhs, mode)
		local m = local_map(buf, lhs, mode)
		return m and m.desc
	end

	-- Type lhs in buf the way a user would and run everything it triggers.
	local function press(buf, lhs)
		vim.api.nvim_set_current_buf(buf)
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, true, true), "mx", false)
	end

	-- Register plugins (local directories, so nothing is cloned) and their triggers.
	local function register(...)
		local specs = {}
		for i, spec in ipairs({ ... }) do
			local dir = vim.fn.tempname()
			vim.fn.mkdir(dir, "p")
			specs[i] = vim.tbl_extend("force", { dir = dir }, spec)
		end
		state.init({ plugins = specs })
		local out = {}
		for i, spec in ipairs(specs) do
			out[i] = state.get_plugins()[state.derive_name(spec)]
			table.insert(plugins, out[i])
			loader.enable(out[i])
		end
		return unpack(out)
	end

	local function map_global(lhs, rhs, opts)
		vim.keymap.set("n", lhs, rhs, opts)
		table.insert(globals, lhs)
	end

	before_each(function()
		H.reset()
		bufs, plugins, globals, notes = {}, {}, {}, {}
		_G.FTK = {}
		vim.notify = function(msg)
			table.insert(notes, msg)
		end
	end)

	after_each(function()
		vim.notify = notify
		for _, p in ipairs(plugins) do
			loader.remove_triggers(p)
		end
		for _, lhs in ipairs(globals) do
			pcall(vim.keymap.del, "n", lhs)
		end
		vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(true, false))
		for _, buf in ipairs(bufs) do
			pcall(vim.api.nvim_buf_delete, buf, { force = true })
		end
		_G.FTK = nil
	end)

	describe("per-key ft in a plugin's keys", function()
		it("scopes only the entry that has ft; its siblings stay global", function()
			local early = buffer("lua")
			register({
				"u/one.nvim",
				keys = {
					{ "<F2>", "<Nop>", ft = "lua", desc = "scoped" },
					{ "<F3>", "<Nop>", desc = "everywhere" },
				},
			})
			local late, other = buffer("lua"), buffer("python")

			assert.equals("scoped", desc_in(early, "<F2>"), "already open buffer")
			assert.equals("scoped", desc_in(late, "<F2>"), "buffer opened later")
			assert.is_nil(local_map(other, "<F2>"))
			assert.is_nil(global_map("<F2>"))
			assert.equals("everywhere", global_map("<F3>").desc)
		end)

		it("does not load the plugin when the filetype opens, only when the key is pressed", function()
			local p = register({
				"u/press.nvim",
				keys = { { "<F2>", "<cmd>lua FTK.ran = (FTK.ran or 0) + 1<cr>", ft = { "lua", "vim" } } },
			})
			local lua, vim_buf, other = buffer("lua"), buffer("vim"), buffer("python")
			assert.equals("installed", p.status)

			press(other, "<F2>")
			assert.equals("installed", p.status, "the key does nothing in another filetype")

			press(lua, "<F2>")
			assert.equals("loaded", p.status)
			assert.equals(1, _G.FTK.ran, "the first press must also run the mapping")

			press(vim_buf, "<F2>")
			press(buffer("lua"), "<F2>")
			assert.equals(3, _G.FTK.ran, "the real mapping is bound in open and later buffers")
			assert.is_nil(local_map(other, "<F2>"))
			assert.is_nil(global_map("<F2>"))
		end)

		it("binds the real mapping only in matching buffers when something else loads the plugin", function()
			local p = register({ "u/other.nvim", cmd = "FtkOther", keys = { { "<F2>", "<Nop>", ft = "lua", desc = "d" } } })
			local lua, other = buffer("lua"), buffer("python")
			loader.load(p.name)
			assert.equals("<Nop>", local_map(lua, "<F2>").rhs)
			assert.is_nil(local_map(other, "<F2>"))
			assert.is_nil(global_map("<F2>"))
		end)

		it("works for a plugin that is not lazy", function()
			local p = register({ "u/eager.nvim", lazy = false, keys = { { "<F2>", "<Nop>", ft = "lua" } } })
			assert.equals("loaded", p.status)
			assert.is_not_nil(local_map(buffer("lua"), "<F2>"))
			assert.is_nil(global_map("<F2>"))
		end)

		it("supports function and expr right-hand sides", function()
			register({
				"u/expr.nvim",
				keys = {
					{
						"<F2>",
						function()
							_G.FTK.fn = (_G.FTK.fn or 0) + 1
						end,
						ft = "lua",
					},
					{
						"<F3>",
						function()
							return "ihello<Esc>"
						end,
						expr = true,
						ft = "lua",
					},
				},
			})
			local lua = buffer("lua")
			assert.equals(0, local_map(lua, "<F3>").expr, "the placeholder itself is never expr")
			press(lua, "<F2>")
			press(lua, "<F2>")
			assert.equals(2, _G.FTK.fn)
			assert.equals(1, local_map(lua, "<F3>").expr)
			press(lua, "<F3>")
			assert.same({ "hello" }, vim.api.nvim_buf_get_lines(lua, 0, -1, false))
		end)

		it("supports a bare key whose plugin defines the real mapping", function()
			local p = register({
				"u/bare.nvim",
				keys = { { "<F2>", ft = "lua" } },
				config = function()
					map_global("<F2>", function()
						_G.FTK.bare = true
					end)
				end,
			})
			local lua = buffer("lua")
			press(buffer("python"), "<F2>")
			assert.equals("installed", p.status)
			press(lua, "<F2>")
			assert.equals("loaded", p.status)
			assert.is_true(_G.FTK.bare)
			assert.same({}, notes)
		end)

		it("binds every listed mode", function()
			register({ "u/modes.nvim", keys = { { "<F2>", "<Nop>", mode = { "n", "v", "i" }, ft = "lua" } } })
			local lua = buffer("lua")
			for _, mode in ipairs({ "n", "x", "s", "i" }) do
				assert.is_not_nil(local_map(lua, "<F2>", mode), mode)
			end
			assert.is_nil(local_map(lua, "<F2>", "o"))
			vim.bo[lua].filetype = "python"
			for _, mode in ipairs({ "n", "x", "s", "i" }) do
				assert.is_nil(local_map(lua, "<F2>", mode), mode)
			end
		end)

		it("lets one plugin map the same key differently per filetype", function()
			register({
				"u/same.nvim",
				keys = {
					{ "<F2>", "<cmd>lua FTK.hit = 'lua'<cr>", ft = "lua" },
					{ "<F2>", "<cmd>lua FTK.hit = 'python'<cr>", ft = "python" },
					{ "<F2>", "<cmd>lua FTK.hit = 'global'<cr>" },
				},
			})
			local lua, python, text = buffer("lua"), buffer("python"), buffer("text")
			-- Twice: through the placeholder of the first press, then for real.
			for _ = 1, 2 do
				for buf, want in pairs({ [lua] = "lua", [python] = "python", [text] = "global" }) do
					_G.FTK.hit = nil
					press(buf, "<F2>")
					assert.equals(want, _G.FTK.hit)
				end
			end
		end)

		it("prefers the key's ft over the plugin's ft, which still decides loading", function()
			local p = register({
				"u/both.nvim",
				ft = "python",
				keys = { { "<F2>", "<Nop>", ft = "lua" }, { "<F3>", "<Nop>" } },
			})
			local lua = buffer("lua")
			assert.equals("installed", p.status, "a key's ft never loads the plugin")
			assert.is_not_nil(local_map(lua, "<F2>"))
			assert.is_nil(local_map(lua, "<F3>"))

			local python = buffer("python")
			assert.equals("loaded", p.status, "the plugin's ft does")
			assert.is_nil(local_map(python, "<F2>"))
			assert.is_not_nil(local_map(python, "<F3>"), "a key without ft inherits the plugin's")
			assert.is_not_nil(local_map(lua, "<F2>"))
			assert.is_nil(global_map("<F2>"))
			assert.is_nil(global_map("<F3>"))
		end)

		it("disabling the plugin removes its keys and leaves a global mapping of the same key", function()
			map_global("<F2>", "<Nop>", { desc = "mine" })
			local p = register({ "u/gone.nvim", keys = { { "<F2>", "<Nop>", ft = "lua", desc = "plugin" } } })
			local lua = buffer("lua")
			assert.equals("plugin", desc_in(lua, "<F2>"))

			loader.remove_triggers(p)
			assert.is_nil(local_map(lua, "<F2>"))
			assert.is_nil(local_map(buffer("lua"), "<F2>"), "no watcher may be left behind")
			assert.equals("mine", global_map("<F2>").desc)

			loader.enable(p)
			assert.equals("plugin", desc_in(lua, "<F2>"), "enabling it again brings the key back")
		end)

		it("removing one plugin uncovers another plugin's mapping of the same key", function()
			local _, b = register(
				{ "u/a.nvim", keys = { { "<F2>", "<Nop>", ft = "lua", desc = "a" } } },
				{ "u/b.nvim", keys = { { "<F2>", "<Nop>", ft = "lua", desc = "b" } } }
			)
			local lua = buffer("lua")
			assert.equals("b", desc_in(lua, "<F2>"), "the last one registered wins")
			loader.remove_triggers(b)
			assert.equals("a", desc_in(lua, "<F2>"))
			assert.equals("a", desc_in(buffer("lua"), "<F2>"))
		end)

		it("removing a plugin keeps a mapping the user has since put on the key in that buffer", function()
			local p = register({ "u/user.nvim", keys = { { "<F2>", "<Nop>", ft = "lua" } } })
			local lua = buffer("lua")
			vim.keymap.set("n", "<F2>", "<Nop>", { buffer = lua, desc = "user" })
			loader.remove_triggers(p)
			assert.equals("user", desc_in(lua, "<F2>"))
		end)
	end)

	describe("when a buffer's filetype changes", function()
		it("removes, swaps and restores keys, also for a plugin-level ft", function()
			register(
				{
					"u/change.nvim",
					keys = {
						{ "<F2>", "<Nop>", ft = "lua", desc = "lua" },
						{ "<F2>", "<Nop>", ft = "python", desc = "python" },
					},
				},
				{ "u/level.nvim", lazy = false, ft = "lua", keys = { { "<F3>", "<Nop>" } } }
			)
			local buf = buffer("lua")
			assert.equals("lua", desc_in(buf, "<F2>"))
			assert.is_not_nil(local_map(buf, "<F3>"))

			vim.bo[buf].filetype = "python"
			assert.equals("python", desc_in(buf, "<F2>"))
			assert.is_nil(local_map(buf, "<F3>"))

			vim.bo[buf].filetype = "text"
			assert.is_nil(local_map(buf, "<F2>"))

			vim.bo[buf].filetype = "lua"
			assert.equals("lua", desc_in(buf, "<F2>"))
			vim.bo[buf].filetype = ""
			assert.is_nil(local_map(buf, "<F2>"))
			assert.is_nil(local_map(buf, "<F3>"))
		end)

		it("keeps a buffer-local mapping that somebody else put on the key", function()
			register({ "u/keep.nvim", keys = { { "<F2>", "<Nop>", ft = "lua" } } })
			local buf = buffer("lua")
			vim.keymap.set("n", "<F2>", "<Nop>", { buffer = buf, desc = "user" })
			vim.bo[buf].filetype = "python"
			assert.equals("user", desc_in(buf, "<F2>"))
		end)
	end)

	describe("map_keys", function()
		-- map_keys() has no counterpart that removes keys, so each test uses its own.
		it("binds a key with ft only in matching buffers, open or opened later", function()
			local early = buffer("ftkone")
			pack.map_keys({
				{ "<F5>", "<Nop>", ft = { "ftkone", "ftktwo" }, desc = "scoped", mode = { "n", "x" } },
				{ "<F6>", "<Nop>", desc = "everywhere" },
			})
			table.insert(globals, "<F6>")
			for _, buf in ipairs({ early, buffer("ftkone"), buffer("ftktwo") }) do
				assert.equals("scoped", desc_in(buf, "<F5>"))
				assert.equals("scoped", desc_in(buf, "<F5>", "x"))
			end
			assert.is_nil(local_map(buffer("text"), "<F5>"))
			assert.is_nil(global_map("<F5>"))
			assert.equals("everywhere", global_map("<F6>").desc)

			vim.bo[early].filetype = "text"
			assert.is_nil(local_map(early, "<F5>"))
			assert.is_nil(local_map(early, "<F5>", "x"))
		end)

		it("passes the options on, including expr and remap", function()
			pack.map_keys({
				{
					"<F5>",
					function()
						return "ityped<Esc>"
					end,
					ft = "ftkexpr",
					expr = true,
				},
				{ "<F6>", "<F5>", ft = "ftkexpr", remap = true, silent = true },
			})
			local buf = buffer("ftkexpr")
			assert.equals(1, local_map(buf, "<F6>").silent)
			press(buf, "<F6>")
			assert.same({ "typed" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
		end)

		it("keeps different mappings of one key per filetype across calls, beside a global one", function()
			map_global("<F7>", "<cmd>lua FTK.hit = 'global'<cr>")
			pack.map_keys({ { "<F7>", "<cmd>lua FTK.hit = 'a'<cr>", ft = "ftka" } })
			pack.map_keys({ { "<F7>", "<cmd>lua FTK.hit = 'b'<cr>", ft = "ftkb" } })
			for ft, want in pairs({ ftka = "a", ftkb = "b", text = "global" }) do
				press(buffer(ft), "<F7>")
				assert.equals(want, _G.FTK.hit)
			end
		end)

		it("replaces an earlier mapping of the same key and filetype", function()
			local buf = buffer("ftkre")
			pack.map_keys({ { "<F7>", "<Nop>", ft = "ftkre", desc = "old", unique = true } })
			pack.map_keys({ { "<F7>", "<Nop>", ft = "ftkre", desc = "new", unique = true } })
			assert.equals("new", desc_in(buf, "<F7>"))
			assert.equals("new", desc_in(buffer("ftkre"), "<F7>"))
			assert.same({}, notes, "a `unique` key must not collide with itself")
		end)

		it("reports a key it cannot map once and still maps the others", function()
			pack.map_keys({
				{ "<F7>", ft = "ftkbad" },
				{ "<F8>", "<Nop>", ft = "ftkbad", mode = "nonsense" },
				{ "<F9>", "<Nop>", ft = "ftkbad" },
			})
			assert.is_not_nil(local_map(buffer("ftkbad"), "<F9>"))
			buffer("ftkbad")
			assert.equals(2, #notes, vim.inspect(notes))
		end)

		it("matches ft like a FileType autocmd pattern", function()
			pack.map_keys({ { "<F7>", "<Nop>", ft = "ftkjs*" }, { "<F8>", "<Nop>", ft = "ftkx,ftky" } })
			assert.is_not_nil(local_map(buffer("ftkjsreact"), "<F7>"))
			assert.is_nil(local_map(buffer("ftkx"), "<F7>"))
			assert.is_not_nil(local_map(buffer("ftky"), "<F8>"))
		end)
	end)

	describe("setup() running twice", function()
		it("keeps one copy of each key and picks up a changed spec", function()
			local dir = vim.fn.tempname()
			vim.fn.mkdir(dir, "p")
			local function setup(keys)
				pack.setup({ performance = { vim_loader = false }, plugins = { { "u/twice.nvim", dir = dir, keys = keys } } })
				pack.map_keys({ { "<F10>", "<cmd>lua FTK.n = (FTK.n or 0) + 1<cr>", ft = "ftktwice" } })
			end
			local buf = buffer("ftktwice")
			setup({ { "<F2>", "<Nop>", ft = "ftktwice" }, { "<F3>", "<Nop>", ft = "ftktwice", desc = "old" } })
			setup({ { "<F3>", "<Nop>", ft = "ftktwice", desc = "new" } })
			table.insert(plugins, state.get_plugins()["twice.nvim"])

			for _, b in ipairs({ buf, buffer("ftktwice") }) do
				assert.is_nil(local_map(b, "<F2>"), "dropped from the spec")
				assert.equals("new", desc_in(b, "<F3>"))
				_G.FTK.n = 0
				press(b, "<F10>")
				assert.equals(1, _G.FTK.n)
			end
		end)
	end)
end)
