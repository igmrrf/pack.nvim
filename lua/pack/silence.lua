-- Silence native vim.pack cmdline chatter (notify/print/echo) while the
-- dashboard is the progress indicator (ui.silent, defaulting to auto_open).
local M = {}

-- Looked up at call time (never captured): pack may still be loading.
local function pack_mod()
	local pack = package.loaded["pack"]
	return type(pack) == "table" and pack or {}
end

local function is_silent()
	local ui = pack_mod().config and pack_mod().config.ui
	if not ui then
		return false
	end
	-- (historical semantics: silent=false still defers to auto_open)
	return ui.silent and true or ui.auto_open ~= false
end

local function should_silence(msg)
	if type(msg) ~= "string" then
		return false
	end
	if msg:match("^vim%.pack") ~= nil or msg:match("vim%.pack%.") ~= nil or msg:find("vim.pack", 1, true) ~= nil then
		return true
	end
	if pack_mod()._in_pack_op then
		return msg:match("^Submodule%s+'") ~= nil
			or msg:find("registered for path", 1, true) ~= nil
			or msg:match("^Cloning into%s+'") ~= nil
			or msg:find("Cloning into", 1, true) ~= nil
	end
	return false
end

-- Silence native Neovim `vim.pack` cmdline notifications and stdout print/echo messages
-- when silent=true or when auto_open=true (where dashboard float is the indicator).
function M.install()
	if _G.__pack_silent_hooks_installed then
		return
	end
	_G.__pack_silent_hooks_installed = true

	local orig_notify = vim.notify
	vim.notify = function(msg, level, opts)
		if is_silent() then
			if opts and opts.title == "vim.pack" then
				return
			end
			if should_silence(msg) then
				return
			end
		end
		return orig_notify(msg, level, opts)
	end

	local orig_print = print
	_G.print = function(...)
		if is_silent() then
			local args = { ... }
			for _, arg in ipairs(args) do
				if should_silence(arg) then
					return
				end
			end
		end
		return orig_print(...)
	end

	local orig_echo = vim.api.nvim_echo
	vim.api.nvim_echo = function(chunks, history, opts)
		if is_silent() and type(chunks) == "table" then
			for _, chunk in ipairs(chunks) do
				if type(chunk) == "table" and type(chunk[1]) == "string" and should_silence(chunk[1]) then
					return
				end
			end
		end
		return orig_echo(chunks, history, opts)
	end
end

return M
