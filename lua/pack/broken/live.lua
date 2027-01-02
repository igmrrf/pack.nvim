-- Could another process still be writing a clone? Quitting Neovim leaves a running
-- `git clone` behind, and on disk it looks exactly like a dead one. Two signals:
-- a visible `git clone` process for that directory, and a recent write. Neither
-- sees a clone that another host or container has stalled for longer than `grace`.
local classify = require("pack.broken.classify")

local M = {}

local uv = vim.uv

-- A clone written to this recently (seconds) may still be in progress even
-- when no process is visible: another host or container can share the data dir.
M.grace = 30

-- Command lines of all running `git clone` processes, or nil when the process
-- list is not available.
function M.running_clones()
	local ok, res = pcall(function()
		return vim.system({ "ps", "-A", "-ww", "-o", "args=" }, { text = true, timeout = 5000 }):wait()
	end)
	if not ok or res.code ~= 0 or res.signal ~= 0 or (res.stdout or "") == "" then
		return nil
	end
	local clones = {}
	for line in res.stdout:gmatch("[^\n]+") do
		if line:match("^%S*git%s") and line:find(" clone ", 1, true) then
			clones[#clones + 1] = line
		end
	end
	return clones
end

-- Seconds since anything in the clone was last written.
local function idle_time(dir)
	local git = vim.fs.joinpath(dir, ".git")
	local packs = vim.fs.joinpath(git, "objects", "pack")
	local paths = { dir, git, git .. "/HEAD", git .. "/config", git .. "/objects", packs }
	for _, name in ipairs(classify.list(packs) or {}) do
		paths[#paths + 1] = vim.fs.joinpath(packs, name)
	end
	local newest = 0
	for _, path in ipairs(paths) do
		local stat = uv.fs_lstat(path)
		newest = math.max(newest, stat and stat.mtime.sec or 0)
	end
	return os.time() - newest
end

-- Why the clone may still be written to by another process, or nil.
function M.reason(name, dir, clones)
	if not clones then
		return "the process list is not available, so git may still be cloning it; if not, delete the directory"
	end
	for _, line in ipairs(clones) do
		-- By directory name, not full path: the path may be spelled differently.
		if (line .. " "):find("/" .. name .. " ", 1, true) then
			return "git is still cloning it; restart Neovim when that is done"
		end
	end
	if idle_time(dir) < M.grace then
		return ("it was written to in the last %d seconds and may still be in use; restart Neovim later"):format(M.grace)
	end
end

return M
