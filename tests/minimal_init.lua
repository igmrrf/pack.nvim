local test_sandbox = vim.fn.tempname() .. "-pack-test-sandbox"
vim.fn.mkdir(test_sandbox .. "/data", "p")
vim.fn.mkdir(test_sandbox .. "/config", "p")
vim.fn.mkdir(test_sandbox .. "/state", "p")
vim.fn.mkdir(test_sandbox .. "/cache", "p")

local real_dirs = {}
for _, kind in ipairs({ "config", "data", "state", "cache" }) do
  real_dirs[kind] = vim.fn.stdpath(kind)
end

vim.env.XDG_DATA_HOME = test_sandbox .. "/data"
vim.env.XDG_CONFIG_HOME = test_sandbox .. "/config"
vim.env.XDG_STATE_HOME = test_sandbox .. "/state"
vim.env.XDG_CACHE_HOME = test_sandbox .. "/cache"

-- Neovim fixed these at startup, from the user's real directories. Point them into
-- the sandbox too, or a test that reaches real vim.pack uses the user's lockfile
-- ('packlockfile', 0.13+) and :packadd finds the user's installed plugins.
for _, option in ipairs({
  "packlockfile", "runtimepath", "packpath", "directory", "undodir", "backupdir", "viewdir",
}) do
  if vim.fn.exists("&" .. option) == 1 then
    local value = vim.go[option]
    for kind, dir in pairs(real_dirs) do
      value = value:gsub(vim.pesc(dir), (vim.fn.stdpath(kind):gsub("%%", "%%%%")))
    end
    vim.go[option] = value
  end
end
vim.env.NVIM_LOG_FILE = test_sandbox .. "/state/nvim.log" -- for child processes

if vim.loader then
  vim.loader.enable(false)
end

local root = vim.fn.getcwd()
vim.opt.runtimepath:prepend(root)

local plenary_dir = root .. "/.tests/site/pack/deps/start/plenary.nvim"
if vim.fn.isdirectory(plenary_dir) == 0 then
  vim.fn.system({
    "git", "clone", "--depth=1",
    "https://github.com/nvim-lua/plenary.nvim",
    plenary_dir,
  })
end
vim.opt.runtimepath:prepend(plenary_dir)
vim.cmd("runtime plugin/plenary.vim")
