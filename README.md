# 📦 pack.nvim

A modern, high-performance Neovim plugin manager that leverages Neovim's built-in native package management (`:help packages`, `vim.pack`) while providing a rich, interactive, floating-window UI.

![pack.nvim Dashboard](https://media.githubusercontent.com/media/igmrrf/brand-assets/refs/heads/main/projects/pack.nvim/All.jpg)

Unlike traditional native pack managers (like `minpac` or `paq-nvim`), **pack.nvim** focuses on developer experience with a beautiful dashboard, non-blocking asynchronous git operations, and real-time log streaming.

## ✅ Requirements

* **Neovim 0.12+** — pack.nvim delegates all cloning, checkout, updating, pinning, and lockfile management to Neovim's built-in **`vim.pack`** API, which only exists in 0.12 and later. On an older Neovim, `setup()` warns and does nothing.
* **`git`** on your `PATH`.

## ✨ Features

* **Native Backend:** All plugins install under `vim.pack`'s directory (`<stdpath("data")>/site/pack/core/opt`). Every plugin (lazy or not) is `packadd`-ed explicitly through pack rather than relying on Neovim's `start/` auto-load, so lazy loading and ordered eager loading are fully under pack's control.
* **Native Git, Async Probes:** By default, clone / checkout / update / pinning are handled by native `vim.pack` (see `use_git` below for the background-git alternative). pack.nvim layers on non-blocking, **concurrency-limited** read-only git probes (via `vim.system`) purely to power the dashboard's "outdated" indicator and commit preview.
* **Optional Background Git (`use_git`):** With `use_git = true`, installs and updates run as backgrounded `git` jobs (via `vim.system`), so the UI stays responsive during large transfers.
  * **Installs:** plain specs and `branch` / `tag` / `commit` pins are cloned in the background; pack.nvim then writes the lockfile entry, initializes submodules (when `.gitmodules` exists), runs the `build` hook, and loads the plugin directly. Native `vim.pack.add` is *not* called after the clone — native adopts the plugin from the lockfile on the next startup. Only semver `version` ranges (e.g. `"^1.0.0"`) keep the native install path, since they need native's version resolution.
  * **Updates:** plugins tracking a branch are fast-forwarded in the background. When the fast-forward moves HEAD, a cheap native pass first keeps native's view in step, then pack.nvim writes the lockfile entry, initializes submodules (when `.gitmodules` exists), runs the `build` hook, and clears the "behind" badge itself. pack.nvim asks native about each plugin: one cloned in the background *after* native first read the lockfile this session (for example a plugin added, or a failed install retried by `:Pack sync`, later in the session) is not yet known to native `vim.pack`, so it skips the native pass (native adopts it on the next startup). Plugins cloned at startup are normally known to native and take the normal path. A fast-forward that leaves HEAD where it was just clears the badge (no build, no lockfile write). `tag` / `commit` / `version`-pinned plugins are updated through native `vim.pack`; a pinned plugin native does not know yet can only be updated after a restart (pack.nvim warns and keeps its badge). Local `dir` plugins are never updated (`:Pack update <local>` skips them with a notice).
  * **Failed updates keep their badge:** if a native update of a plugin with pending commits leaves HEAD where it was (native records per-plugin failures in `nvim-pack.log` under `stdpath("log")` rather than raising), pack.nvim keeps the "behind" badge and pending commits and warns, pointing at that log.
  * Bulk updates (`U`/`S`/`:Pack sync`/`:Pack update`) are batched at a maximum of 5 plugins per native call.
* **Restart After Installs (`auto_restart`):** Off by default. With `true`, pack.nvim runs `:restart` once an install batch has finished (including build hooks) and you are in normal mode; with `"prompt"` it asks first. It never discards work: if a buffer has unsaved changes or a terminal job is running, it tells you and leaves the session alone. It does not restart when nothing was installed, and with `true` it restarts at most once for the same plugin. Your GUI must support Neovim's `restart` UI event; the built-in terminal UI does.
* **Incomplete Clone Repair:** An install that was interrupted can leave a plugin directory without a commit, which used to keep healthy plugins from loading too. `setup()` deletes such a clone and installs the plugin again; a clone that holds other files or work of your own is moved to `<stdpath("state")>/pack.nvim/broken/<name>-<time>` instead, and is never deleted. A repository that may be your own stays where it is. See [Incomplete clones](#incomplete-clones).
* **Interactive UI Dashboard:** A centralized floating window showing real-time plugin statuses, log streaming, and pending-commit previews for outdated plugins.
* **Reproducible installs:** Version pinning (`branch` / `tag` / `commit` / semver `version` ranges) is resolved to a native `vim.pack` spec; native owns the lockfile, and `:Pack restore` rolls every plugin back to it.
* **Persistent Disable State:** Disabling a plugin (via `x` in the dashboard or `set_disabled()`) persists state to `nvim-pack-extra.json` without editing your raw Lua config.
* **Performance Caching:** Pre-compiles lazy plugins' `ftdetect` files into a single cache block, sourced at startup so their filetypes are detected before the plugin loads.
* **Lazy Loading:** Supports `cmd`, `event` (with patterns), `ft` (filetype), and `keys` (keymap) triggers to load plugins right when you need them. When a spec sets both `ft` and `keys`, the keymaps are never bound globally — they exist only in buffers whose filetype matches, before and after the plugin loads. A single key can have its own `ft` too (see [Filetype-specific keymaps](#filetype-specific-keymaps)).
* **Modular Configuration:** Keep your config clean by using `{ import = "plugins" }` to split specs across multiple files.
* **Fine-Grained Loading Control:** Toggle plugins with `enabled` or `cond`, and guarantee eager-load order using `priority`.
* **Help Tags:** `:help` tags are generated automatically for every managed plugin's `doc/` directory on load.
* **Health Check:** Run `:checkhealth pack` to verify your Neovim version, `git`, the install directory, per-plugin status, and orphaned directories.

## 🚀 Installation & Bootstrapping

pack.nvim leverages Neovim 0.12's native `vim.pack` for bootstrapping. Add this snippet to the top of your `init.lua`:

```lua
-- 1. Enable Neovim's built-in bytecode cache (must be on Line 1 for full caching benefits)
vim.loader.enable()

vim.g.mapleader = " "
vim.g.maplocalleader = " "

-- 2. Bootstrap pack.nvim using Neovim's native vim.pack
--    (pcall: one incomplete plugin clone makes this call fail; setup() then repairs it)
local ok, err = pcall(vim.pack.add, { { src = "https://github.com/igmrrf/pack.nvim", branch = "main" } })
if not ok then
  vim.notify("vim.pack.add failed: " .. tostring(err), vim.log.levels.WARN)
end
vim.cmd.packadd("pack.nvim")

-- 3. Initialize pack.nvim with options and plugin specs
require("pack").setup({
  performance = {
    vim_loader = true, -- Fallback to ensure vim.loader.enable() is called if omitted
  },
  use_git = false, -- Clone/update via backgrounded `git` so the UI never blocks (semver `version` ranges still install natively)
  auto_restart = false, -- Restart Neovim after plugins were installed: false, true, or "prompt" to ask first
  ui = {
    border = "rounded", -- Options: "single", "double", "rounded", "solid", "shadow"
    auto_open = true,  -- Automatically open dashboard float after the first plugin install completes
    silent = nil,      -- Silences native vim.pack cmdline messages (defaults to auto_open setting)
    filter = "default", -- Options: "default" (vim.ui.input), "input" (vim.fn.input), or fun(opts, cb)
    icons = {
      loaded = "●",
      not_loaded = "○",
      error = "✖",
      sync = "↺",
      queued = "◌",
    },
  },
  plugins = {
    { "igmrrf/pack.nvim" }, -- So pack.nvim can manage itself (updates, status, lockfile)
    { import = "plugins" },  -- Import specs from lua/plugins/* (files can call vim.pack.add or return a spec table)
  },
})

require("configs")
```

For alternative installation patterns (e.g. `vim.uv.fs_stat` fallback, raw git cloning), see the [examples/](examples/) directory.

### Adopting existing `vim.pack` plugins

pack.nvim and native `vim.pack` share the exact same install directory
(`<stdpath("data")>/site/pack/core/opt/<name>`), so any plugin already installed via
`vim.pack.add()` is recognized as `installed` immediately, with no re-clone — just list it in your spec:

```lua
require("pack").setup({
  plugins = {
    { "nvim-lua/plenary.nvim" }, -- already on disk from vim.pack.add() -> just gets packadd'd
  },
})
```

After `setup()`, pack.nvim replaces the global `vim.pack.add`/`vim.pack.update`/`vim.pack.del` with
lazy-aware wrappers, so you can keep calling `vim.pack.add({ ... })` and it flows through pack.nvim's
loader. The install location and lockfile are owned by native `vim.pack` and are not configurable.

#### Known limitations when mixing styles

*   **Raw `vim.pack.add` before `setup()`, then declared with `config`/`opts`**: if a plugin is
    installed/activated via a *raw* `vim.pack.add()` call before `require('pack').setup()` runs, and
    is *also* declared in your `plugins` spec with a `config` or `opts`, that `config` will **not**
    run. Native `vim.pack` already considers the plugin active and early-returns when pack.nvim's
    wrapper re-adds it, so our loader never gets a chance to fire. Either declare such plugins only
    through pack.nvim, or avoid raw pre-`setup()` adds for anything that needs a `config`.
*   **Imperative imports vs. declarative priority ordering**: eager-load `priority` ordering is only
    guaranteed *among declarative plugins*. Plugins registered via imperative `vim.pack.add` calls
    inside `{ import = ... }` files load in import order during `setup()`, not as part of the global
    priority sort.
*   **First registration wins**: if the same plugin is registered both by an imperative
    `vim.pack.add` during an import and by a declarative spec, the first registration wins and the
    later spec's fields (`lazy`/`config`/`keys`/`opts`) are silently ignored; declare each plugin
    once, in one style.

### Incomplete clones

pack.nvim leaves an incomplete clone alone, and says so, when:

*   a `git clone` for it is still running (quitting Neovim during an install does not stop it), or it
    was written to in the last 30 seconds: restart Neovim later;
*   the process list is not available (`ps` is needed), or git cannot check the clone: delete the
    directory yourself to install the plugin again;
*   its upstream has no commits yet;
*   it may be a repository of your own that has no commit yet. pack.nvim takes a directory for a failed
    install only if it looks like a `git clone` that never finished, or if one of your specs installs a
    plugin there; once it holds files or other work, its `origin` must also be that plugin's URL. Local
    (`dir =`) plugins are never touched, wherever and whenever you register them. `:Pack clean` and
    `:Pack sync` skip such a directory too: delete it yourself if you do not need it.

The other plugins load in all of these cases. Two limits come from calling native `vim.pack.add()`
*before* `setup()`, as the bootstrap snippet does:

*   Native itself fails on an incomplete clone that has no lockfile entry. Keep the `pcall` from the
    bootstrap snippet around that call: without it, the error ends your `init.lua` before pack.nvim can
    repair anything.
*   The repaired plugin is installed at its newest revision, not at the one in the lockfile.

## 📋 Plugin Specification

Plugin specifications can be defined as shorthand strings (`"owner/repo"`), tables, or URLs. Here is a comprehensive reference of supported spec keys:

| Key | Type | Description |
| :--- | :--- | :--- |
| `[1]` / `src` | `string` | Plugin repository (`"owner/repo"`), full Git URL, or local path. |
| `as` / `name` | `string` | Custom name or directory alias for the plugin. |
| `dir` | `string` | Path to a local development plugin (bypasses git cloning). |
| `lazy` | `boolean` | When `true`, defers loading until triggered by `cmd`, `event`, `ft`, `keys`, or `require()`. |
| `priority` | `number` | Load order priority for eager plugins (higher values load first, default `50`). |
| `enabled` | `boolean\|fun():boolean` | Toggle to enable or completely skip this plugin spec. |
| `cond` | `boolean\|fun(plugin):boolean` | Conditional expression or callback function to gate plugin loading. |
| `main` | `string` | Overrides the target module name passed to `opts` auto-setup. |
| `cmd` | `string\|table` | User command(s) that trigger lazy loading. |
| `ft` | `string\|table` | Filetype(s) that trigger lazy loading. |
| `event` | `string\|table` | Autocmd event(s) or pattern(s) that trigger lazy loading (e.g. `"BufReadPre"`). |
| `pattern` | `string\|table` | Pattern filter string or table for autocmd `event` lazy triggers. |
| `keys` | `string\|table` | Keymap shortcut(s) that trigger lazy loading or register keybindings. Combined with `ft`, the keymaps are scoped buffer-locally to matching filetypes instead of being bound globally. An `ft` on a single key does the same for that key only; see [Filetype-specific keymaps](#filetype-specific-keymaps). |
| `module` | `string` | Custom module name for `require()` trigger tracking. |
| `dependencies` | `table` | List of dependent plugin specs loaded prior to this plugin. |
| `init` | `fun(plugin)` | Callback executed BEFORE the plugin is loaded (useful for setting `vim.g` options). |
| `opts` | `table` | Options table automatically passed to `require(main).setup(opts)`. |
| `config` | `fun(plugin, opts)\|true` | Custom callback executed AFTER the plugin is loaded (overrides default `opts` behavior). If `true`, invokes `setup()` without arguments. |
| `build` | `string\|fun(plugin)` | Shell command or Lua function executed post-install / update. |
| `branch` | `string` | Track a specific git branch. |
| `tag` | `string` | Pin to a specific git tag. |
| `commit` | `string` | Pin to a specific git commit hash. |
| `version` | `string` | Pin to a semver version range (e.g. `"^1.0.0"`). |
| `category` | `string` | Category metadata tag for filtering in the dashboard (`/cat:lsp`). |
| `tags` | `string\|table` | Custom tag string or table of tags for dashboard filtering (`/tag:ui`). |

### Filetype-specific keymaps

Give a key its own `ft` (string or list) and it exists only in buffers of those filetypes:

```lua
{
  "user/runner.nvim",
  keys = {
    { "<leader>r", "<cmd>Run<cr>", ft = "lua" },                -- only in Lua buffers
    { "<leader>r", "<cmd>RunModule<cr>", ft = { "python", "ruby" } }, -- same key, other filetypes
    { "<leader>x", "<cmd>RunLast<cr>" },                        -- everywhere
  },
}
```

*   A key's `ft` does not load the plugin when such a file is opened; pressing the key does. The
    plugin's own `ft` still loads it.
*   If both are set, the key's `ft` decides where that key exists and the plugin's `ft` decides when
    the plugin loads. Keys without `ft` use the plugin's.
*   The key goes away when a buffer's filetype changes to one that does not match. A global mapping
    of the same key keeps working in all other buffers.
*   `ft` matches like the pattern of a `FileType` autocmd, so `"java*"` works.
*   If the same key is mapped twice for one filetype, the mapping registered last wins. A plugin
    registers its keys again when it loads.

For keys that belong to no plugin, use the same field in `map_keys` (below).

## 🔌 Lua API

pack.nvim exposes programmatic Lua helper functions for configuration and key mapping:

* **`require("pack").setup(opts)`**: Initializes pack.nvim with user configuration and plugin specs.
* **`require("pack").add(specs)`**: Programmatically registers and installs new plugin specs post-startup.
* **`require("pack").map_keys(keys)`**: Registers a list of keymaps in a single call:
  ```lua
  require("pack").map_keys({
    { "<leader>e", "<cmd>Oil<cr>", desc = "Open Oil" },
    { "<leader>gg", function() require("snacks").lazygit() end, desc = "Lazygit", mode = { "n", "v" } },
    { "<leader>t", "<cmd>!go test ./...<cr>", desc = "Go tests", ft = "go" }, -- only in Go buffers
  })
  ```
* **`require("pack.state").set_disabled(name, disabled)`**: Programmatically enables or disables a plugin and persists state to `nvim-pack-extra.json`.
* **`require("pack").status()`**: Returns a table containing `{ total = <number>, loaded = <number>, disabled = <number> }`.
* **`require("pack").stats()`**: Returns a formatted status summary string (e.g. `"📦 12/45 loaded"`).
* **`require("pack").picker()`**: Displays an interactive plugin selector using `snacks.picker` (or `vim.ui.select` fallback) to navigate directly to plugin directories.

### 🎨 Lualine Integration

pack.nvim includes a built-in extension for [lualine.nvim](https://github.com/nvim-lualine/lualine.nvim):

```lua
require("lualine").setup({
  extensions = { "pack" },
})
```

## ⚡ Advanced Capabilities & Examples

For full configuration examples and migration guides, see the [examples/](examples/) directory:

- **[Basic Bootstrap](examples/01_basic_bootstrap.lua):** Standard `vim.uv.fs_stat` + `git clone` bootstrapping snippet.
- **[Native vim.pack Bootstrap](examples/06_native_vim_pack_bootstrap.lua):** Minimal 0.12+ native `vim.pack.add` bootstrapping.
- **[Dependency Management](examples/03_advanced_hooks.lua):** Automatically clone and load dependencies (`dependencies = { ... }`).
- **[Post-Install & Build Hooks](examples/03_advanced_hooks.lua):** Execute shell commands, Vim commands, or Lua functions post-update (`build = ...`).
- **[Context-Aware Initialization](examples/03_advanced_hooks.lua):** Use `init`, `config`, `cond`, and `build` with rich `Plugin` object context.
- **[Lazy Loading Triggers](examples/02_lazy_loading.lua):** Defer plugins by `cmd`, `event`, `ft`, `keys`, or `cond`.
- **[Modular Configs](examples/08_modular_configuration.lua):** Split plugin specs cleanly using `{ import = "plugins" }`.
- **[Full Spec Reference](examples/07_all_features_spec.lua):** View an exhaustive example spec showing all available options.
- **[Migration Guides](examples/):** Guides for migrating from [lazy.nvim](examples/09_migration_from_lazy.lua), [packer.nvim](examples/10_migration_from_packer.lua), or [imperative vim.pack](examples/11_migration_imperative.lua).


## 💻 Commands

| Command | Description |
|---|---|
| `:Pack` | Opens the interactive dashboard UI to view current plugin status. |
| `:Pack sync` | Installs missing plugins (and retries failed installs), updates installed plugins that are behind or have never been checked, and removes unused plugins (same as `:Pack clean`). Notifies when there is nothing to do. |
| `:Pack update [names...]` | Updates the given plugins (any count; batched at most 5 per native call). With no names, updates every managed, installed, non-local, enabled plugin (missing plugins are not installed — use `:Pack sync`). Unknown names are reported and skipped. |
| `:Pack clean` | Removes plugins installed in native `vim.pack` that are no longer in your configuration; failures are reported per plugin. |
| `:Pack restore` | Rolls every plugin back to the native `vim.pack` lockfile. |
| `:Pack repair` | Realigns lockfile (`nvim-pack-lock.json`) revisions to installed plugin HEAD commits. |
| `:Pack build [name]` | Re-runs the `build` hook for one plugin (or all plugins). |
| `:Pack load <name>` | Immediately loads a lazy plugin. |
| `:Pack delete <name>` | Removes a plugin from state and deletes it via native `vim.pack`. |
| `:Pack profile` | Displays the startup profile with visual bar charts showing plugin load times. |
| `:Pack diff` | Displays a structured diff of pending commits for outdated plugins before updating. |
| `:Pack picker` | Opens interactive plugin picker (`snacks.picker` / `vim.ui.select`) to edit plugin files. |

Subcommands with a `<name>` argument tab-complete against your configured plugins.

Plugins that already have work in flight (queued, installing, updating, or building) are skipped by `:Pack update`, `:Pack sync`, `:Pack build`, `S`, `s`, `u`, and `U` with a notice ("Skipping plugin(s) already in progress: …"), rather than being re-targeted; `c` does not fetch them. Submodule initialization (when `.gitmodules` exists) runs after updates that change a plugin as well as after installs.

### 📸 UI Showcase

| Dashboard View | Plugin Quick Details |
| :---: | :---: |
| **All Plugins**<br>![All Plugins](https://media.githubusercontent.com/media/igmrrf/brand-assets/refs/heads/main/projects/pack.nvim/All.jpg) | **Detailed Info Popup (`<Enter>` / `K`)**<br>![Plugin Info](https://media.githubusercontent.com/media/igmrrf/brand-assets/refs/heads/main/projects/pack.nvim/All_info.jpg) |
| **Outdated Updates View**<br>![Outdated Plugins](https://media.githubusercontent.com/media/igmrrf/brand-assets/refs/heads/main/projects/pack.nvim/Outdated.jpg) | **Outdated Plugin Info & Diff**<br>![Outdated Info](https://media.githubusercontent.com/media/igmrrf/brand-assets/refs/heads/main/projects/pack.nvim/Outdated_info.jpg) |
| **Disabled Plugins View**<br>![Disabled Plugins](https://media.githubusercontent.com/media/igmrrf/brand-assets/refs/heads/main/projects/pack.nvim/Disabled.jpg) | **Disabled Plugin Info**<br>![Disabled Info](https://media.githubusercontent.com/media/igmrrf/brand-assets/refs/heads/main/projects/pack.nvim/Disabled_info.jpg) |

## ⌨️ Dashboard Keymaps

When inside the dashboard (opened via `:Pack`), you can use the following keymaps:

*   `q` - Close the dashboard or any popup window.
*   `?` - Show the interactive keymap help popup.
*   `S` - Sync all managed plugins (install missing, retry failed installs, pull updates, and remove unused plugins; batched at most 5 plugins per update call).
*   `s` - Sync the selected plugins or the plugin under the cursor (also removes unused plugins, like `S`).
*   `C` - Clean unused plugins (installed in native `vim.pack` but no longer configured).
*   `Tab` / `Shift-Tab` (or `1`/`2`/`3`) - Cycle or jump directly across dashboard tabs (Plugins -> Updates -> Disabled).
*   `<Space>` - Toggle selection state for the plugin under the cursor.
*   `v` - Toggle selection UI mode or clear active selections.
*   `<CR>` - Toggle inline plugin details expansion.
*   `K` - Open full detail popup tailored to the current tab (branch, HEAD commit, revision info).
*   `l` - Show streaming git output logs for the plugin under the cursor.
*   `p` - Display the startup load time profiling chart (`:Pack profile`).
*   `d` - Delete the plugin under the cursor from disk.
*   `D` - Delete all disabled plugins from disk.
*   `x` - Toggle disable/enable for the plugin under the cursor. An already-loaded plugin requires a Neovim restart to fully unload.
*   `c` - Check for outdated plugins (concurrency-limited `git fetch`). A plugin is checked at most once every 5 minutes, also across restarts and after a failed check; when nothing is due, `c` says so. Plugins pinned with `tag`, `commit`, or `version` are not fetched. If a server rate-limits a request, the rest of the batch is skipped with one notice. Results are kept in `<stdpath("state")>/nvim-pack-outdated.json`; deleting that file is safe and allows a new check in the next session.
*   `u` - Update the selected or cursor plugin.
*   `U` - Update all outdated plugins (batched at most 5 plugins per update call).
*   `f` - Filter the dashboard by plugin name, category (`cat:lsp`), or tag (`tag:ui`).

*Each tab also renders a contextual quick-help bar at the bottom with tab-relevant action shortcuts.*

## 📊 Comparison Matrix

| Feature / Dimension | `pack.nvim` | `lazy.nvim` | `pckr.nvim` | `paq-nvim` | `vim-plug` |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Minimum Neovim** | **0.12+** (Requires `vim.pack`) | 0.8+ | 0.7+ | 0.5+ | Vim 7.4 / Neovim 0.2+ |
| **Backend Engine** | Native C (`vim.pack`) | Custom Lua engine | Native `packpath` | Native `packpath` | Custom Vimscript engine |
| **Storage Location** | `<stdpath("data")>/site/pack/core/opt` | `<stdpath("data")>/lazy` | `<stdpath("data")>/site/pack/pckr/opt` | `<stdpath("data")>/site/pack/paq/opt` | `~/.config/nvim/plugged` |
| **Lockfile Format** | Native `nvim-pack-lock.json` | Custom `lazy-lock.json` | Custom lockfile | None | None (snapshots) |
| **Codebase Size** | **~7,000 lines of Lua** | ~20,000+ lines of Lua | ~3,500 lines of Lua | ~600 lines of Lua | ~2,700 lines of Vimscript |
| **Lazy Loading Triggers** | `cmd`, `event`, `ft`, `keys`, `cond` | `cmd`, `event`, `ft`, `keys`, `cond`, custom | `cmd`, `event`, `ft`, `keys`, `cond` | None (Eager / `packadd` only) | `on` (cmd), `for` (ft) |
| **Dependency Support** | Yes (`dependencies`) | Yes (`dependencies`) | Yes (`requires`) | No | No (manual order) |
| **Modular Specs** | Yes (`{ import = "..." }`) | Yes (`{ import = "..." }`) | No | No | No |
| **Precompiled `ftdetect` Cache** | Yes (`pack_ftdetect_cache.lua`) | Yes | No | No | No |
| **Interactive Dashboard** | Floating UI with tabs, `/` search, commit diffs | Full-featured floating UI dashboard | Minimal floating log buffer | Minimal log buffer | Vim split buffer |
| **Startup Profiling** | Built-in (`:Pack profile` ASCII charts) | Built-in (Timeline breakdown) | Built-in (`:Pckr profile`) | None | Built-in (`:PlugStatus`) |
| **Build Hooks** | `build` (shell, `:cmd`, fn, list) | `build` (shell, `:cmd`, fn, list) | `run` (shell, fn, list) | `build` (shell, fn) | `do` (shell, fn) |
| **Native Plugin Adoption** | Yes (adopts disk plugins via `vim.pack.get`) | No (requires managed dir) | Partial | Partial | No |
| **Maintenance Model** | **Feature-frozen** (stable & bug fixes) | Active development | Maintenance | Minimal / Stable | Maintenance |

## 🔒 Maintenance & Feature Policy

`pack.nvim` is **feature-complete, fully tested, and production-ready**. 

To preserve its zero-dependency model, ultra-fast startup, and rock-solid stability, **the codebase is under a strict feature freeze**:
- **Bug fixes & Neovim compatibility updates** are actively maintained.
- **New core features** will only be considered if requested and endorsed by **10 or more active users** via GitHub Issues/Discussions.

## 🙏 Acknowledgements

Several declarative spec and lazy-loading features (such as `import`, programmatic conditionals, advanced event pattern matching, and context-aware hook variables) were heavily inspired by [zpack.nvim](https://github.com/zuqini/zpack.nvim) and its foundational homage to `lazy.nvim`. pack.nvim combines these elegant spec configurations with a rich asynchronous floating dashboard on top of Neovim's native `vim.pack` backend.

