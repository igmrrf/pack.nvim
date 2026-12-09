local pack = require("pack")
local state = require("pack.state")
local loader = require("pack.loader")
local persist = require("pack.persist")

local M = {}

function M.reset()
	if package.loaded["pack.ui"] then
		pcall(require("pack.ui").close)
	end
	if package.loaded["pack.ui.spinner"] then
		pcall(require("pack.ui.spinner").stop_spinner)
	end

	pack._real_native = nil
	local test_opt_dir = vim.fn.tempname() .. "-site-pack-opt"
	vim.fn.mkdir(test_opt_dir, "p")

	if state._set_native_opt_dir_for_testing then
		state._set_native_opt_dir_for_testing(test_opt_dir)
	end

	local fake_native = {
		add = function(specs, opts)
			for _, s in ipairs(specs) do
				local p_dir = test_opt_dir .. "/" .. s.name
				vim.fn.mkdir(p_dir, "p")
				if opts and opts.load then
					opts.load({ spec = s, path = p_dir })
				end
			end
		end,
		update = function(names, opts) end,
		del = function(names) end,
		get = function()
			return {}
		end,
	}
	pack.native_pack = fake_native
	-- pack.setup() reads vim.pack to detect native vim.pack; without this it
	-- would adopt the *real* vim.pack and attempt actual git clones in tests.
	vim.pack = fake_native

	require("pack.job")._reset()
	state.init({ plugins = {} })
	if loader._reset_for_testing then
		loader._reset_for_testing()
	end
	persist._set_path_for_testing(vim.fn.tempname())
	if loader._set_ftdetect_cache_path_for_testing then
		loader._set_ftdetect_cache_path_for_testing(vim.fn.tempname())
	end
end

-- Put `name` into the in-flight phase the dashboard shows as `word`
-- (queued | installing | queued_update | updating | building) through
-- pack.job; the base status is left alone. Returns the job id.
-- "update_building" is an UPDATE job in its build phase: it is shown as
-- "building" too, but (unlike a :Pack build or install build) it is listed
-- on the Updates tab.
local PHASE_OF = {
	queued = { "install", false },
	installing = { "install", true },
	queued_update = { "update", false },
	updating = { "update", true },
	building = { "build", true },
	update_building = { "update", true, "building" },
}

function M.set_phase(name, word)
	local job = require("pack.job")
	job._reset(name)
	local kind, running = PHASE_OF[word][1], PHASE_OF[word][2]
	local id = job.request(kind, { name })
	if running then
		job.start(id, name)
	end
	if PHASE_OF[word][3] then
		job._set_phase(name, PHASE_OF[word][3])
	end
	return id
end

-- Release `name` from whatever job owns it, without running job steps
-- (the test then sets the base status it wants).
function M.clear_phase(name)
	require("pack.job")._reset(name)
end

-- Display word (pack.status) for a plugin name.
function M.shown(name)
	return require("pack.status").display(require("pack.state").get_plugins()[name])
end

return M
