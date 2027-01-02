-- `keys` lazy-load triggers: placeholder mappings that load the plugin on
-- first press, ft-scoped (buffer-local) when the key or the plugin has `ft`.
local ftkeys = require("pack.loader.ftkeys")

local M = {}

local KEYMAP_OPTS = {
	expr = true,
	noremap = true,
	nowait = true,
	script = true,
	silent = true,
	unique = true,
	desc = true,
}

-- The owner of a plugin's ft-scoped keys in ftkeys.
local function owner_of(p)
	return "plugin " .. p.name
end

-- Normalize keymap specs to standard entry tables. `fts` lists the filetypes the
-- key is limited to: its own `ft`, else the plugin's; nil means a global mapping.
local function normalize_key_entries(raw, plugin_ft)
	local entries = {}
	local plugin_fts = ftkeys.normalize(plugin_ft)
	local list = type(raw) == "table" and raw or { raw }
	for _, k in ipairs(list) do
		if type(k) == "string" then
			table.insert(entries, { lhs = k, rhs = nil, modes = { "n" }, opts = {}, fts = plugin_fts })
		else
			local modes = k.mode or "n"
			modes = type(modes) == "table" and modes or { modes }
			local opts = {}
			for key, value in pairs(k) do
				if KEYMAP_OPTS[key] then
					opts[key] = value
				end
			end
			local fts = ftkeys.normalize(k.ft) or plugin_fts
			table.insert(entries, { lhs = k[1] or k.lhs, rhs = k[2], modes = modes, opts = opts, fts = fts })
		end
	end
	return entries
end

-- Set up keymaps for lazy or loaded plugin.
-- opts.rebind marks the post-load re-bind pass (M.load): a bare key (no rhs) there
-- already did its job by loading the plugin, which now owns the real mapping, so skip
-- it silently instead of warning "nothing to bind".
function M.setup_keys(p, load_cb, opts)
	opts = opts or {}
	local entries = normalize_key_entries(p.keys, p.ft)

	-- An entry with `fts` is never bound globally: the lazy placeholder only
	-- exists in matching filetypes (so pressing the key elsewhere does nothing),
	-- and after load the real mapping stays buffer-local to them as well. Start
	-- fresh, so the post-load rebind pass replaces the placeholders and a repeated
	-- setup() replaces what the previous one bound.
	local owner = owner_of(p)
	ftkeys.clear(owner)
	for _, entry in ipairs(entries) do
		if entry.fts then
			ftkeys.watch(owner, "pack_trigger_keys_ft_" .. p.name)
			break
		end
	end

	for _, entry in ipairs(entries) do
		local lhs, fts = entry.lhs, entry.fts
		if not lhs then
			vim.notify("pack: '" .. p.name .. "' has a keys entry with no lhs - skipping", vim.log.levels.WARN)
		elseif p.status == "loaded" then
			if entry.rhs == nil then
				if not opts.rebind then
					vim.notify(
						"pack: '"
							.. p.name
							.. "' keys entry '"
							.. lhs
							.. "' has no rhs and the plugin isn't lazy - nothing to bind",
						vim.log.levels.WARN
					)
				end
			elseif fts then
				ftkeys.bind(owner, fts, entry.modes, lhs, entry.rhs, entry.opts)
			else
				for _, mode in ipairs(entry.modes) do
					vim.keymap.set(mode, lhs, entry.rhs, entry.opts)
				end
			end
		else
			local function trigger()
				-- Only this buffer's placeholder goes here; load_cb -> remove_triggers
				-- tears down the FileType autocmds and the other buffers' placeholders.
				local del_opts = fts and { buffer = vim.api.nvim_get_current_buf() } or nil
				for _, mode in ipairs(entry.modes) do
					pcall(vim.keymap.del, mode, lhs, del_opts)
				end
				load_cb(p.name)
				local replay = function()
					vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, true, true), "m", false)
				end
				if entry.rhs == nil then
					replay()
				elseif type(entry.rhs) == "function" then
					-- For an ft-scoped key the rebind pass inside load_cb has already
					-- bound the real mapping buffer-locally; a global set() here would
					-- leak it into every other filetype.
					if not fts then
						for _, mode in ipairs(entry.modes) do
							vim.keymap.set(mode, lhs, entry.rhs, entry.opts)
						end
					end
					if entry.opts and entry.opts.expr then
						local res = entry.rhs()
						if type(res) == "string" and res ~= "" then
							vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(res, true, true, true), "m", false)
						end
					else
						entry.rhs()
					end
				else
					if not fts then
						for _, mode in ipairs(entry.modes) do
							vim.keymap.set(mode, lhs, entry.rhs, entry.opts)
						end
					end
					replay()
				end
			end
			-- The placeholder drives nvim_feedkeys/load_cb, not an expression result, so
			-- it must NOT be an <expr> mapping (feedkeys under expr eval hits textlock).
			-- expr/replace_keycodes belong only to the real post-load rebind above.
			local placeholder_base = vim.tbl_extend("force", { desc = "pack: lazy-load " .. p.name }, entry.opts)
			placeholder_base.expr = nil
			placeholder_base.replace_keycodes = nil
			if fts then
				ftkeys.bind(owner, fts, entry.modes, lhs, trigger, placeholder_base)
			else
				for _, mode in ipairs(entry.modes) do
					vim.keymap.set(mode, lhs, trigger, placeholder_base)
				end
			end
		end
	end
end

-- Delete every lazy/real mapping for p.keys (ft-scoped ones in every buffer).
function M.remove_keys(p)
	ftkeys.clear(owner_of(p))
	if not p.keys then
		return
	end
	for _, entry in ipairs(normalize_key_entries(p.keys, p.ft)) do
		if not entry.fts then
			for _, mode in ipairs(entry.modes) do
				pcall(vim.keymap.del, mode, entry.lhs)
			end
		end
	end
end

-- Register keymaps that belong to no plugin; see map_keys() in lua/pack/init.lua.
function M.map_keys(keys)
	local watching = false
	for _, k in ipairs(keys) do
		local opts = {}
		for key, value in pairs(k) do
			if type(key) == "string" and key ~= "mode" and key ~= "ft" then
				opts[key] = value
			end
		end
		local mode = k.mode or "n"
		local fts = ftkeys.normalize(k.ft)
		if fts then
			if not watching then
				watching = true
				ftkeys.watch("map_keys", "pack_map_keys_ft")
			end
			ftkeys.bind("map_keys", fts, mode, k[1], k[2], opts)
		else
			vim.keymap.set(mode, k[1], k[2], opts)
		end
	end
end

return M
