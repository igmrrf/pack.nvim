require("pack").setup({
  plugins = {
    -- 1. Load on Command
    {
      "nvim-telescope/telescope.nvim",
      lazy = true,
      cmd = "Telescope", -- Loads when you type :Telescope
      opts = {}
    },

    -- 2. Load on FileType
    {
      "nvim-treesitter/nvim-treesitter",
      lazy = true,
      ft = { "lua", "python", "javascript", "rust" }, -- Loads when opening these file types
    },

    -- 3. Load on Event
    {
      "catppuccin/nvim",
      as = "catppuccin",
      lazy = true,
      event = "VimEnter", -- Loads right as Neovim finishes initializing
    },

    -- 4. Load on Event with Pattern
    {
      "rust-lang/rust.vim",
      lazy = true,
      event = "BufReadPre *.rs", -- Pattern matching for events
    },

    -- 4. Load on Keymap
    {
      "folke/flash.nvim",
      lazy = true,
      keys = { 
        "s", -- Pressing 's' in normal mode loads the plugin, then replays 's'
        { "S", mode = { "n", "x", "o" } }
      },
    },

    -- 5. Keymaps scoped to the spec's filetypes
    {
      "user/python-tools.nvim",
      lazy = true,
      ft = "python", -- Load trigger...
      -- ...and keymap scope: these keys are never bound globally, only
      -- buffer-locally in python buffers (before AND after loading).
      keys = {
        { "<leader>pt", ":Pytest<CR>", desc = "Run pytest" },
        { "<leader>pr", mode = "n" }, -- bare keys stay gated too
      },
    },

    -- 6. Keymaps with their own filetypes
    {
      "user/runner.nvim",
      -- No plugin-level `ft`: opening a file never loads this plugin, only
      -- pressing one of its keys does.
      keys = {
        { "<leader>r", "<cmd>Run<cr>", ft = "lua", desc = "Run file" }, -- only in Lua buffers
        { "<leader>r", "<cmd>RunModule<cr>", ft = { "python", "ruby" }, desc = "Run module" },
        { "<leader>x", "<cmd>RunLast<cr>", desc = "Run last" }, -- everywhere
      },
    },
  }
})

-- The same `ft` field works for keys that belong to no plugin.
require("pack").map_keys({
  { "<leader>t", "<cmd>!go test ./...<cr>", ft = "go", desc = "Go tests" },
})
