local state = require("pack.state")
local loader = require("pack.loader")

describe("pack :checkhealth (5)", function()
  it("runs and reports vim.pack + plugin status without error", function()
    state.init({ plugins = { "u/foo.nvim" } })
    local ok = pcall(vim.cmd, "checkhealth pack")
    assert.is_true(ok, "checkhealth pack must not error")

    -- Neovim 0.13 runs the checks as an async task: the command returns before
    -- the report is written.
    local joined
    vim.wait(10000, function()
      joined = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
      return joined:find("pack.nvim", 1, true) ~= nil
    end)
    assert.is_true(joined:find("pack.nvim", 1, true) ~= nil, "report mentions pack.nvim")
    assert.is_true(joined:find("vim.pack", 1, true) ~= nil, "report checks vim.pack")
  end)
end)

-- Run fn with Lua's own `assert` semantics. luassert replaces the global one, and
-- its version returns extra nils. Neovim 0.13 implements :helptags in Lua and calls
-- isdirectory(assert(dir)), which then fails with E118 (only under this test runner).
local function with_plain_assert(fn)
  local luassert = _G.assert
  _G.assert = function(v, ...)
    if not v then
      error((...) or "assertion failed!", 2)
    end
    return v, ...
  end
  local ok, err = pcall(fn)
  _G.assert = luassert
  luassert(ok, err)
end

describe("pack helptags generation (5)", function()
  it("generates a doc/tags file when a plugin with docs is loaded", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/plugin", "p")
    vim.fn.writefile({ "_G.PACK_HELP_LOADED = true" }, dir .. "/plugin/init.lua")
    vim.fn.mkdir(dir .. "/doc", "p")
    vim.fn.writefile({ "*mypluginhelp*  My Plugin", "", "Some help text." }, dir .. "/doc/myplugin.txt")
    _G.PACK_HELP_LOADED = nil

    state.init({ plugins = { { "helpplug", dir = dir } } })
    with_plain_assert(function()
      loader.load("helpplug")
    end)

    assert.is_true(_G.PACK_HELP_LOADED, "sanity: plugin actually loaded")
    assert.equals(1, vim.fn.filereadable(dir .. "/doc/tags"), "helptags must be generated on load")
    _G.PACK_HELP_LOADED = nil
  end)
end)
