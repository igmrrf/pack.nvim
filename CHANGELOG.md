# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.12] - 2027-01-02
### Added

- Filetype-specific keymaps: an `ft` (string or list) on a single `keys` entry, or on an entry of `require("pack").map_keys()`, limits that key to buffers of those filetypes. A key's `ft` does not load the plugin when such a file is opened; pressing the key does. When the plugin has an `ft` too, the key's own decides where the key exists and the plugin's decides loading. Previously `ft` on a `keys` entry was ignored and the key was mapped globally.

### Changed

- Keys limited to a filetype, including those limited by the plugin's `ft`, now go away when a buffer's filetype changes to one that does not match.
- Disabling or deleting a plugin no longer removes a buffer-local mapping you have since put on one of its filetype-limited keys.

## [0.1.11] - 2027-01-02
### Added

- `auto_restart` option (`false` by default, `true`, or `"prompt"`): restart Neovim with `:restart` once an install batch, including build hooks, has finished. Unsaved buffers and running terminal jobs are never discarded: you get a notice instead. Batches in which nothing was installed never restart, and `true` restarts at most once for the same plugin.
- Outdated-check results are remembered across restarts in `stdpath("state")/nvim-pack-outdated.json`: the "N behind" badge and pending commits come back without a new fetch, and the 5-minute delay between checks of a plugin also holds after a restart. A result is dropped once the plugin's HEAD has moved, and an update that could not reach upstream is not remembered as "up to date".
- `c` now says why when no plugin is due for a check, instead of doing nothing. The automatic checks (opening the dashboard or its Updates tab) stay silent.

### Changed

- Plugins pinned with `tag`, `commit`, or `version` (and no `branch`) are no longer fetched by outdated checks.
- When a server rate-limits an outdated check, the remaining checks of that batch are skipped with one notice.
- A failed outdated check is not retried for 5 minutes and no longer clears the pending-commit list.
- `require("pack.async").outdated_cooldown` (seconds, default 300) now takes effect when changed.

### Fixed

- One incomplete plugin clone (an install that was killed) no longer stops healthy plugins from loading. `setup()` finds clones without a commit before it calls native `vim.pack`, deletes them, and installs the plugin again. A clone that contains other files or work of your own is moved to `stdpath("state")/pack.nvim/broken/` instead, and the warning names the path.
- A directory without a commit that may be your own repository (for example a `dir =` plugin registered after the first install) is left where it is, with a notice unless it is registered as a local plugin, and `:Pack clean` and `:Pack sync` skip it.
- A clone that git may still be writing (for example after quitting Neovim during an install) is left alone with a notice, and the other plugins load.
- A plugin whose upstream has no commits is reported instead of being shown as loaded.
- With `use_git = true`, a plugin that has a lockfile entry but no directory no longer ends in "error" when native reinstalls it first.
- Loading or disabling a lazy plugin inside `:silent!` no longer leaves `E367: No such group` in `v:errmsg` (#9).

### Documentation

- README and `:help pack` now describe `auto_restart`, when outdated checks run, and what happens to incomplete clones (`:help pack-incomplete-clones`), including the limits when native `vim.pack.add()` is called before `setup()`.
- The bootstrap snippet (README, `:help pack-setup`, examples) now wraps `vim.pack.add()` in `pcall`, so an incomplete clone can no longer end `init.lua` before `setup()` repairs it. Existing configs need the same change.

## [0.1.10] - 2026-12-09
### Fixed

- Background-git (`use_git`) updates now finish themselves once the fast-forward succeeds: status is restored, the "N behind" badge and pending-commit list are cleared, the `build` hook runs, and the new revision is written to the lockfile. Previously they waited on a `PackChanged` event that never fired and could sit at "updating…" for ~60s. A failed background update still keeps its "behind" badge.
- Background-git installs now run `git submodule update --init --recursive` (when `.gitmodules` exists) and the spec's `build` hook after a successful clone, before the plugin is marked done.
- Updating a plugin that is already queued, installing, updating, or building is now rejected with a notice from every entry point (`U`, `u`, `S`, `s`, `:Pack update`, `:Pack sync`), instead of starting a second update in the same worktree; `c` no longer fetches a plugin that has work in flight. All entry points use one notice: "Skipping plugin(s) already in progress: …".
- `:Pack build` now skips a plugin that already has work in flight (with the same notice, and without the misleading "Built …" message) instead of running its build hook concurrently.
- The Updates tab count and list no longer include a plugin whose `build` hook is running as part of an install (or `:Pack build`); only builds that follow an update are listed there.
- `:Pack update <name>` (and `u` on a selection) on a local `dir` plugin now skips it with a notice instead of reporting a vim.pack "not installed" error or suggesting a restart; a `vim.pack.get` failure during an update is reported as an error rather than as "update after a restart".
- The `auto_open` dashboard opens at most once per install batch and no longer steals focus or reopens after the user moves away; re-opening an already-open dashboard keeps the current filter and selection, and an auto-opened dashboard no longer auto-closes after the user interacts with it.
- `S`, `s`, and `:Pack sync` now retry plugins whose install failed (status "error" with no directory on disk).
- The Updates/Outdated tab no longer runs a blocking `git log` on every repaint; the fallback commit list is loaded asynchronously and cached.
- The dashboard spinner now animates during installs and builds, and its label reflects the current activity (installing / updating / building / checking for updates).
- Update recovery timers are bound to the update request that created them (one timer per request), so a stale timer can no longer finish a newer update of the same plugin.
- A `version` string starting with `-` now produces a warning instead of being silently dropped, and background `git clone` passes `--` before the source/destination arguments.
- Background lockfile write failures are now reported instead of being swallowed.
- A background-git update that finds nothing new (HEAD unchanged) no longer re-runs the `build` hook, submodule update, or lockfile write.
- A native update of a plugin with nothing to update now settles as soon as native returns, instead of showing "updating…" until the 30s recovery timer.
- A native update that fails for one plugin (native only records the error in `nvim-pack.log`) no longer clears that plugin's "behind" badge: when a plugin with pending commits is left at the same HEAD, the badge and pending commits are kept and a warning points at the log. The dashboard still settles as soon as native returns.
- A background update of a plugin that was cloned in the background earlier in the same session no longer raises "Plugin `x` is not installed" and no longer fails the other plugins in its native batch: such plugins skip the native pass (pack.nvim writes their lockfile entry and runs the build hook itself), and any plugin native rejects as not installed is retried out of the batch. A pinned plugin in that state is left for after a restart, with a warning.
- Lockfile entries written by background installs/updates are no longer dropped or reverted when a later native pass in the same session rewrites the lockfile from its cached view.
- `C`, `:Pack clean`, and the clean step of sync now go through the native wrapper and report failures per plugin, instead of announcing "Removed" for a plugin that was not removed; the dashboard refreshes afterwards.
- The "nothing to do" / "up to date" sync notices are only shown when no work was actually queued, including when every target was skipped as busy.

### Changed

- `s` (sync selected/cursor plugin) now also removes unused plugins, matching `S` and `:Pack sync`; all three share a single sync planner.
- Submodule initialization (`git submodule update --init --recursive`, when `.gitmodules` exists) now also runs after an update that changed a plugin (background fast-forward or native update), not only after installs.
- Internal: in-flight install/update/build state moved into a central job module with a shared status vocabulary. Dashboard labels are unchanged; the user-visible effects (busy skips for `:Pack build`, submodules after updates, Updates-tab counting) are listed above.

### Documentation

- Correction to the 0.1.4 entry: with `use_git = true`, `branch` / `tag` / `commit` pins are installed by background `git clone` (and, since 0.1.5, without a follow-up native `vim.pack.add`); only semver `version` ranges keep the native install path. For updates, `tag` / `commit` / `version` pins are updated by native `vim.pack`, branch-tracking plugins in the background.
- README and `:help pack` now describe sync's clean step, the background install/update flow, `:Pack update` with no arguments (every managed, installed, non-local plugin), the busy-plugin skip (including `:Pack build` and `c`), submodule initialization after updates, and which background clones native `vim.pack` does not know yet in the current session.

## [0.1.9] - 2026-09-02
### Added

- `S`, `s`, and `:Pack sync` now also clean up unused plugins: anything present in native `vim.pack` but no longer in the user's configured specs is removed, the same way `:Pack clean` already did on demand.

### Fixed

- A failed or timed-out background/native update no longer clears a plugin's "N behind" badge and pending-commit list; that stale-metadata cleanup now only runs for the genuine no-op case (nothing was outdated before the update), so a real failure still surfaces as outdated instead of silently looking up to date.

## [0.1.8] - 2026-08-28
### Changed

- **Deferred dashboard auto-open**: the `auto_open` dashboard float now opens after the first plugin install completes rather than before any clones start, so it is immediately interactive. Previously the dashboard could appear frozen while native `vim.pack.add` or background git clones were blocking the event loop.
- **Dashboard group ordering**: active status groups (Installing, Updating, Building) are now rendered above passive groups (Not Installed, Queued) so in-progress work is visible first.
- **Reduced default max concurrency** from 8 to 5 concurrent background workers to reduce resource pressure during bulk installs/updates.
- **Code formatting**: applied `stylua` across all Lua source files for consistent formatting.

## [0.1.7] - 2026-08-25
### Added

- `S`, `s`, and `:Pack sync` now notify when there is nothing to install or update, instead of silently doing nothing when everything is already up to date.

## [0.1.6] - 2026-08-25
### Fixed

- `S`, `s`, and `:Pack sync` now also update installed/loaded plugins that have never been checked for outdated status (`behind == nil`), instead of silently skipping them until an explicit outdated check (`c`, or opening the Updates tab) had run first.

## [0.1.5] - 2026-08-25
### Added

- Dashboard "Queued" status/group: plugins targeted for install or update now show as queued until a worker slot actually starts their transfer, instead of the whole batch appearing "installing"/"updating" at once behind the concurrency limit.
- Background installs (`use_git = true`) now run through the same bounded concurrent pump as background updates, significantly speeding up bulk clones of many missing plugins at once.

### Fixed

- A plugin pinned with a lazy.nvim-style `version` range (e.g. `version = "*"`) whose repo has no tagged releases no longer fails installation with "No versions fit constraint"; pack.nvim retries without the version constraint and tracks the default branch instead, isolating the retry to only the offending plugin in a batch.
- Background installs no longer call native `vim.pack.add` after a successful clone (it would look up a lockfile entry it doesn't have cached yet and try to re-clone); the plugin now loads directly for the session and native adopts it from the lockfile on the next startup.
- Concurrent background clones could clobber each other's lockfile entry when a blocking `git rev-parse HEAD` call interleaved with another clone's write; lockfile writes are now serialized.
- `:Pack update`/`U`/`S` no longer re-targets a plugin that is already mid-install or mid-build, which previously could clobber its in-flight status.
- A failed load after a successful background clone is now reported and marks the plugin as errored instead of leaving it silently stuck at "installing".

## [0.1.4] - 2026-08-25
### Added

- `use_git` config (boolean, default `false`): installs and updates run through backgrounded `git` (`vim.system`) instead of native vim.pack's blocking progress jobs, keeping the UI responsive during large transfers. Native `vim.pack.add`/`update` still runs afterwards - cheaply, with objects already local - to register plugins and reconcile the lockfile. Pinned specs (tag/commit/version ranges) keep the direct native path.
- Bulk update flows (`U`, `S`, `:Pack sync`, `:Pack update`) now batch targets at a **maximum of 5 plugin names per native call** (12 targets -> 5+5+2), so no single progress job stalls on a huge transfer.
- `:Pack update` accepts any number of plugin names in one call (e.g. `:Pack update foo.nvim bar.nvim`). Targets are validated first (unknown names are reported and skipped), then delegated to the same batched updater the dashboard uses - including `use_git` background transfers and a single aggregated native reconciliation pass. Tab completion now works for every target position.
- Specs that set both `ft` and `keys`: the keymaps adhere to the filetype trigger and are never bound globally — the lazy-load placeholder and the post-load real mapping exist only buffer-locally in buffers with a matching filetype.

### Fixed

- A failed background clone now removes its half-written target directory instead of leaving debris that made the next startup treat the plugin as installed.
- Version strings handed to `git clone --branch` can no longer start with `-` (argument-injection hardening); hex-like versions (7+ chars) are treated as commit SHAs rather than refs.

## [0.1.3] - 2026-08-13
### Changed

- Plugin registration now de-duplicates by URL to gracefully merge explicitly named plugins with implicit dependency specifications.
- The `Sync` (`S`) dashboard action and `:Pack sync` command now exclusively update plugins known to be outdated (`behind > 0`), rather than attempting to redundantly update all non-missing plugins.

### Fixed
- Fixed an issue where `config = true` crashed during initialization. It now correctly falls back to invoking the `setup` function parameter-less, maintaining equivalence to `opts = {}`.
- Fixed dashboard duplication for `.nvim` suffixed packages caused by implicit dependency entries taking precedence over renamed explicit config specs.

## [0.1.2] - 2026-08-10
### Changed
- Upgraded the automated release workflow to cleanly parse the changelog without syntax errors on standard runner environments.

### Fixed
- Updated tests to accurately reflect the new UI behavior where details blocks completely close upon completion of background plugin tasks.

## [0.1.1] - 2026-08-10
### Added
- `.luarc.json` configuration file for Neovim lua development.

### Changed
- Refactored plugin installation and updates to process asynchronously, significantly preventing Neovim from freezing when processing numerous plugins.
- Modernized internal file path and iteration logic utilizing Neovim 0.10+ standard libraries (`vim.fs.joinpath`, `vim.fs.find`, `vim.iter`).

### Fixed
- Fixed synchronous recovery mechanism in update routines and ensured tests run properly in a headless mode by falling back to synchronous execution.
- Automatically close opened logs/detail views for a plugin when its update or installation finishes.

## [0.1.0] - 2026-08-02
### Added
- Native Neovim 0.12+ `vim.pack` integration and bootstrap mechanism.
- Lazy-loading triggers via events, filetypes, commands, and keymaps.
- Floating dashboard for updates, logs, and profiling.
- Persistent disabled-plugin state and JSON store.
- Build hooks support.
- Support for dual-style tracking: manage both declarative specs and unknown adopted native plugins.
- Tools to upgrade adopted plugin stubs into fully managed plugins.
- Pending updates diff viewer, advanced filtering, and load-time visualization.
- Multi-select support in the dashboard with checkboxes, contextual top key bar, and updated tab styling.
- Lockfile implementation and `nvim-pack-extra` JSON schema.
- Git-fetch based outdated-plugin detection and rich per-plugin outdated display.
- Single shared loading spinner and in-flight update states.
- Auto-migration of plugins between `opt` and `start` directories when the lazy flag changes.
- `opts`/`main` shorthand to skip writing explicit config functions.
- `auto_open` and `silent` configuration options for startup behavior.
- Quick/full plugin details popups and help popups.
- Real-time build status display in the Outdated tab, holding the "behind" state until the build finishes.
- Non-interactive sync API and live log streaming.
- Auto-positioning of the cursor on the first plugin when opening the dashboard.
- Enhanced UX with auto-switching details and auto-closing on specific actions.
- `pack.status()`, `pack.stats()`, and `pack.picker()` APIs.
- `:Pack picker` subcommand for quick navigation to plugin directories via `snacks.picker` or `vim.ui.select`.
- Built-in Lualine statusline extension (`lualine/extensions/pack.lua`).
- Default custom highlight groups (`PackHeader`, `PackPluginName`, `PackStatusOk`, etc.).

### Changed
- Refactored the entire codebase into focused, modular submodules.
- Refactored asynchronous operations for checking updates.
- Refined dashboard layout, tab navigation (All/Outdated/Disabled), and action keymaps.
- Reset plugins on initialization to restore isolation and allow for safe re-initialization.
- Setup now registers declarative specs additively so wrapper-added plugins survive.
- Resolved `default_main` evaluation by probing the plugin's `lua/` directory.

### Fixed
- Fixed issue where a failed network fetch would mark a plugin as errored and disable lazy triggers.
- Inferred `lazy = true` automatically when `event`, `ft`, `cmd`, or `keys` are defined without an explicit flag.
- Prevented infinite recursion when lazy plugins require their own module during `packadd`.
- Ensured keys are properly rebound regardless of which path loaded the plugin.
- Fixed dependency stubs improperly shadowing full plugin specifications by relying on native active flags.
- Fixed `plugin_at_cursor` scope error and preserved cursor position during updates.
- Improved cleanup and uninstallation of unmanaged plugins using `vim.pack.del`.
- Ensured plugin commands are sourced before executing ex-command build hooks.
- Reflected build hook failures accurately in the overall plugin status.
- Addressed `nvim_buf_set_lines` rejections by ensuring detail lines are strictly newline-free.
- Stabilized UI cleanup routines and fortified test isolation for a hermetic test suite.
- Whitelisted `vim.keymap.set` opts fields on keys entries.
- Added fallback for `fs_rename` on Windows.
- Addressed immutability issues during setup, re-entrancy bugs, and improved health checks.
- Sanitized native spec data and properly batched plugin installations.

### Documentation
- Added MIT License and `doc/pack.txt`.
- Added open-source community guidelines, templates, license, and security policies.
- Streamlined the README, adding a comprehensive plugin spec and API reference section.
- Migrated the comparison matrix directly into the README.
- Synchronized dashboard keymap documentation to reflect 1:1 with the actual implementation.
- Updated README image URLs to point directly to reliable media links.
- Documented limitations when mixing tracking styles and clarified the first-writer-wins strategy.
- Added all features spec examples.
