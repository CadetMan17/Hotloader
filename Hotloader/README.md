# TBH Hotloader (v1.2.0 — Modular Edition)

A modular Garry's Mod Workshop & Addon Hotloader engineered for mid-game loading, clean sandboxing, ULib/ULX compatibility, and live inspection/editing without restarting the server or client.

## Modular Directory Structure

```text
tbh_hotloader/
├── addon.json
├── README.md
└── lua/
    ├── autorun/
    │   └── hotloader_init.lua               -- Deterministic dependency loader
    └── hotloader/
        ├── shared/
        │   ├── sh_config.lua                -- Version, palette, gamemodes, frame hooks, ConVars
        │   ├── sh_utils.lua                 -- WSID/collection extractors, fast GMA C-string reader, logging
        │   ├── sh_net.lua                   -- Single pooled net channel multiplexer
        │   ├── sh_modules.lua               -- Optional C++ binary module detection (gmsv_workshop, gmaunmount)
        │   ├── sh_bundle.lua                -- Bundle sandbox, coroutine init pump, STOOL repair, unload & profiler
        │   └── sh_fs_runner.lua             -- Live client/server Lua runner & global sound sync
        ├── compat/
        │   ├── sh_localization.lua          -- Mid-game .properties / language key loader
        │   ├── sh_ammo.lua                  -- Weapon-declared & custom ammo registration
        │   ├── sh_vehicles_weapons.lua      -- LVS / LFS / Glide / simfphys & weapon base linking + collision guard
        │   └── sh_ulib_ulx.lua              -- Safe ULib/ULX hook reinitialization & module execution
        ├── server/
        │   ├── sv_steamapi.lua              -- Steam Web API details & Workshop collection/dependency resolver
        │   └── sv_pipeline.lua              -- Server queue, cooldowns, download/mount pipeline, map switch, unload
        ├── client/
        │   ├── cl_session.lua               -- Client sync queue, mount pipeline, download HUD, unload requests
        │   └── cl_meta.lua                  -- Metadata/thumbnails cache, pins, session profiles, batch import/export, Conflict Radar
        └── ui/
            ├── cl_theme.lua                 -- Fonts, cached UI icons, theme engine, bg picker, tab repair, hints
            ├── cl_browser.lua               -- Built-in Workshop DHTML browser with injected HOTLOAD / + PIN controls
            ├── cl_spawnmenu.lua             -- Spawnmenu tabs, Batch Importer, Session Profiles, Bundle Inspector, Utilities settings
            └── cl_filesystem.lua            -- Addons/Data & GMA content explorer, code/VMT editor, audio/image/model viewers
```

## Key Features & Additions

### 1. ULib & ULX Support (`lua/hotloader/compat/sh_ulib_ulx.lua`)
- **Safe Hook Library Replacement**: Intercepts `ulib/shared/hook.lua` so writes apply cleanly to `_G.hook` rather than getting trapped in a bundle's `hookSandbox`, and refreshes every active bundle's dynamic `hookSandbox` metatable.
- **Priority-Preserving Hook Snapshot & Migration**: Snapshots `hook.GetULibTable()` (including `HOOK_MONITOR_HIGH`, `HOOK_HIGH`, `HOOK_NORMAL`, `HOOK_LOW`, `HOOK_MONITOR_LOW`), `hook.GetTable()`, and all TBH bundle hooks with their GIDs before ULib initializes, then restores and re-prioritizes them safely without duplicate registrations.
- **Module Execution**: Automatically discovers and executes `lua/ulib/modules/*.lua` (including `ulx_init.lua`), `lua/ulx/modules/{sh,sv,cl}/*`, and `lua/ulx/xgui/{server,settings,gamemodes}/*` — even if ULX is hotloaded before ULib.
- **Live Player Sync & Diagnostics**: Probes `ULib.ucl` and fires `ULibLocalPlayerReady` / `ulx.populate` for players already connected, plus exposes `hotloader_ulib_status` and live controls in `Utilities > Hotloader > Settings & Info`.

### 2. Performance Optimizations & Bug Fixes
- **Fast GMA Binary Reader**: `TBH.ReadGMACString` replaces character-by-character `f:Read(1)` allocations in both `TBH.GetGMATitle` and `TBH.FS.ListGMA`.
- **Cached UI Icons**: `TBH.GetIcon(path)` caches `Material("icon16/...")` lookups across tabs, menus, and the filesystem browser.
- **Capped Checkerboard Canvas**: `TBH.FSImage:PaintCanvas` dynamically scales checkerboard tile size with viewport dimensions so zoomed textures stay smooth.
- **Unload & Session Fixes**:
  - Soft-unload checks `IsLiveMounted` accurately when re-requesting an unloaded addon.
  - `fullunload` retries up to 6 times and clears `TBH.Client.Mounted[wsid]` cleanly.
  - `TBH.ClientAPIWatchdog.<id>` uses unique timer IDs per request so concurrent metadata calls never cancel each other's timeout watchdog.
  - Singleton `hotloader_menu` frame focuses existing windows instead of opening duplicates.

### 3. New Tools & QoL Additions
- **Batch URL / ID Importer** (`BATCH` button or `hotloader_batch`): Paste multiple Workshop URLs, Collection links, or IDs at once to hotload (automatically chunked into 25-addon waves) or pin them all.
- **Session Profiles & Exporter** (`PROFILES` button): Save active session addons to `data/hotloader_profiles.json`, load or delete saved profiles, and export session URLs/IDs to the clipboard.
- **Bundle Inspector** (`Inspect Bundle...` right-click option): View runtime hooks, timers, commands, net receivers, entities, weapons, effects, VGUI panels, STOOLs, file counts, init duration, and Lua errors per bundle, or copy a text report.
- **Session Search & Show All Toggle**: Filter active session addons by name or WSID and expand beyond the default top-12 preview.
- **Bundle Profiler (`hotloader_stats [wsid]`)**: Console command summarizing init timings, registrations, and errors across server or client bundles.

## Installation
1. Copy the `tbh_hotloader` folder into `garrysmod/addons/`.
2. *(Optional, Dedicated Servers only)* Install `gmsv_workshop` (`garrysmod/lua/bin/`) for dedicated server downloads; listen servers and singleplayer work out of the box.
3. *(Optional, FULL Unload)* Install `gmaunmount` (`garrysmod/lua/bin/`) if you want full binary GMA unmounting on unload.

## Console Commands & ConVars
- **Client UI**: `hotloader_menu`, `hotloader_browser [url]`, `hotloader_batch`, `hotloader_list`, `hotloader_pins`, `hotloader_conflicts`, `hotloader_fix_tabs`, `hotloader_reload_theme`, `hotloader_give_hints`
- **Diagnostics**: `hotloader_ulib_status`, `hotloader_stats [wsid]`, `hotloader_diagtest`, `hotloader_pin_debug`
- **Hotloading / Unload**: `hotloader_hotload <id|url>`, `hotloader_resync`, `hotloader_fs_applypaints`
- **Server ConVars**: `hotloader_requirements`, `hotloader_max_files`, `hotloader_timeout`, `hotloader_cooldown`, `hotloader_max_queue`, `hotloader_latesync`, `hotloader_announce`, `hotloader_cleanup_on_empty`, `hotloader_max_collection`, `hotloader_batch_delay`, `hotloader_fs_serverlua`, `hotloader_fs_globalsound`
