-- Sandbox for specs that need REAL vim.pack: each start() runs its own Neovim with
-- local upstreams. A fake native cannot show these failures, they come from the
-- lockfile cache native keeps private for the whole session. setup() makes a new
-- sandbox and sets H.sb, H.up (upstreams), H.opt (opt dir), H.lock (lock entries).
local uv = vim.uv
local root = vim.fn.getcwd()
local H = {}

-- Runs in the child. SPEC = { plugins, use_git, native_first, auto_restart, check, import, own }
-- import: plugins an import file adds with vim.pack.add, before the others are known.
-- own: { name, order } a local (dir=) plugin inside the opt dir, order = "spec" |
-- "later" (pack.add after setup) | "again" (a second setup).
-- auto_restart: pretend a UI is attached and count restarts instead of doing them.
-- check: run the outdated check once everything is installed.
local CHILD = [[
local spec = vim.json.decode(vim.env.SPEC)
local out = { notes = {}, plugins = {}, restarts = 0 }
vim.notify = function(msg) out.notes[#out.notes + 1] = tostring(msg) end
vim.opt.rtp:prepend(vim.env.PACK_ROOT)
local real = vim.pack
if spec.native_first then
  local list = vim.tbl_map(function(n) return { src = vim.env.UP .. "/" .. n, name = n } end, spec.plugins)
  out.first_ok = pcall(real.add, list, { confirm = false })
end
if spec.auto_restart then
  vim.api.nvim_list_uis = function() return { {} } end
  require("pack.restart")._native.run = function()
    out.restarts = out.restarts + 1
    out.restarted_for = vim.env.PACK_NVIM_RESTARTED_FOR
  end
end
local function setup(own)
  local plugins = vim.tbl_map(function(n) return { vim.env.UP .. "/" .. n, name = n } end, spec.plugins)
  if spec.import then table.insert(plugins, 1, { import = "plugins" }) end
  if own then plugins[#plugins + 1] = own end
  require("pack").setup({
    use_git = spec.use_git,
    auto_restart = spec.auto_restart,
    ui = { auto_open = false },
    plugins = plugins,
  })
end
local own = spec.own and { "me/" .. spec.own.name, dir = vim.fn.stdpath("data") .. "/site/pack/core/opt/" .. spec.own.name }
setup(spec.own and spec.own.order == "spec" and own or nil)
if spec.own and spec.own.order == "later" then require("pack").add(own) end
if spec.own and spec.own.order == "again" then setup(own) end
local quiet = 0
local function poll()
  local busy = require("pack.job").is_busy() or require("pack.async").is_busy()
  quiet = busy and 0 or quiet + 1
  if quiet < (spec.auto_restart and 20 or 4) then return vim.defer_fn(poll, 25) end
  if spec.check then
    spec.check, quiet = nil, 0
    require("pack.async").check_all_outdated()
    return vim.defer_fn(poll, 25)
  end
  out.behind = {}
  for name, p in pairs(require("pack.state").get_plugins()) do
    out.plugins[name] = { status = p.status, ran = vim.g["ran_" .. name] == 1 }
    out.behind[name] = p.behind
  end
  local f = assert(io.open(vim.env.RESULT, "w"))
  f:write(vim.json.encode(out))
  f:close()
  vim.cmd("qa!")
end
vim.api.nvim_create_autocmd("VimEnter", { callback = function() vim.defer_fn(poll, 25) end })
]]

function H.run(cmd, o)
	local res = vim.system(cmd, vim.tbl_extend("force", { text = true, env = H.env, clear_env = true }, o or {})):wait()
	assert(res.code == 0, table.concat(cmd, " ") .. "\n" .. (res.stderr or ""))
	return vim.trim(res.stdout)
end

function H.write(path, text)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	local f = assert(io.open(path, "w"))
	f:write(text)
	f:close()
end

function H.upstream(name)
	local dir = H.up .. "/" .. name
	H.write(dir .. "/plugin/" .. name .. ".lua", ("vim.g.ran_%s = 1\n"):format(name))
	H.run({ "git", "init", "-q", "-b", "main", dir })
	H.run({ "git", "-C", dir, "add", "-A" })
	H.run({ "git", "-C", dir, "commit", "-q", "-m", "one" })
	return H.run({ "git", "-C", dir, "rev-parse", "HEAD" })
end

function H.age(dir)
	local old = os.time() - 3600
	for name in vim.fs.dir(dir, { depth = math.huge }) do
		uv.fs_utime(dir .. "/" .. name, old, old)
	end
	uv.fs_utime(dir, old, old)
end

function H.healthy(name)
	local rev = H.upstream(name)
	H.run({ "git", "clone", "-q", H.up .. "/" .. name, H.opt .. "/" .. name })
	H.lock[name] = { src = H.up .. "/" .. name, rev = rev }
end

function H.broken(name)
	local rev = H.upstream(name)
	H.run({ "git", "init", "-q", "-b", "main", H.opt .. "/" .. name })
	H.run({ "git", "-C", H.opt .. "/" .. name, "remote", "add", "origin", H.up .. "/" .. name })
	H.age(H.opt .. "/" .. name)
	return rev
end

-- Outdated-check results stored by an earlier session.
function H.store()
	local f = io.open(H.sb .. "/state/nvim/nvim-pack-outdated.json")
	local data = f and vim.json.decode(f:read("*a")) or { plugins = {} }
	if f then
		f:close()
	end
	return data.plugins
end

-- Directories `git fetch` ran in, over all starts.
function H.fetched()
	return vim.fn.filereadable(H.sb .. "/fetches") == 1 and vim.fn.readfile(H.sb .. "/fetches") or {}
end

function H.start(spec)
	H.write(H.sb .. "/config/nvim/init.lua", CHILD)
	if spec.import then
		local list = vim.tbl_map(function(n)
			return ("{ src = %q, name = %q }"):format(H.up .. "/" .. n, n)
		end, spec.import)
		H.write(
			H.sb .. "/config/nvim/lua/plugins/a.lua",
			("vim.pack.add({ %s })\nreturn {}\n"):format(table.concat(list, ", "))
		)
	end
	H.write(H.sb .. "/config/nvim/nvim-pack-lock.json", vim.json.encode({ plugins = H.lock }))
	local result = H.sb .. "/result.json"
	os.remove(result)
	local child_env = vim.tbl_extend("force", H.env, {
		SPEC = vim.json.encode(spec),
		RESULT = result,
		PACK_NVIM_RESTARTED_FOR = spec.restarted_for,
	})
	local res = vim.system({ vim.v.progpath, "--headless" }, {
		env = child_env,
		clear_env = true,
		text = true,
		timeout = 30000,
	}):wait()
	local f = assert(io.open(result), "no result: " .. (res.stderr or "") .. (res.stdout or ""))
	local out = vim.json.decode(f:read("*a"))
	f:close()
	out.text = table.concat(out.notes, "\n")
	return out
end

function H.assert_loaded(out, ...)
	for _, name in ipairs({ ... }) do
		assert.same({ status = "loaded", ran = true }, out.plugins[name], name .. "\n" .. out.text)
		assert.is_truthy(uv.fs_stat(H.opt .. "/" .. name .. "/plugin"), name)
	end
end

function H.setup()
	H.sb = uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/native-" .. uv.hrtime()
	H.up, H.opt, H.lock = H.sb .. "/up", H.sb .. "/data/nvim/site/pack/core/opt", {}
	for _, dir in ipairs({ H.up, H.opt, H.sb .. "/home", H.sb .. "/config/nvim", H.sb .. "/state", H.sb .. "/cache" }) do
		vim.fn.mkdir(dir, "p")
	end
	H.env = {
		PATH = H.sb .. "/bin:" .. vim.env.PATH,
		VIMRUNTIME = vim.env.VIMRUNTIME,
		TMPDIR = vim.env.TMPDIR,
		HOME = H.sb .. "/home",
		XDG_DATA_HOME = H.sb .. "/data",
		XDG_CONFIG_HOME = H.sb .. "/config",
		XDG_STATE_HOME = H.sb .. "/state",
		XDG_CACHE_HOME = H.sb .. "/cache",
		PACK_ROOT = root,
		UP = H.up,
		GIT_CONFIG_NOSYSTEM = "1",
		GIT_CONFIG_GLOBAL = "/dev/null",
		GIT_AUTHOR_NAME = "t",
		GIT_AUTHOR_EMAIL = "t@t",
		GIT_COMMITTER_NAME = "t",
		GIT_COMMITTER_EMAIL = "t@t",
	}
	local shim = '#!/bin/sh\n[ "$1" = fetch ] && basename "$PWD" >> "%s"\nexec "%s" "$@"\n'
	H.write(H.sb .. "/bin/git", shim:format(H.sb .. "/fetches", vim.fn.exepath("git")))
	assert(uv.fs_chmod(H.sb .. "/bin/git", 493))
	-- A clone counts as running when ANY `git clone` on the machine has its directory
	-- name. Specs run in parallel and share names, so show only this sandbox's.
	local ps = '#!/bin/sh\necho COMMAND\n"%s" "$@" | grep -F -- "%s"\nexit 0\n'
	H.write(H.sb .. "/bin/ps", ps:format(vim.fn.exepath("ps"), H.sb))
	assert(uv.fs_chmod(H.sb .. "/bin/ps", 493))
end

function H.clean()
	vim.fn.delete(H.sb, "rf")
end

return H
