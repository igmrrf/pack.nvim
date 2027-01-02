-- Keymaps that exist only in buffers of certain filetypes. Used for `ft` on a
-- plugin or on one of its `keys` entries (loader/keys.lua) and by map_keys().
--
-- Every key is registered here under an owner (a plugin, or map_keys), and this
-- module keeps the buffer-local mappings in step with it: when a key is bound or
-- its owner cleared, and when a buffer's filetype changes. If several bindings
-- claim the same key in a buffer, the one registered last wins.
local M = {}

-- Registration order. Each: { owner, ft, slot, mode, lhs, entry }, where `slot`
-- identifies mode + key and `entry` holds what all bindings of one key share.
local bindings = {}

-- bufnr -> slot -> the mapping we made there, as Neovim reports it.
local applied = {}

-- Modes that stand for several. Split up, so that keys that overlap in only some
-- of them (one "v", one "x") can be told apart.
local MODES = { [""] = { "n", "x", "s", "o" }, v = { "x", "s" }, ["!"] = { "i", "c" }, ["!a"] = { "ia", "ca" } }

-- Normalize an `ft` value ("lua" or {"lua", "markdown"}) to a list, or nil when
-- it names no filetype.
function M.normalize(ft)
	local list = vim.tbl_filter(function(f)
		return type(f) == "string" and f ~= ""
	end, type(ft) == "table" and ft or { ft })
	return #list > 0 and list or nil
end

local function raw_keys(lhs)
	return vim.api.nvim_replace_termcodes(lhs, true, true, true)
end

-- Same rules as the pattern of a FileType autocmd ("java*", "c,cpp").
local regexes = {}
local function ft_matches(pattern, ft)
	if ft == "" or pattern == ft then
		return ft ~= ""
	end
	if not pattern:find("[*?%[{,\\]") then
		return false
	end
	if regexes[pattern] == nil then
		local ok, regex = pcall(function()
			return vim.regex(vim.fn.glob2regpat("{" .. pattern .. "}"))
		end)
		regexes[pattern] = ok and regex or false
	end
	return regexes[pattern] and regexes[pattern]:match_str(ft) ~= nil
end

-- The buffer-local mapping of `raw` in `buf` (never a global one), or nil.
local function find_map(buf, mode, raw)
	for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
		if map.lhsraw == raw or map.lhsrawalt == raw then
			return map
		end
	end
end

-- Remove our mapping for `slot`. Returns whether it was still there: a mapping
-- that somebody has since put on the same key is theirs, and stays.
local function unmap(buf, slot)
	local ours = applied[buf] and applied[buf][slot]
	if not ours then
		return false
	end
	applied[buf][slot] = nil
	local current = find_map(buf, ours.mode, ours.raw)
	if not vim.deep_equal(current, ours.map) then
		return false
	end
	return (pcall(vim.keymap.del, ours.mode, current.lhs, { buffer = buf }))
end

local function map(buf, b)
	local opts = vim.tbl_extend("force", b.entry.opts, { buffer = buf })
	local ok, err = pcall(vim.keymap.set, b.mode, b.lhs, b.entry.rhs, opts)
	if not ok then
		-- Once per key, not in every buffer that is opened.
		if not b.entry.failed then
			b.entry.failed = true
			vim.notify(("pack: cannot map '%s' for filetype '%s': %s"):format(b.lhs, b.ft, err), vim.log.levels.WARN)
		end
		return
	end
	if not applied[buf] then
		for old in pairs(applied) do
			if not vim.api.nvim_buf_is_valid(old) then
				applied[old] = nil
			end
		end
		applied[buf] = {}
	end
	local raw = raw_keys(b.lhs)
	applied[buf][b.slot] = { mode = b.mode, raw = raw, map = find_map(buf, b.mode, raw) }
end

-- Bring `slots` (a set) in `buf` in line with the bindings for the filetypes
-- `fts`. With only_ours, a key is only touched where our mapping is in place.
local function refresh(buf, slots, fts, only_ours)
	local winners = {}
	for _, b in ipairs(bindings) do
		if slots[b.slot] and (ft_matches(b.ft, fts[1]) or ft_matches(b.ft, fts[2] or "")) then
			winners[b.slot] = b
		end
	end
	for slot in pairs(slots) do
		if not unmap(buf, slot) and only_ours then
			winners[slot] = nil
		end
	end
	for _, b in pairs(winners) do
		map(buf, b)
	end
end

local function drop(condition)
	local dropped, kept = {}, {}
	for _, b in ipairs(bindings) do
		if condition(b) then
			dropped[b.slot] = true
		else
			table.insert(kept, b)
		end
	end
	bindings = kept
	return dropped
end

-- Map the owner's keys in buffers that get a matching filetype from now on, and
-- unmap them in buffers that lose it. Call once per owner; `group` is the name of
-- the augroup, which is recreated.
function M.watch(owner, group)
	vim.api.nvim_create_autocmd("FileType", {
		group = vim.api.nvim_create_augroup(group, { clear = true }),
		callback = function(args)
			local slots = {}
			for _, b in ipairs(bindings) do
				if b.owner == owner then
					slots[b.slot] = true
				end
			end
			-- They differ after a manual `:doautocmd FileType x`.
			refresh(args.buf, slots, { vim.bo[args.buf].filetype, args.match })
		end,
	})
end

-- Map lhs to rhs in every open buffer whose filetype is in `fts`, and register it
-- for M.watch. Replaces what the owner had on the same key for the same filetype.
function M.bind(owner, fts, modes, lhs, rhs, opts)
	if type(lhs) ~= "string" or rhs == nil then
		vim.notify("pack: skipping a keymap without a key or without a mapping: " .. vim.inspect(lhs), vim.log.levels.WARN)
		return
	end
	opts = vim.tbl_extend("force", opts, {})
	opts.buf, opts.buffer = nil, nil
	local entry = { rhs = rhs, opts = opts }

	local slots = {}
	for _, listed in ipairs(type(modes) == "table" and modes or { modes }) do
		for _, mode in ipairs(MODES[listed] or { listed }) do
			slots[mode .. " " .. raw_keys(lhs)] = mode
		end
	end
	drop(function(b)
		return b.owner == owner and slots[b.slot] and vim.list_contains(fts, b.ft)
	end)
	for _, ft in ipairs(fts) do
		for slot, mode in pairs(slots) do
			table.insert(bindings, { owner = owner, ft = ft, slot = slot, mode = mode, lhs = lhs, entry = entry })
		end
	end

	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local buf_ft = vim.bo[buf].filetype
		for _, ft in ipairs(fts) do
			if ft_matches(ft, buf_ft) then
				refresh(buf, slots, { buf_ft })
				break
			end
		end
	end
end

-- Forget the owner's keys and unmap them everywhere. Where another owner has the
-- same key for the buffer's filetype, that mapping takes over.
function M.clear(owner)
	local slots = drop(function(b)
		return b.owner == owner
	end)
	if next(slots) == nil then
		return
	end
	for _, buf in ipairs(vim.tbl_keys(applied)) do
		if vim.api.nvim_buf_is_valid(buf) then
			refresh(buf, slots, { vim.bo[buf].filetype }, true)
		end
	end
end

return M
