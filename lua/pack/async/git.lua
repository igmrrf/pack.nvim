local M = {}

-- Run a git command asynchronously.
function M.git(plugin, args, cwd, max_log_lines, git_timeout, append_log_fn, on_done)
	append_log_fn(plugin, "$ git " .. table.concat(args, " "))
	local cmd = vim.iter({ { "git" }, args }):flatten():totable()

	local accumulated = {}
	local line_buffer = ""
	local safe_append = vim.schedule_wrap(append_log_fn)

	local function handle_chunk(data)
		if not data then
			return
		end
		table.insert(accumulated, data)
		line_buffer = line_buffer .. data
		while true do
			local pos = line_buffer:find("[\r\n]")
			if not pos then
				break
			end
			local line = line_buffer:sub(1, pos - 1)
			line_buffer = line_buffer:sub(pos + 1)
			if line ~= "" then
				safe_append(plugin, line)
			end
		end
	end

	local ok, err = pcall(vim.system, cmd, {
		cwd = cwd,
		text = true,
		timeout = git_timeout,
		stdout = function(_, data)
			handle_chunk(data)
		end,
		stderr = function(_, data)
			handle_chunk(data)
		end,
	}, function(res)
		vim.schedule(function()
			if line_buffer ~= "" then
				safe_append(plugin, line_buffer)
				line_buffer = ""
			end
			local combined_out = table.concat(accumulated)
			on_done(res.code, combined_out)
		end)
	end)
	if not ok then
		safe_append(plugin, "failed to spawn git: " .. tostring(err))
		vim.schedule(function()
			on_done(-1, "")
		end)
	end
end

function M.parse_behind_count(output)
	if type(output) ~= "string" then
		return nil
	end
	local digits = output:match("^%s*(%d+)%s*$")
	return digits and tonumber(digits) or nil
end

function M.parse_revision_pair(output)
	if type(output) ~= "string" then
		return nil, nil
	end
	local lines = {}
	for line in output:gmatch("([^\r\n]+)") do
		table.insert(lines, line)
	end
	return lines[1], lines[2]
end

function M.parse_upstream_branch_name(output)
	if type(output) ~= "string" then
		return nil
	end
	local trimmed = vim.trim(output)
	if trimmed == "" then
		return nil
	end
	return trimmed:match("^[^/]-/(.+)$") or trimmed
end

function M.parse_pending_commits(output)
	if type(output) ~= "string" or output == "" then
		return {}
	end
	return vim.iter(output:gmatch("([^\r\n]+)")):totable()
end

-- Pinned to a revision: nothing upstream can make it "outdated". A `branch`
-- wins over the other fields, as in upstream_ref.
function M.is_pinned(plugin)
	return not plugin.branch and (plugin.tag or plugin.commit or plugin.version or plugin.sem_version) ~= nil
end

local THROTTLE_PATTERNS = { "error: 429", "http 429", "too many requests", "rate limit", "throttl" }

-- Whether failed git output says the server is throttling us. Quoted text, URLs
-- and ref updates are dropped first: a repository or branch may be named that.
function M.is_throttled(output)
	if type(output) ~= "string" then
		return false
	end
	local text = output:lower():gsub("'[^'\n]*'", ""):gsub("%a[%w+.-]*://%S+", ""):gsub("[^\n]* %-> [^\n]*", "")
	return vim.iter(THROTTLE_PATTERNS):any(function(p)
		return text:find(p, 1, true) ~= nil
	end)
end

function M.read_file(path)
	local fd = vim.uv.fs_open(path, "r", 0)
	if not fd then
		return nil
	end
	local st = vim.uv.fs_fstat(fd)
	local data = st and vim.uv.fs_read(fd, st.size, 0)
	vim.uv.fs_close(fd)
	return data
end

-- Commit `ref` ("HEAD", "refs/...") points at in the worktree `dir`, read from
-- the repository files so it costs no git process. Follows symbolic refs,
-- packed refs and `.git` files; nil when it cannot be resolved this way.
function M.rev_of(dir, ref)
	if type(dir) ~= "string" or dir == "" then
		return nil
	end
	-- Plain concatenation, not joinpath: this runs for every plugin at once.
	local gitdir = dir .. "/.git"
	local common = gitdir
	local content = M.read_file(gitdir .. "/" .. ref)
	if not content then
		-- Not in the usual place: `.git` may be a file pointing elsewhere (a
		-- worktree or submodule), whose shared refs live in `commondir`.
		local link = (M.read_file(gitdir) or ""):match("^gitdir: ([^\r\n]+)")
		if link then
			gitdir = link:match("^/") and link or (dir .. "/" .. link)
			local shared = vim.trim(M.read_file(gitdir .. "/commondir") or "")
			common = shared == "" and gitdir or shared:match("^/") and shared or (gitdir .. "/" .. shared)
		end
	end
	for _ = 1, 5 do
		content = content or M.read_file(gitdir .. "/" .. ref) or M.read_file(common .. "/" .. ref)
		if not content then
			local packed = "\n" .. (M.read_file(common .. "/packed-refs") or "")
			return packed:match("\n(%x+) " .. vim.pesc(ref) .. "[\r\n]")
		end
		local target = content:match("^ref: ([^\r\n]+)")
		if not target then
			return content:match("^(%x+)%s*$")
		end
		ref, content = target, nil
	end
end

-- Identifies the last successful `git fetch` in `dir`, or nil. Every fetch starts by
-- emptying FETCH_HEAD and fills it only once upstream has answered, so a changed
-- value proves that one succeeded meanwhile.
function M.fetch_mark(dir)
	local st = vim.uv.fs_stat((dir or "") .. "/.git/FETCH_HEAD")
	return st and st.size > 0 and ("%d:%d.%d"):format(st.ino, st.mtime.sec, st.mtime.nsec) or nil
end

-- True when `plugin` sits exactly on the upstream commit last fetched.
function M.at_upstream(plugin)
	local head = M.rev_of(plugin.dir, "HEAD")
	local ref = "refs/remotes/origin/" .. (plugin.branch or "HEAD")
	return head ~= nil and head == M.rev_of(plugin.dir, ref)
end

function M.upstream_ref(plugin, dir, git_fn, cb)
	if plugin.branch then
		return cb("origin/" .. plugin.branch)
	end
	if M.is_pinned(plugin) then
		return cb(nil)
	end
	git_fn(plugin, { "symbolic-ref", "--short", "refs/remotes/origin/HEAD" }, dir, function(code, out)
		if code == 0 then
			local ref = vim.trim(out or "")
			if ref ~= "" then
				return cb(ref)
			end
		end
		cb(nil)
	end)
end

return M
