-- Decide whether a directory in native's opt dir is a broken clone: a `.git`
-- directory whose HEAD resolves to no commit (an install that was killed, or
-- one damaged by a crash).
--
-- check(dir, deep) -> verdict, reason
--   "ok"       HEAD resolves, as far as the files show
--   "not_git"  no `.git` here
--   "broken"   HEAD certainly resolves to no commit
--   "empty"    a finished clone of an upstream that has no commits yet
--   "unknown"  cannot tell; callers must leave the directory alone
--
-- The quick check only reads a few small files. git runs only for a clone that
-- already looks broken, and must then agree: it can read the repository, and
-- `rev-parse --verify` exits with 1, "no such commit". Every other failure (no
-- git, permissions, ownership, timeout) is "unknown". deep=true asks git about any clone, and also reports
-- what else would make native vim.pack fail on a directory without a lock entry.
local M = {}

local uv = vim.uv

local function join(...)
	return vim.fs.joinpath(...)
end

-- Contents, or nil + whether the file certainly does not exist (as opposed to
-- being unreadable or a dangling link).
local function read(path)
	local fd, _, code = uv.fs_open(path, "r", 0)
	if not fd then
		return nil, code == "ENOENT" and uv.fs_lstat(path) == nil
	end
	local stat = uv.fs_fstat(fd)
	local data = stat and uv.fs_read(fd, stat.size, 0)
	uv.fs_close(fd)
	return data, false
end

-- Entry names of a directory; nil when it cannot be listed ({} when absent).
function M.list(dir)
	local handle, _, code = uv.fs_scandir(dir)
	if not handle then
		return code == "ENOENT" and uv.fs_lstat(dir) == nil and {} or nil
	end
	local names = {}
	while true do
		local name = uv.fs_scandir_next(handle)
		if not name then
			return names
		end
		names[#names + 1] = name
	end
end

-- Does anything besides `.git` live in the worktree? nil = cannot tell.
function M.has_files(dir)
	local names = M.list(dir)
	return names and #names > (vim.tbl_contains(names, ".git") and 1 or 0)
end

-- Could `.git` hold work of the user's own (a local branch, a stash, commits only
-- the reflog knows, staged files)? git clone creates these only when it is done.
function M.has_local_work(dir)
	local git = join(dir, ".git")
	local heads = M.list(join(git, "refs", "heads"))
	local packed, absent = read(join(git, "packed-refs"))
	return not heads
		or #heads > 0
		or uv.fs_lstat(join(git, "refs", "stash")) ~= nil
		or uv.fs_lstat(join(git, "logs", "HEAD")) ~= nil
		or uv.fs_lstat(join(git, "index")) ~= nil
		or (not packed and not absent)
		or (packed ~= nil and (packed:find(" refs/heads/", 1, true) or packed:find(" refs/stash", 1, true)) ~= nil)
end

-- URL of the origin remote as written in the clone's own config, or nil.
function M.origin(dir)
	local config = read(join(dir, ".git", "config")) or ""
	local section = config:match('%[remote "origin"%]([^%[]*)')
	return section and section:match("\n%s*url = ([^\r\n]+)")
end

-- Does this look like nothing but a `git clone` that never finished? It records
-- origin first and points HEAD at a real branch last; until then HEAD is
-- refs/heads/.invalid (with reftable that is normal). Older versions of git
-- leave HEAD on a branch as `git init` does. There the received data tells: a
-- partial pack, and none of the files that fetch, add or a checkout create.
function M.is_interrupted_clone(dir)
	local git = join(dir, ".git")
	if not M.origin(dir) then
		return false
	elseif vim.trim(read(join(git, "HEAD")) or "") == "ref: refs/heads/.invalid" then
		return uv.fs_lstat(join(git, "reftable")) == nil
	elseif M.has_files(dir) ~= false or M.has_local_work(dir) or uv.fs_lstat(join(git, "FETCH_HEAD")) then
		return false
	end
	return vim.iter(M.list(join(git, "objects", "pack")) or {}):any(function(name)
		return vim.startswith(name, "tmp_pack_")
	end)
end

-- sha a ref points at, false when it does not exist, nil when unreadable.
local function resolve_ref(git, ref)
	local loose, absent = read(git .. "/" .. ref)
	if loose and vim.trim(loose) ~= "" then
		return vim.trim(loose)
	elseif not loose and not absent then
		return nil
	end
	local packed, no_packed = read(git .. "/packed-refs")
	if not packed then
		if no_packed then
			return false
		end
		return nil
	end
	for sha, name in packed:gmatch("(%x+) ([^\r\n]+)") do
		if name == ref then
			return sha
		end
	end
	return false
end

-- Is the object there as a loose file, or could it be in a pack? nil = the object
-- store cannot be read (completely, when `thorough`).
local function object_present(git, sha, thorough)
	-- The loose file first: one stat, where listing the packs costs ten times that.
	local loose, _, code = uv.fs_stat(git .. "/objects/" .. sha:sub(1, 2) .. "/" .. sha:sub(3))
	if loose and not thorough then
		return true
	elseif not loose and code ~= "ENOENT" then
		return nil
	end
	local dir = git .. "/objects/pack"
	local packs = M.list(dir)
	if not packs then
		return nil
	end
	local present = loose ~= nil
	for _, name in ipairs(packs) do
		if thorough and not uv.fs_access(join(dir, name), "R") then
			return nil
		end
		present = present or name:sub(-4) == ".idx"
	end
	return present
end

-- Exit code of `git rev-parse ...` (nil when it did not run) + its first error line.
local function rev_parse(git, ...)
	local env = {}
	for k, v in pairs(vim.fn.environ()) do
		if not vim.startswith(k, "GIT_") then
			env[k] = v
		end
	end
	env.LC_ALL, env.GIT_NO_LAZY_FETCH, env.GIT_TERMINAL_PROMPT = "C", "1", "0"
	-- --git-dir: never walk up into a repository the opt dir may live in.
	local cmd = { "git", "--git-dir=" .. git, "rev-parse", ... }
	local ok, res = pcall(function()
		return vim.system(cmd, { env = env, clear_env = true, text = true, timeout = 5000 }):wait()
	end)
	if not ok then
		return nil, "git could not be run"
	elseif res.signal ~= 0 then
		return nil, "git was stopped" -- reported with code 0
	end
	return res.code, vim.split(res.stderr or "", "\n")[1]
end

-- git clone records the branch only at its very end, so a tracked branch in a
-- repository without a single object is a finished clone of an empty upstream.
local function is_empty_upstream(git, ref)
	local branch = ref and ref:match("^refs/heads/(.+)$")
	local config = read(join(git, "config"))
	if not (branch and config and config:find(('[branch "%s"]'):format(branch), 1, true)) then
		return false
	end
	for _, name in ipairs(M.list(join(git, "objects")) or { "??" }) do
		if name ~= "info" and name ~= "pack" then
			return false
		end
	end
	return #(M.list(join(git, "objects", "pack")) or { "?" }) == 0
end

function M.check(dir, deep)
	local git = dir .. "/.git"
	local stat = uv.fs_lstat(git)
	if not stat then
		return "not_git", "it is not a git clone"
	elseif stat.type ~= "directory" then
		return deep and "unknown" or "ok", "its .git is not a directory"
	end

	local head, absent = read(git .. "/HEAD")
	if not head and not absent then
		return "unknown", "its HEAD cannot be read"
	end
	head = vim.trim(head or "")
	local ref = head:match("^ref:%s*(.+)$")
	local sha = head:match("^%x+$") and #head >= 40 and head or nil
	if not ref and not sha then
		return "broken", "HEAD is missing or damaged"
	end

	if ref then
		sha = resolve_ref(git, ref)
	end
	local present = true
	if ref and not sha and uv.fs_lstat(join(git, "reftable")) then
		-- Refs live in binary tables: only an empty worktree is worth asking git.
		present = M.has_files(dir) ~= false
	elseif sha == nil then
		return "unknown", "its refs cannot be read"
	elseif not sha then
		present = false
	elseif sha:match("^%x+$") then -- else a ref that points at another ref
		present = object_present(git, sha, deep)
		if present == nil then
			return "unknown", "its objects cannot be read"
		end
	end
	if present and not deep then
		return "ok"
	end

	local code, err = rev_parse(git, "--verify", "--quiet", "HEAD^{commit}")
	if code == 1 and rev_parse(git, "--is-bare-repository") ~= 0 then
		code = nil -- git fails on everything here, so its 1 says nothing about HEAD
	end
	if code == 0 then
		if deep and not (read(join(git, "config")) or ""):find('[remote "origin"]', 1, true) then
			return "unknown", "it has no origin remote"
		end
		return "ok"
	elseif code ~= 1 then
		return "unknown", err and err ~= "" and err or "git could not check it"
	elseif uv.fs_lstat(join(git, "objects", "info", "alternates")) then
		return "unknown", "it borrows objects from another repository"
	end
	return is_empty_upstream(git, ref) and "empty" or "broken", "HEAD has no commit"
end

return M
