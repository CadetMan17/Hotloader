-- ULib & ULX hotloading compatibility subsystem:
--   1. Safely intercepts ULib's lua/ulib/shared/hook.lua replacement so writes
--      land on _G.hook (not trapped inside a bundle's hookSandbox) and updates
--      every active bundle's dynamic hookSandbox metatable.
--   2. Snapshots pre-existing hooks (with priorities via hook.GetULibTable if
--      present, plus hook.GetTable and all active TBH bundles' tracked hooks)
--      before ULib reinitializes, and restores them safely afterward without
--      losing hooks, flattening priorities, or duplicating GIDs.
--   3. Discovers and executes lua/ulib/modules/*.lua (including ULX's
--      ulib/modules/ulx_init.lua entry point), standalone lua/ulx/modules/*,
--      and XGUI modules (lua/ulx/xgui/*) in the proper realm order.
--   4. Synchronizes late-hotloaded ULib/ULX/UCL/XGUI state for players who
--      were already in-game before ULib or ULX was hotloaded.

TBH.Compat = TBH.Compat or {}

local ULibCompat = TBH.Compat.ULib or {
    State = {
        ulibBundles = {},
        ulxBundles = {},
        hookReinitCount = 0,
        lastMigratedHooks = 0,
        lastReinitTime = 0,
        loadedModules = {},
        rpcBuffered = 0,
        rpcFlushed = 0,
        ulxDoneLoadingFired = false,
    },
    HookSandboxes = setmetatable({}, { __mode = "k" }),
    PendingSync = setmetatable({}, { __mode = "k" }),
    PendingRPCs = setmetatable({}, { __mode = "k" }),
}
TBH.Compat.ULib = ULibCompat

local string_lower = string.lower
local string_sub   = string.sub
local string_match = string.match

--------------------------------------------------------------------------------
-- Sandbox registry: ensures all bundle hookSandboxes always resolve _G.hook
--------------------------------------------------------------------------------

function ULibCompat.RegisterHookSandbox(sandbox, bundle)
    ULibCompat.HookSandboxes[sandbox] = bundle
end

function ULibCompat.RefreshAllHookSandboxes()
    for sandbox in pairs(ULibCompat.HookSandboxes) do
        local mt = getmetatable(sandbox)
        if not mt then
            setmetatable(sandbox, {
                __index = function(_, key)
                    local h = _G.hook
                    return h and h[key]
                end,
            })
        else
            mt.__index = function(_, key)
                local h = _G.hook
                return h and h[key]
            end
        end
    end
end

--------------------------------------------------------------------------------
-- Detection helpers
--------------------------------------------------------------------------------

function ULibCompat.NormLuaPath(relpath)
    if not isstring(relpath) then return "" end
    local s = string.gsub(string_lower(relpath), "\\", "/")
    s = string.gsub(s, "^lua/", "")
    return s
end

function ULibCompat.IsHookScript(relpath)
    local p = ULibCompat.NormLuaPath(relpath)
    return p == "ulib/shared/hook.lua"
end

function ULibCompat.HasTreePath(bundle, ...)
    if not (bundle and bundle.Files) then return false end
    local cur = bundle.Files
    local parts = { ... }
    for i = 1, #parts do
        cur = cur[parts[i]]
        if not cur then return false end
    end
    return true
end

function ULibCompat.BundleHasFile(bundle, ...)
    if not (bundle and bundle.Files) then return false end
    local parts = { ... }
    local target = parts[#parts]
    local cur = bundle.Files
    for i = 1, #parts - 1 do
        cur = cur[parts[i]]
        if not istable(cur) then return false end
    end
    if not istable(cur) then return false end
    for i = 1, #cur do
        if cur[i] == target then return true end
    end
    return false
end

function ULibCompat.IsULibBundle(bundle)
    return ULibCompat.BundleHasFile(bundle, "lua", "autorun", "ulib_init.lua")
        or ULibCompat.BundleHasFile(bundle, "lua", "ulib", "init.lua")
        or ULibCompat.BundleHasFile(bundle, "lua", "ulib", "shared", "hook.lua")
end

function ULibCompat.IsULXBundle(bundle)
    return ULibCompat.BundleHasFile(bundle, "lua", "ulib", "modules", "ulx_init.lua")
        or ULibCompat.BundleHasFile(bundle, "lua", "ulx", "init.lua")
        or ULibCompat.BundleHasFile(bundle, "lua", "ulx", "cl_init.lua")
end

--------------------------------------------------------------------------------
-- Safe Hook Table Snapshot & Reinitialization
--------------------------------------------------------------------------------

function ULibCompat.SnapshotHooks()
    local snap = {
        prioritized = {},   -- [event][priority][id] = fn
        flatSeen = {},      -- [event .. "\1" .. tostring(id)] = true
        bundles = {},       -- list of active bundle hook records
        hadULibHooks = (_G.hook ~= nil and isfunction(_G.hook.GetULibTable)),
    }

    -- 1) Capture prioritized hooks if ULib (or a compatible hook lib) is already active
    if _G.hook and isfunction(_G.hook.GetULibTable) then
        local okU, uTbl = pcall(_G.hook.GetULibTable)
        if okU and istable(uTbl) then
            for event, prios in pairs(uTbl) do
                if isstring(event) and istable(prios) then
                    snap.prioritized[event] = snap.prioritized[event] or {}
                    for prio, hooksById in pairs(prios) do
                        if isnumber(prio) and istable(hooksById) then
                            snap.prioritized[event][prio] = snap.prioritized[event][prio] or {}
                            for id, entry in pairs(hooksById) do
                                local fn = istable(entry) and entry.fn or entry
                                if isfunction(fn) then
                                    snap.prioritized[event][prio][id] = fn
                                    snap.flatSeen[event .. "\1" .. tostring(id)] = true
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- 2) Capture standard hook.GetTable() hooks (assign default priority 0 if not yet seen)
    if _G.hook and isfunction(_G.hook.GetTable) then
        local okT, gTbl = pcall(_G.hook.GetTable)
        if okT and istable(gTbl) then
            for event, hooksById in pairs(gTbl) do
                if isstring(event) and istable(hooksById) then
                    for id, fn in pairs(hooksById) do
                        local fkey = event .. "\1" .. tostring(id)
                        if isfunction(fn) and not snap.flatSeen[fkey] then
                            snap.prioritized[event] = snap.prioritized[event] or {}
                            snap.prioritized[event][0] = snap.prioritized[event][0] or {}
                            snap.prioritized[event][0][id] = fn
                            snap.flatSeen[fkey] = true
                        end
                    end
                end
            end
        end
    end

    -- 3) Capture all active TBH bundle hooks along with their tracked GIDs and priorities
    for _, b in pairs(TBH.Bundles or {}) do
        if istable(b) and not b.Unloaded and istable(b.Hooks) then
            for event, ev in pairs(b.Hooks) do
                for id, cb in pairs(ev) do
                    local key = event .. "\1" .. tostring(id)
                    local gid = b.HookGIDs and b.HookGIDs[key]
                    local regFn = b.RegisteredHookFns and b.RegisteredHookFns[key] or cb
                    local prio = b.HookPriorities and b.HookPriorities[key] or 0
                    if gid and isfunction(regFn) then
                        snap.bundles[#snap.bundles + 1] = {
                            bundle = b,
                            event = event,
                            id = id,
                            gid = gid,
                            fn = regFn,
                            priority = prio,
                        }
                    end
                end
            end
        end
    end

    return snap
end

local function EnsureULibPriorityGlobals(env)
    local defs = {
        HOOK_MONITOR_HIGH = -2,
        HOOK_HIGH         = -1,
        HOOK_NORMAL       = 0,
        HOOK_LOW          = 1,
        HOOK_MONITOR_LOW  = 2,
    }

    for k, v in pairs(defs) do
        if _G[k] == nil then _G[k] = v end
        if env and rawget(env, k) ~= nil and _G[k] ~= nil then
            _G[k] = rawget(env, k)
        end
    end
end

function ULibCompat.RestoreHooks(snap, bundle)
    if not istable(snap) then return 0 end

    EnsureULibPriorityGlobals(bundle and bundle.Environment)

    -- Refresh every active bundle's hookSandbox __index to resolve the live _G.hook
    ULibCompat.RefreshAllHookSandboxes()

    local h = _G.hook
    if not (istable(h) and isfunction(h.Add) and isfunction(h.GetTable)) then
        TBH.LogError("ULib hook reinitialization warning: _G.hook is missing Add/GetTable")
        return 0
    end

    local hasULibTable = isfunction(h.GetULibTable)
    local currentUTable = hasULibTable and select(2, pcall(h.GetULibTable)) or nil
    local currentFlat = select(2, pcall(h.GetTable)) or {}

    local function HookAlreadyAtPriority(event, id, wantedPrio)
        if istable(currentUTable) and istable(currentUTable[event]) then
            local bucket = currentUTable[event][wantedPrio]
            if istable(bucket) and bucket[id] ~= nil then
                return true
            end
            return false
        end
        return istable(currentFlat[event]) and currentFlat[event][id] ~= nil
    end

    local migrated = 0
    local bundleGIDs = {}

    for i = 1, #snap.bundles do
        local rec = snap.bundles[i]
        bundleGIDs[rec.event .. "\1" .. tostring(rec.gid)] = true
    end

    -- 1) Re-register every pre-existing hook preserving its priority
    for event, prios in pairs(snap.prioritized) do
        for prio, hooksById in pairs(prios) do
            for id, fn in pairs(hooksById) do
                if not bundleGIDs[event .. "\1" .. tostring(id)] then
                    if not HookAlreadyAtPriority(event, id, prio) then
                        if isfunction(h.Remove) then
                            pcall(h.Remove, event, id)
                        end
                        local ok = pcall(h.Add, event, id, fn, prio)
                        if ok then
                            migrated = migrated + 1
                        end
                    end
                end
            end
        end
    end

    -- 2) Re-register / re-prioritize every active TBH bundle hook
    for i = 1, #snap.bundles do
        local rec = snap.bundles[i]
        if not rec.bundle.Unloaded then
            if not HookAlreadyAtPriority(rec.event, rec.gid, rec.priority) then
                if isfunction(h.Remove) then
                    pcall(h.Remove, rec.event, rec.gid)
                end
                local ok = pcall(h.Add, rec.event, rec.gid, rec.fn, rec.priority)
                if ok then
                    migrated = migrated + 1
                end
            end
        end
    end

    local totalActive = 0
    if isfunction(h.GetTable) then
        local okAfter, afterFlat = pcall(h.GetTable)
        if okAfter and istable(afterFlat) then
            for _, ids in pairs(afterFlat) do
                if istable(ids) then
                    totalActive = totalActive + table.Count(ids)
                end
            end
        end
    end

    ULibCompat.State.hookReinitCount = ULibCompat.State.hookReinitCount + 1
    ULibCompat.State.lastMigratedHooks = migrated
    ULibCompat.State.lastReinitTime = CurTime()

    TBH.Diag(string.format("[ULibCompat] hooks safely reinitialized (%d migrated/re-prioritized, %d total active hooks)", migrated, totalActive))
    TBH.Verbose(string.format("[ULibCompat] hook reinit #%d complete (%d migrated, %d active, GetULibTable=%s)",
        ULibCompat.State.hookReinitCount, migrated, totalActive, tostring(hasULibTable)))

    return migrated
end

-- Executes ulib/shared/hook.lua cleanly without hookSandbox swallowing writes
-- and safely migrates all prior hooks + bundle hooks afterward.
function ULibCompat.ExecuteHookScript(bundle, compiledFn, relpath)
    local snap = ULibCompat.SnapshotHooks()
    local env = bundle.Environment
    local savedEnvHook = env and rawget(env, "hook") or nil

    if env then
        -- Expose _G.hook cleanly during ulib/shared/hook.lua execution
        rawset(env, "hook", nil)
    end

    TBH.Diag("[ULibCompat] running hook library script '" .. tostring(relpath) .. "' with safe snapshot")
    local results = { pcall(compiledFn) }

    if env then
        -- Restore this bundle's hookSandbox immediately
        rawset(env, "hook", savedEnvHook)
    end

    ULibCompat.RestoreHooks(snap, bundle)

    if not results[1] then
        bundle:Error(tostring(results[2]))
        return
    end

    return unpack(results, 2)
end

-- Manual / API safe reinit trigger
function ULibCompat.ReinitHooks()
    local snap = ULibCompat.SnapshotHooks()
    if _G.hook and isfunction(_G.hook.GetULibTable) then
        -- Force priority consistency & sandbox metatable refresh
        return ULibCompat.RestoreHooks(snap, nil)
    end
    ULibCompat.RefreshAllHookSandboxes()
    return 0
end

--------------------------------------------------------------------------------
-- ULib / ULX Module Discovery inside Bundle
--------------------------------------------------------------------------------

local function AddSortedTreeFiles(bundle, units, prefix, treePathParts, excludeSubdirs)
    local files = bundle:Find(unpack(treePathParts))
    for i = 1, #files do
        local fname = files[i]
        if not (excludeSubdirs and excludeSubdirs[fname]) then
            local relpath = prefix .. "/" .. fname
            units[#units + 1] = function()
                if not bundle:HasExecutedFile(relpath) then
                    ULibCompat.State.loadedModules[relpath] = true
                    bundle:InitializeFile(relpath)
                end
            end
        end
    end
end

function ULibCompat.AppendModuleUnits(bundle, units)
    local hasULibInit = ULibCompat.BundleHasFile(bundle, "lua", "autorun", "ulib_init.lua")
    local hasULXInit  = ULibCompat.BundleHasFile(bundle, "lua", "ulib", "modules", "ulx_init.lua")

    if ULibCompat.IsULibBundle(bundle) then
        bundle.IsULibAddon = true
        ULibCompat.State.ulibBundles[bundle.ID] = bundle
    end

    if ULibCompat.IsULXBundle(bundle) then
        bundle.IsULXAddon = true
        ULibCompat.State.ulxBundles[bundle.ID] = bundle
    end

    -- 1) If this bundle is NOT ULib itself (because ulib_init.lua already scans ulib/modules/),
    -- load any lua/ulib/modules/*.lua + server/client subfolders (including ulx_init.lua!).
    if not hasULibInit and ULibCompat.HasTreePath(bundle, "lua", "ulib", "modules") then
        AddSortedTreeFiles(bundle, units, "ulib/modules", { "lua", "ulib", "modules" })

        if SERVER and ULibCompat.HasTreePath(bundle, "lua", "ulib", "modules", "server") then
            AddSortedTreeFiles(bundle, units, "ulib/modules/server", { "lua", "ulib", "modules", "server" })
        end

        if CLIENT and ULibCompat.HasTreePath(bundle, "lua", "ulib", "modules", "client") then
            AddSortedTreeFiles(bundle, units, "ulib/modules/client", { "lua", "ulib", "modules", "client" })
        end
    end

    -- 2) If this bundle contains standalone ULX modules without ulx_init.lua,
    -- load them automatically once ulx exists.
    if not hasULXInit and ULibCompat.HasTreePath(bundle, "lua", "ulx", "modules") then
        units[#units + 1] = function()
            if not istable(_G.ulx) then return end

            local function RunSub(relPrefix, treeParts)
                local files = bundle:Find(unpack(treeParts))
                for i = 1, #files do
                    local relpath = relPrefix .. "/" .. files[i]
                    if not bundle:HasExecutedFile(relpath) then
                        ULibCompat.State.loadedModules[relpath] = true
                        bundle:InitializeFile(relpath)
                    end
                end
            end

            if ULibCompat.HasTreePath(bundle, "lua", "ulx", "modules", "sh") then
                RunSub("ulx/modules/sh", { "lua", "ulx", "modules", "sh" })
            end

            if SERVER then
                RunSub("ulx/modules", { "lua", "ulx", "modules" })
                if ULibCompat.HasTreePath(bundle, "lua", "ulx", "modules", "sv") then
                    RunSub("ulx/modules/sv", { "lua", "ulx", "modules", "sv" })
                end
            end

            if CLIENT and ULibCompat.HasTreePath(bundle, "lua", "ulx", "modules", "cl") then
                RunSub("ulx/modules/cl", { "lua", "ulx", "modules", "cl" })
            end
        end
    end

    -- 3) Standalone XGUI modules/tabs when ulx_init.lua wasn't in this bundle
    if not hasULXInit and ULibCompat.HasTreePath(bundle, "lua", "ulx", "xgui") then
        units[#units + 1] = function()
            if not istable(_G.xgui) then return end

            local function RunSub(relPrefix, treeParts)
                local files = bundle:Find(unpack(treeParts))
                for i = 1, #files do
                    local relpath = relPrefix .. "/" .. files[i]
                    if not bundle:HasExecutedFile(relpath) then
                        ULibCompat.State.loadedModules[relpath] = true
                        bundle:InitializeFile(relpath)
                    end
                end
            end

            if SERVER and ULibCompat.HasTreePath(bundle, "lua", "ulx", "xgui", "server") then
                RunSub("ulx/xgui/server", { "lua", "ulx", "xgui", "server" })
            end
            if ULibCompat.HasTreePath(bundle, "lua", "ulx", "xgui", "settings") then
                RunSub("ulx/xgui/settings", { "lua", "ulx", "xgui", "settings" })
            end
            if ULibCompat.HasTreePath(bundle, "lua", "ulx", "xgui", "gamemodes") then
                RunSub("ulx/xgui/gamemodes", { "lua", "ulx", "xgui", "gamemodes" })
            end
        end
    end
end

--------------------------------------------------------------------------------
-- Late-load sync: ULX loaded before ULib, or players already in-game
--------------------------------------------------------------------------------

local function RunBundleULibModules(bundle)
    local dirs = {
        { prefix = "ulib/modules",        parts = { "lua", "ulib", "modules" } },
    }
    if SERVER then
        dirs[#dirs + 1] = { prefix = "ulib/modules/server", parts = { "lua", "ulib", "modules", "server" } }
    else
        dirs[#dirs + 1] = { prefix = "ulib/modules/client", parts = { "lua", "ulib", "modules", "client" } }
    end

    for d = 1, #dirs do
        local info = dirs[d]
        if ULibCompat.HasTreePath(bundle, unpack(info.parts)) then
            local files = bundle:Find(unpack(info.parts))
            for i = 1, #files do
                local relpath = info.prefix .. "/" .. files[i]
                if not bundle:HasExecutedFile(relpath) then
                    ULibCompat.State.loadedModules[relpath] = true
                    bundle:InitializeFile(relpath)
                end
            end
        end
    end
end

local function IsPlayerPending(ply)
    if not IsValid(ply) or not ply:IsPlayer() or ply:IsBot() then return false end
    local pmap = ULibCompat.PendingSync and ULibCompat.PendingSync[ply]
    if not istable(pmap) then return false end

    local now = SysTime()
    local any = false
    for wsid, exp in pairs(pmap) do
        if exp > now then
            any = true
        else
            pmap[wsid] = nil
        end
    end

    return any
end

local function ResolveRPCTargets(ply)
    if ply == nil then
        return player.GetAll(), true
    elseif istable(ply) then
        return ply, false
    elseif type(ply) == "CRecipientFilter" or (ply ~= nil and isfunction(ply.GetPlayers)) then
        local okP, list = pcall(ply.GetPlayers, ply)
        return (okP and istable(list)) and list or {}, false
    elseif IsValid(ply) and ply:IsPlayer() then
        return { ply }, false
    end
    return {}, false
end

local function FlushRPCQueueFor(ply)
    if not (SERVER and IsValid(ply)) then return end
    local q = ULibCompat.PendingRPCs and ULibCompat.PendingRPCs[ply]
    if not istable(q) or #q == 0 then return end

    ULibCompat.PendingRPCs[ply] = nil
    local orig = ULibCompat.OrigClientRPC or (_G.ULib and _G.ULib.clientRPC)
    if not isfunction(orig) then return end

    local flushed = 0
    for i = 1, #q do
        local item = q[i]
        local ok, err
        if item.nargs and item.nargs > 0 and item.args then
            ok, err = pcall(orig, ply, item.fn, unpack(item.args, 1, item.nargs))
        else
            ok, err = pcall(orig, ply, item.fn)
        end
        if not ok then
            TBH.LogError("ULib deferred clientRPC failed (" .. tostring(item.fn) .. "): " .. tostring(err))
            TBH.Diag("[ULibCompat] deferred clientRPC ERROR (" .. tostring(item.fn) .. "): " .. tostring(err))
        end
        flushed = flushed + 1
    end

    ULibCompat.State.rpcFlushed = (ULibCompat.State.rpcFlushed or 0) + flushed
    TBH.Diag(string.format("[ULibCompat] flushed %d deferred clientRPC(s) to %s", flushed, ply:Nick()))
end

local function EnsureRPCWatchTimer()
    if timer.Exists("TBH.ULibRPCWatch") then return end
    timer.Create("TBH.ULibRPCWatch", 1, 0, function()
        local anyLeft = false
        for ply, q in pairs(ULibCompat.PendingRPCs) do
            if not IsValid(ply) then
                ULibCompat.PendingRPCs[ply] = nil
            elseif istable(q) and #q > 0 then
                if not IsPlayerPending(ply) then
                    FlushRPCQueueFor(ply)
                else
                    anyLeft = true
                end
            else
                ULibCompat.PendingRPCs[ply] = nil
            end
        end
        if not anyLeft then
            timer.Remove("TBH.ULibRPCWatch")
        end
    end)
end

function ULibCompat.HookClientRPC()
    if not SERVER then return end
    if not (istable(_G.ULib) and isfunction(_G.ULib.clientRPC)) then return end
    if ULibCompat.RPCWrapper and _G.ULib.clientRPC == ULibCompat.RPCWrapper then return end

    ULibCompat.OrigClientRPC = _G.ULib.clientRPC

    ULibCompat.RPCWrapper = function(ply, fn, ...)
        local orig = ULibCompat.OrigClientRPC
        if not isfunction(orig) then return end

        local targets, wasBroadcast = ResolveRPCTargets(ply)
        local readyTargets = {}
        local anyBuffered = false

        local nargs = select("#", ...)
        local args = nargs > 0 and { ... } or nil

        for i = 1, #targets do
            local p = targets[i]
            if IsPlayerPending(p) then
                anyBuffered = true
                local q = ULibCompat.PendingRPCs[p]
                if not q then
                    q = {}
                    ULibCompat.PendingRPCs[p] = q
                end
                if #q < 8192 then
                    q[#q + 1] = { fn = fn, args = args, nargs = nargs }
                    ULibCompat.State.rpcBuffered = (ULibCompat.State.rpcBuffered or 0) + 1
                else
                    -- never drop silently: a missing XGUI chunk leaves the menu on "Waiting for server"
                    ULibCompat.State.rpcDropped = (ULibCompat.State.rpcDropped or 0) + 1
                    if ULibCompat.State.rpcDropped == 1 then
                        TBH.LogError("ULib deferred clientRPC queue overflow for " .. tostring(p) .. " - dropping RPCs")
                    end
                end
            elseif IsValid(p) and p:IsPlayer() and not p:IsBot() then
                readyTargets[#readyTargets + 1] = p
            end
        end

        if anyBuffered then
            EnsureRPCWatchTimer()
            if #readyTargets > 0 then
                if nargs > 0 and args then
                    return orig(readyTargets, fn, unpack(args, 1, nargs))
                else
                    return orig(readyTargets, fn)
                end
            end
            return
        end

        if wasBroadcast then
            return orig(nil, fn, ...)
        end
        return orig(ply, fn, ...)
    end

    _G.ULib.clientRPC = ULibCompat.RPCWrapper
end

function ULibCompat.MarkClientsPending(bundle)
    if not SERVER or not istable(bundle) or not bundle.WSID then return end
    -- Only ULib/ULX bundles may pause ULib RPC delivery.  (This used to also trigger for ANY
    -- bundle once ULib existed, which buffered/delayed every ULib RPC - including XGUI's data
    -- chunks - for 20s after each unrelated hotload.)
    if not (bundle.IsULibAddon or bundle.IsULXAddon) then return end

    ULibCompat.HookClientRPC()

    local expire = SysTime() + 20
    local players = player.GetAll()
    for i = 1, #players do
        local p = players[i]
        if IsValid(p) and not p:IsBot() then
            ULibCompat.PendingSync[p] = ULibCompat.PendingSync[p] or {}
            ULibCompat.PendingSync[p][bundle.WSID] = expire
        end
    end
end

local function EnsureSPServerAuthed(ply)
    if not (SERVER and IsValid(ply)) then return end
    if not (istable(_G.ULib) and istable(_G.ULib.ucl) and istable(_G.ULib.ucl.authed)) then return end

    local authed = _G.ULib.ucl.authed
    local uid = ply:UniqueID()
    local fallback = { allow = {}, deny = {}, group = "superadmin", name = ply:Nick() }

    if game.SinglePlayer() then
        -- Client ulib/shared/sh_ucl.lua hardcodes unique_id = "1" in Singleplayer.
        -- Ensure both ply:UniqueID() and "1" exist in ucl.authed so initClientUCL syncs cleanly.
        if uid ~= nil and uid ~= "1" then
            if authed["1"] == nil then
                authed["1"] = authed[uid] or fallback
            elseif authed[uid] == nil then
                authed[uid] = authed["1"]
            end
        elseif authed["1"] == nil then
            authed["1"] = fallback
        end
    elseif ply:IsListenServerHost() and uid ~= nil and not istable(authed[uid]) then
        -- Non-SP listen server host: if ucl.probe errored or ran before Steam auth settled,
        -- ensure the host still has a valid UCL entry so ucl.query / XGUI do not fail silently.
        authed[uid] = fallback
        TBH.Diag("[ULibCompat] seeded missing listen-host UCL entry for " .. tostring(ply:Nick()))
    end
end

local function HasConCommand(name)
    if not (concommand and isfunction(concommand.GetTable)) then return false end
    local tbl = concommand.GetTable()
    return istable(tbl) and tbl[string_lower(name)] ~= nil
end

local function HasNetReceiver(name)
    return istable(net) and istable(net.Receivers) and net.Receivers[string_lower(name)] ~= nil
end

local function SendUCLSnapshotToPlayer(ply)
    if not (SERVER and IsValid(ply) and not ply:IsBot()) then return end
    if not (istable(_G.ULib) and istable(_G.ULib.ucl) and istable(_G.ULib.ucl.authed) and istable(_G.ULib.ucl.groups)) then return end
    if not isfunction(_G.ULib.clientRPC) then return end
    pcall(_G.ULib.clientRPC, ply, "ULib.ucl.initClientUCL", _G.ULib.ucl.authed, _G.ULib.ucl.groups)
    pcall(_G.ULib.clientRPC, ply, "hook.Call", _G.ULib.HOOK_UCLCHANGED or "UCLChanged")
end

local function VerifyULibWiring(bundle)
    local warnings = {}
    local st = ULibCompat.GetStatus and ULibCompat.GetStatus() or nil
    if not istable(st) then return end

    if SERVER then
        if st.ulibLoaded then
            if not st.hasCmdRoute then warnings[#warnings + 1] = "missing server concommand '_u'" end
            if not st.hasPlayerSayHook then warnings[#warnings + 1] = "missing PlayerSay hook 'ULib_saycmd'" end
        end
        if st.ulxLoaded then
            if not st.hasCmdULX then warnings[#warnings + 1] = "missing server concommand 'ulx'" end
            if not st.hasAddUserCmd then warnings[#warnings + 1] = "missing translated command 'ulx adduser'" end
        end
        if st.xguiLoaded then
            if not st.hasMenuSayCmd then warnings[#warnings + 1] = "missing ULib.sayCmds['!menu ']" end
            if not st.hasXGuiSvCmds then warnings[#warnings + 1] = "missing xgui.cmds['getInstalled']" end
            if not st.hasCmdXGUI then warnings[#warnings + 1] = "missing server concommand '_xgui'" end
        end
    else
        if st.ulibLoaded and not st.hasURPCReceiver then
            warnings[#warnings + 1] = "missing client net receiver 'URPC'"
        end
        if st.ulxLoaded and not st.hasCmdULX then
            warnings[#warnings + 1] = "missing client concommand 'ulx'"
        end
    end

    if #warnings > 0 then
        local msg = "[ULibCompat] WARNING (" .. (SERVER and "SERVER" or "CLIENT") .. "): " .. table.concat(warnings, "; ")
        TBH.Diag(msg)
        TBH.LogError(msg)
        if istable(bundle) and isfunction(bundle.Error) then
            bundle:Error(msg)
        end
    end
end

local function MirrorSPClientAuthed(lp)
    if not (CLIENT and game.SinglePlayer()) then return end
    if not (istable(_G.ULib) and istable(_G.ULib.ucl) and istable(_G.ULib.ucl.authed)) then return end

    local authed = _G.ULib.ucl.authed
    if istable(authed["1"]) then return end

    local candidate
    if IsValid(lp) then
        local uid = lp:UniqueID()
        if uid ~= nil and istable(authed[uid]) then
            candidate = authed[uid]
        end
    end

    if not candidate then
        for _, v in pairs(authed) do
            if istable(v) then
                candidate = v
                break
            end
        end
    end

    if istable(candidate) then
        authed["1"] = candidate
    end
end

local function IsClientUCLReady(lp)
    if not IsValid(lp) then return false end
    if not (istable(_G.ULib) and istable(_G.ULib.ucl)) then return true end

    local ucl = _G.ULib.ucl
    if not (istable(ucl.authed) and istable(ucl.groups)) then return false end

    if game.SinglePlayer() then
        MirrorSPClientAuthed(lp)
    end

    local uid = game.SinglePlayer() and "1" or lp:UniqueID()
    if uid == nil or not istable(ucl.authed[uid]) then
        return false
    end

    local group = isfunction(lp.GetUserGroup) and lp:GetUserGroup() or ""
    if group ~= "" and ucl.groups[group] == nil then
        return false
    end

    return true
end

local function SeedFallbackSPClientUCL(lp)
    if not (CLIENT and game.SinglePlayer() and IsValid(lp)) then return end
    if not (istable(_G.ULib) and istable(_G.ULib.ucl)) then return end

    local ucl = _G.ULib.ucl
    ucl.groups = istable(ucl.groups) and ucl.groups or {}
    if not istable(ucl.groups["user"]) then
        ucl.groups["user"] = { allow = {}, inherit_from = nil }
    end
    if not istable(ucl.groups["admin"]) then
        ucl.groups["admin"] = { allow = {}, inherit_from = "user" }
    end
    if not istable(ucl.groups["superadmin"]) then
        ucl.groups["superadmin"] = { allow = {}, inherit_from = "admin" }
    end

    ucl.authed = istable(ucl.authed) and ucl.authed or {}
    if not istable(ucl.authed["1"]) then
        ucl.authed["1"] = {
            allow = {},
            deny = {},
            group = "superadmin",
            name = lp:Nick(),
        }
    end

    TBH.Diag("[ULibCompat] seeded fallback Singleplayer client UCL entry ['1'] for XGUI init")
end

ULibCompat.ClientUCLWaiters = ULibCompat.ClientUCLWaiters or {}

local function NotifyClientUCLWaiters()
    local waiters = ULibCompat.ClientUCLWaiters
    if not istable(waiters) then return end
    for id, fn in pairs(waiters) do
        if isfunction(fn) then
            local ok, done = pcall(fn)
            if not ok or done then
                waiters[id] = nil
            end
        else
            waiters[id] = nil
        end
    end
end

function ULibCompat.HookClientUCL()
    if not CLIENT then return end
    if not (istable(_G.ULib) and istable(_G.ULib.ucl) and isfunction(_G.ULib.ucl.initClientUCL)) then return end
    if ULibCompat.InitClientUCLWrapper and _G.ULib.ucl.initClientUCL == ULibCompat.InitClientUCLWrapper then return end

    ULibCompat.OrigInitClientUCL = _G.ULib.ucl.initClientUCL
    ULibCompat.InitClientUCLWrapper = function(authed, groups)
        local orig = ULibCompat.OrigInitClientUCL
        if isfunction(orig) then
            orig(authed, groups)
        end
        if game.SinglePlayer() then
            MirrorSPClientAuthed(LocalPlayer())
        end
        timer.Simple(0, NotifyClientUCLWaiters)
    end
    _G.ULib.ucl.initClientUCL = ULibCompat.InitClientUCLWrapper
end

local function FireULibReadyForPlayer(ply, bundle)
    if not (IsValid(ply) and not ply:IsBot()) then return end

    local ulibReadyHook = (istable(_G.ULib) and _G.ULib.HOOK_LOCALPLAYERREADY) or "ULibLocalPlayerReady"

    if istable(_G.ULib) and istable(_G.ULib.ucl) and isfunction(_G.ULib.ucl.probe) then
        local okProbe, errProbe = pcall(_G.ULib.ucl.probe, ply)
        if not okProbe then
            if istable(bundle) then bundle:Error("ULib.ucl.probe failed: " .. tostring(errProbe)) end
            TBH.LogError("ULib.ucl.probe failed for " .. ply:Nick() .. ": " .. tostring(errProbe))
            TBH.Diag("[ULibCompat] ucl.probe ERROR: " .. tostring(errProbe))
        end
    end

    EnsureSPServerAuthed(ply)

    local bid = istable(bundle) and bundle.ID or 0
    ply.TBH_ULibReadyForBundle = ply.TBH_ULibReadyForBundle or {}
    if not ply.TBH_ULibReadyForBundle[bid] then
        ply.TBH_ULibReadyForBundle[bid] = true
        ply.ulib_ready = true
        if _G.hook and isfunction(_G.hook.Call) then
            local okHook, errHook = pcall(_G.hook.Call, ulibReadyHook, nil, ply)
            if not okHook then
                if istable(bundle) then bundle:Error(ulibReadyHook .. " failed: " .. tostring(errHook)) end
                TBH.LogError("Server " .. tostring(ulibReadyHook) .. " failed: " .. tostring(errHook))
                TBH.Diag("[ULibCompat] SERVER " .. tostring(ulibReadyHook) .. " ERROR: " .. tostring(errHook))
            end
        end
    end
end

function ULibCompat.OnClientBundleReady(ply, wsid)
    if not SERVER or not IsValid(ply) or ply:IsBot() then return end

    local pmap = ULibCompat.PendingSync and ULibCompat.PendingSync[ply]
    if istable(pmap) and wsid then
        pmap[wsid] = nil
    end

    local entry = TBH.Server and TBH.Server.Mounted and TBH.Server.Mounted[wsid]
    local bundle = istable(entry) and entry.bundle or nil

    timer.Simple(0.1, function()
        if not IsValid(ply) then return end

        if not IsPlayerPending(ply) then
            FlushRPCQueueFor(ply)
        end

        if not (istable(_G.ULib) or istable(_G.ulx)) then return end
        if not istable(bundle) or bundle.Unloaded then return end

        if bundle.IsULibAddon or bundle.IsULXAddon then
            FireULibReadyForPlayer(ply, bundle)
            if istable(_G.ulx) and isfunction(_G.ulx.populate) then
                local okPop, errPop = pcall(_G.ulx.populate)
                if not okPop then
                    TBH.LogError("ulx.populate failed: " .. tostring(errPop))
                    TBH.Diag("[ULibCompat] ulx.populate ERROR: " .. tostring(errPop))
                end
            end
            SendUCLSnapshotToPlayer(ply)
        end
    end)
end

-- Client: XGUI's getChunk does table.Empty(xgui.data[datatype]) with no nil check.  If the server
-- sends a data type whose client module never registered (typical after a hotload), the FIRST chunk
-- errors, xgui.chunkbox:Progress() never runs and the menu sits on "Waiting for server" forever.
-- This wrapper creates the missing table and always advances the progress bar.
function ULibCompat.GuardXGUIChunks()
    if not CLIENT then return end
    local x = _G.xgui
    if not (istable(x) and isfunction(x.getChunk)) then return end
    if x.getChunk == ULibCompat.ChunkGuard then return end

    local orig = x.getChunk
    ULibCompat.OrigGetChunk = orig

    ULibCompat.ChunkGuard = function(flag, datatype, data)
        local xg = _G.xgui
        if istable(xg) and istable(xg.data) and datatype ~= nil and flag ~= 7 and xg.data[datatype] == nil then
            xg.data[datatype] = {}
            TBH.Diag("[ULibCompat] xgui.getChunk: created missing xgui.data." .. tostring(datatype))
        end

        local ok, err = pcall(orig, flag, datatype, data)
        if not ok then
            TBH.LogError("xgui.getChunk(" .. tostring(datatype) .. ", flag " .. tostring(flag) .. ") failed: " .. tostring(err))
            TBH.Diag("[ULibCompat] xgui.getChunk ERROR (" .. tostring(datatype) .. "): " .. tostring(err))
            -- keep the progress bar moving so the menu can finish loading the remaining data
            local cb = istable(xg) and xg.chunkbox
            if xg and xg.expectingdata and cb and isfunction(cb.Progress) then
                pcall(cb.Progress, cb, datatype)
            end
        end
    end

    x.getChunk = ULibCompat.ChunkGuard
end

function ULibCompat.SyncPlayers(bundle)
    if not (bundle.IsULibAddon or bundle.IsULXAddon or istable(_G.ULib)) then return end

    if SERVER then
        ULibCompat.HookClientRPC()

        local playersNow = player.GetAll()
        for i = 1, #playersNow do
            local ply = playersNow[i]
            if IsValid(ply) and not ply:IsBot() then
                if istable(_G.ULib) and istable(_G.ULib.ucl) and isfunction(_G.ULib.ucl.probe) then
                    local okProbe, errProbe = pcall(_G.ULib.ucl.probe, ply)
                    if not okProbe then
                        TBH.LogError("ULib.ucl.probe failed: " .. tostring(errProbe))
                    end
                end
                EnsureSPServerAuthed(ply)
            end
        end

        timer.Simple(0.25, function()
            if bundle.Unloaded then return end
            if istable(_G.ulx) and isfunction(_G.ulx.populate) then
                local okPop, errPop = pcall(_G.ulx.populate)
                if not okPop then
                    TBH.LogError("ulx.populate failed: " .. tostring(errPop))
                end
            end
        end)

        -- Fallback in case client-side init finishes slowly or didn't ACK via net
        timer.Simple(6.0, function()
            if bundle.Unloaded then return end
            local players = player.GetAll()
            for i = 1, #players do
                local p = players[i]
                if IsValid(p) and not p:IsBot() then
                    local pmap = ULibCompat.PendingSync and ULibCompat.PendingSync[p]
                    if istable(pmap) and bundle.WSID then pmap[bundle.WSID] = nil end
                    if not IsPlayerPending(p) then FlushRPCQueueFor(p) end
                    FireULibReadyForPlayer(p, bundle)
                end
            end
        end)
    end

    if CLIENT then
        ULibCompat.HookClientUCL()
        ULibCompat.GuardXGUIChunks()

        local timerId = "TBH.ULibClientReady." .. tostring(bundle.ID)
        local uclHookId = "TBH.ULibClientReady." .. tostring(bundle.ID)
        local uclChangedEvent = (istable(_G.ULib) and _G.ULib.HOOK_UCLCHANGED) or "UCLChanged"
        local attempts = 0
        local errorCount = 0

        local function CleanupWaiters()
            timer.Remove(timerId)
            ULibCompat.ClientUCLWaiters[uclHookId] = nil
            if _G.hook and isfunction(_G.hook.Remove) then
                _G.hook.Remove(uclChangedEvent, uclHookId)
            end
        end

        local function EnsureClientXGUIReady(allowSPFallback)
            if bundle.Unloaded then
                CleanupWaiters()
                return true
            end

            local lp = LocalPlayer()
            if not IsValid(lp) then return false end

            ULibCompat.GuardXGUIChunks()

            if not IsClientUCLReady(lp) then
                if allowSPFallback and game.SinglePlayer() then
                    SeedFallbackSPClientUCL(lp)
                end
                if not IsClientUCLReady(lp) then
                    return false
                end
            end

            if _G.SKIN == nil and _G.derma and isfunction(_G.derma.GetDefaultSkin) then
                local okSkin, defSkin = pcall(_G.derma.GetDefaultSkin)
                if okSkin and istable(defSkin) then
                    _G.SKIN = defSkin
                end
            end

            if not bundle.ClientSentULibClReady then
                bundle.ClientSentULibClReady = true
                RunConsoleCommand("ulib_cl_ready")
            end

            if istable(_G.ULib) and isfunction(_G.ULib.localPlayerReady) then
                local okLP, errLP = pcall(_G.ULib.localPlayerReady, lp)
                if not okLP then
                    bundle:Error("ULib.localPlayerReady failed: " .. tostring(errLP))
                    TBH.LogError("ULib.localPlayerReady failed: " .. tostring(errLP))
                end
            end

            local ulibReadyHook = (istable(_G.ULib) and _G.ULib.HOOK_LOCALPLAYERREADY) or "ULibLocalPlayerReady"
            if not bundle.ClientULibReadyFired and _G.hook and isfunction(_G.hook.Call) then
                local okHook, errHook = pcall(_G.hook.Call, ulibReadyHook, nil, lp)
                if not okHook then
                    errorCount = errorCount + 1
                    bundle:Error("CLIENT " .. tostring(ulibReadyHook) .. " failed: " .. tostring(errHook))
                    TBH.LogError("CLIENT " .. tostring(ulibReadyHook) .. " failed: " .. tostring(errHook))
                    TBH.Diag("[ULibCompat] CLIENT " .. tostring(ulibReadyHook) .. " ERROR: " .. tostring(errHook))
                    if errorCount >= 2 then
                        CleanupWaiters()
                        return true
                    end
                    return false
                end

                bundle.ClientULibReadyFired = true
                TBH.Diag(string.format("[ULibCompat] CLIENT %s succeeded (xgui.initialized=%s, anchor=%s)",
                    tostring(ulibReadyHook),
                    tostring(istable(_G.xgui) and _G.xgui.initialized),
                    tostring(istable(_G.xgui) and IsValid(_G.xgui.anchor))))
            end

            -- Defense-in-depth: if ULX/XGUI exists on client but InitXGUI didn't run
            -- (for instance if an earlier hook aborted ULibLocalPlayerReady), invoke xgui.init directly.
            if istable(_G.xgui) and not _G.xgui.initialized and isfunction(_G.xgui.init) then
                TBH.Diag("[ULibCompat] xgui.initialized still false after hook call - invoking xgui.init(lp) directly")
                local okInit, errInit = pcall(_G.xgui.init, lp)
                if not okInit then
                    bundle:Error("Direct xgui.init failed: " .. tostring(errInit))
                    TBH.LogError("Direct xgui.init failed: " .. tostring(errInit))
                end
            end

            if istable(_G.xgui) and _G.xgui.initialized and not _G.xgui.isInstalled then
                RunConsoleCommand("_xgui", "getInstalled")
                timer.Simple(0.75, function()
                    if not bundle.Unloaded and istable(_G.xgui) and _G.xgui.initialized and not _G.xgui.isInstalled then
                        RunConsoleCommand("_xgui", "getInstalled")
                    end
                end)
            end

            ULibCompat.InstallClientXGUIGuard()

            CleanupWaiters()
            return true
        end

        if not EnsureClientXGUIReady(false) then
            TBH.Diag("[ULibCompat] deferring CLIENT ULibLocalPlayerReady until UCL sync arrives...")

            ULibCompat.ClientUCLWaiters[uclHookId] = function()
                return EnsureClientXGUIReady(false)
            end

            if _G.hook and isfunction(_G.hook.Add) then
                _G.hook.Add(uclChangedEvent, uclHookId, function()
                    EnsureClientXGUIReady(false)
                end)
            end

            timer.Create(timerId, 0.25, 40, function()
                attempts = attempts + 1
                local allowFallback = (attempts >= 16)
                if EnsureClientXGUIReady(allowFallback) then
                    CleanupWaiters()
                elseif attempts >= 40 then
                    TBH.Diag("[ULibCompat] CLIENT ULibLocalPlayerReady timed out waiting for UCL sync")
                    CleanupWaiters()
                end
            end)
        end
    end
end

-- Client guard on xgui.show / xgui.toggle so !menu / ulx menu can never fail silently
-- due to uninitialized XGUI, missing _xgui handshake, or a wedged xlib animation queue.
function ULibCompat.InstallClientXGUIGuard()
    if not CLIENT then return end
    local xg = _G.xgui
    if not (istable(xg) and isfunction(xg.show) and isfunction(xg.toggle)) then return end
    if ULibCompat.GuardedXGUI == xg then return end

    local origShow   = xg.show
    local origToggle = xg.toggle

    local function EnsureReadyBeforeShow()
        local lp = LocalPlayer()
        if game.SinglePlayer() and IsValid(lp) then
            SeedFallbackSPClientUCL(lp)
        end

        if _G.SKIN == nil and _G.derma and isfunction(_G.derma.GetDefaultSkin) then
            local okSkin, defSkin = pcall(_G.derma.GetDefaultSkin)
            if okSkin and istable(defSkin) then
                _G.SKIN = defSkin
            end
        end

        if not game.SinglePlayer() and IsValid(lp) and istable(_G.ULib) and istable(_G.ULib.ucl) and istable(_G.ULib.ucl.authed) then
            if not istable(_G.ULib.ucl.authed[lp:UniqueID()]) then
                TBH.Diag("[ULibCompat] client UCL entry missing on XGUI open - requesting ulib_cl_ready")
                RunConsoleCommand("ulib_cl_ready")
            end
        end

        if (not xg.initialized or not IsValid(xg.anchor)) and isfunction(xg.init) and IsValid(lp) then
            TBH.Diag("[ULibCompat] xgui.show/toggle self-healing uninitialized XGUI")
            pcall(xg.init, lp)
        end

        if xg.initialized and not xg.isInstalled then
            TBH.Diag("[ULibCompat] XGUI not marked installed yet - requesting _xgui getInstalled")
            RunConsoleCommand("_xgui", "getInstalled")
        end

        -- Unstick xlib.animRunning if an earlier animation ended abruptly or left
        -- xgui.anchor hidden or stuck invisible (alpha < 20).
        local xl = _G.xlib
        if istable(xl) and IsValid(xg.anchor) and (not xg.anchor:IsVisible() or xg.anchor:GetAlpha() < 20) then
            if xl.animRunning == true or (istable(xl.animRunning) and istable(xl.activeAnims) and #xl.activeAnims == 0) then
                xl.animRunning = nil
            end
        end
    end

    local function EnsureVisibleAfterOpen()
        if IsValid(xg.anchor) and xg.isInstalled then
            if not xg.anchor:IsVisible() then
                xg.anchor:SetVisible(true)
            end
            xg.anchor:MoveToFront()

            timer.Simple(0.35, function()
                if IsValid(xg.anchor) and xg.anchor:IsVisible() and xg.anchor:GetAlpha() < 20 then
                    xg.anchor:SetAlpha(255)
                end
            end)
        end
    end

    xg.show = function(tabname)
        EnsureReadyBeforeShow()
        local ok, err = pcall(origShow, tabname)
        if not ok then
            TBH.LogError("xgui.show failed: " .. tostring(err))
            TBH.Diag("[ULibCompat] xgui.show ERROR: " .. tostring(err))
        end

        EnsureVisibleAfterOpen()
    end

    xg.toggle = function(tabname)
        EnsureReadyBeforeShow()
        if not IsValid(xg.anchor) then
            TBH.NotifyLocally("XGUI is still initializing - try !menu again in a moment", 3)
            return
        end

        -- Avoid calling origToggle() on the same frame as _xgui getInstalled before the server replies.
        if xg.initialized and not xg.isInstalled and not xg.offlineMode then
            TBH.NotifyLocally("Connecting XGUI to server...", 2)
            timer.Simple(0.4, function()
                if IsValid(xg.anchor) and xg.isInstalled then
                    xg.show(tabname)
                else
                    local okRetry, errRetry = pcall(origToggle, tabname)
                    if not okRetry then
                        TBH.LogError("xgui.toggle retry failed: " .. tostring(errRetry))
                    end
                end
            end)
            return
        end

        -- If the anchor is marked visible but faded out (alpha < 20), force show instead of hiding.
        if xg.anchor:IsVisible() and xg.anchor:GetAlpha() < 20 then
            return xg.show(tabname)
        end

        local ok, err = pcall(origToggle, tabname)
        if not ok then
            TBH.LogError("xgui.toggle failed: " .. tostring(err))
            TBH.Diag("[ULibCompat] xgui.toggle ERROR: " .. tostring(err))
            return
        end

        if IsValid(xg.anchor) and xg.anchor:IsVisible() then
            EnsureVisibleAfterOpen()
        end
    end

    ULibCompat.GuardedXGUI = xg
    TBH.Diag("[ULibCompat] installed client XGUI show/toggle self-heal guard")
end

function ULibCompat.PostInit(bundle)
    if SERVER then
        ULibCompat.HookClientRPC()
    elseif CLIENT then
        ULibCompat.HookClientUCL()
        ULibCompat.InstallClientXGUIGuard()
    end

    if not (bundle.IsULibAddon or bundle.IsULXAddon or istable(_G.ULib) or istable(_G.ulx)) then return end

    -- Ensure hookSandboxes & priorities are valid after ULib/ULX load
    ULibCompat.RefreshAllHookSandboxes()

    -- If ULib just loaded and previously mounted bundles (e.g. ULX hotloaded first!)
    -- have un-executed ulib/modules/* scripts, run them now AND replay Initialize hooks.
    if bundle.IsULibAddon and istable(_G.ULib) then
        for _, other in pairs(TBH.Bundles or {}) do
            if other ~= bundle and not other.Unloaded and ULibCompat.HasTreePath(other, "lua", "ulib", "modules") then
                RunBundleULibModules(other)
                if ULibCompat.IsULXBundle(other) then
                    other.IsULXAddon = true
                    ULibCompat.State.ulxBundles[other.ID] = other
                end
                if isfunction(other.CallHooks) then
                    pcall(other.CallHooks, other, "Initialize")
                    if SERVER then
                        for _, ply in ipairs(player.GetAll()) do
                            if IsValid(ply) then
                                pcall(other.CallHooks, other, "PlayerAuthed", ply, ply:SteamID(), tostring(ply:UniqueID()))
                                pcall(other.CallHooks, other, "PlayerInitialSpawn", ply, false)
                            end
                        end
                    end
                end
                ULibCompat.SyncPlayers(other)
            end
        end
    end

    -- Track ulx.HOOK_ULXDONELOADING so listen servers never leave XGUI_PostInitServer unexecuted.
    if SERVER and istable(_G.ulx) and isstring(_G.ulx.HOOK_ULXDONELOADING) and _G.hook and isfunction(_G.hook.Add) then
        local doneEvent = _G.ulx.HOOK_ULXDONELOADING
        _G.hook.Add(doneEvent, "TBH.ULXDoneLoadingTrack", function()
            ULibCompat.State.ulxDoneLoadingFired = true
        end, _G.HOOK_MONITOR_HIGH or -2)

        if not ULibCompat.State.ulxDoneLoadingFired then
            timer.Simple(1.5, function()
                if not ULibCompat.State.ulxDoneLoadingFired and istable(_G.ulx) and isfunction(_G.hook.Call) then
                    TBH.Diag("[ULibCompat] firing deferred " .. tostring(doneEvent) .. " for XGUI post-init")
                    ULibCompat.State.ulxDoneLoadingFired = true
                    pcall(_G.hook.Call, doneEvent, nil)
                end
            end)
        end
    end

    -- Server defense-in-depth: ensure XGUI server init (!menu say command & _xgui) is registered
    -- regardless of whether ULib or ULX finished second.
    if SERVER and istable(_G.xgui) and isfunction(_G.xgui.init) then
        local missingMenu = (not istable(_G.ULib) or not istable(_G.ULib.sayCmds) or _G.ULib.sayCmds["!menu "] == nil)
        local missingCmds = (not istable(_G.xgui.cmds) or _G.xgui.cmds["getInstalled"] == nil)
        if missingMenu or missingCmds then
            TBH.Diag("[ULibCompat] SERVER XGUI init missing after ULib/ULX load - invoking xgui.init()")
            local okX, errX = pcall(_G.xgui.init)
            if not okX then
                bundle:Error("Server xgui.init failed: " .. tostring(errX))
                TBH.LogError("Server xgui.init failed: " .. tostring(errX))
            end
        end
    end

    ULibCompat.SyncPlayers(bundle)
    timer.Simple(0.5, function()
        if not bundle.Unloaded then
            VerifyULibWiring(bundle)
        end
    end)
end

--------------------------------------------------------------------------------
-- Diagnostics helper & command
--------------------------------------------------------------------------------

function ULibCompat.GetStatus()
    local h = _G.hook
    local hasULibHookLib = istable(h) and isfunction(h.GetULibTable)
    local ulibLoaded = istable(_G.ULib)
    local ulxLoaded  = istable(_G.ulx)
    local xguiLoaded = istable(_G.xgui)

    local counts = { [-2] = 0, [-1] = 0, [0] = 0, [1] = 0, [2] = 0, total = 0 }
    local hasPlayerSayHook = false
    if hasULibHookLib then
        local okU, uTbl = pcall(h.GetULibTable)
        if okU and istable(uTbl) then
            for event, prios in pairs(uTbl) do
                if istable(prios) then
                    for prio, ids in pairs(prios) do
                        if istable(ids) then
                            local c = table.Count(ids)
                            counts[prio] = (counts[prio] or 0) + c
                            counts.total = counts.total + c
                            if event == "PlayerSay" then
                                for id in pairs(ids) do
                                    if string.find(tostring(id), "ULib_saycmd", 1, true) then
                                        hasPlayerSayHook = true
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    elseif istable(h) and isfunction(h.GetTable) then
        local okT, gTbl = pcall(h.GetTable)
        if okT and istable(gTbl) then
            for event, ids in pairs(gTbl) do
                if istable(ids) then
                    counts.total = counts.total + table.Count(ids)
                    if event == "PlayerSay" then
                        for id in pairs(ids) do
                            if string.find(tostring(id), "ULib_saycmd", 1, true) then
                                hasPlayerSayHook = true
                            end
                        end
                    end
                end
            end
        end
    end

    local xguiInitialized = xguiLoaded and (_G.xgui.initialized == true) or false
    local xguiInstalled   = xguiLoaded and (_G.xgui.isInstalled == true) or false
    local xguiAnchorValid = xguiLoaded and IsValid(_G.xgui.anchor) or false
    local xguiAnchorVis   = xguiAnchorValid and _G.xgui.anchor:IsVisible() or false
    local xguiAnchorAlpha = xguiAnchorValid and _G.xgui.anchor:GetAlpha() or -1
    local xlibAnimState   = istable(_G.xlib) and tostring(_G.xlib.animRunning) or "n/a"
    local hasMenuSayCmd   = ulibLoaded and istable(_G.ULib.sayCmds) and (_G.ULib.sayCmds["!menu "] ~= nil) or false
    local hasXGuiSvCmds   = xguiLoaded and istable(_G.xgui.cmds) and (_G.xgui.cmds["getInstalled"] ~= nil) or false
    local hasCmdRoute     = HasConCommand("_u")
    local hasCmdULX       = HasConCommand("ulx")
    local hasCmdXGUI      = HasConCommand("_xgui")
    local hasCmdClReady   = HasConCommand("ulib_cl_ready")
    local hasURPCReceiver = CLIENT and HasNetReceiver("URPC") or false
    local hasAddUserCmd   = ulibLoaded and istable(_G.ULib.cmds) and istable(_G.ULib.cmds.translatedCmds) and (_G.ULib.cmds.translatedCmds["ulx adduser"] ~= nil) or false
    local uclGroupCount   = (ulibLoaded and istable(_G.ULib.ucl) and istable(_G.ULib.ucl.groups)) and table.Count(_G.ULib.ucl.groups) or 0
    local uclAuthedCount  = (ulibLoaded and istable(_G.ULib.ucl) and istable(_G.ULib.ucl.authed)) and table.Count(_G.ULib.ucl.authed) or 0

    local uclClientAuthed = false
    if CLIENT and ulibLoaded and istable(_G.ULib.ucl) and istable(_G.ULib.ucl.authed) then
        local lp = LocalPlayer()
        local uid = game.SinglePlayer() and "1" or (IsValid(lp) and lp:UniqueID() or nil)
        uclClientAuthed = (uid ~= nil and istable(_G.ULib.ucl.authed[uid]))
    end

    return {
        ulibLoaded = ulibLoaded,
        ulxLoaded = ulxLoaded,
        xguiLoaded = xguiLoaded,
        xguiInitialized = xguiInitialized,
        xguiInstalled = xguiInstalled,
        xguiAnchorValid = xguiAnchorValid,
        xguiAnchorVis = xguiAnchorVis,
        xguiAnchorAlpha = xguiAnchorAlpha,
        xlibAnimState = xlibAnimState,
        hasMenuSayCmd = hasMenuSayCmd,
        hasPlayerSayHook = hasPlayerSayHook,
        hasXGuiSvCmds = hasXGuiSvCmds,
        hasCmdRoute = hasCmdRoute,
        hasCmdULX = hasCmdULX,
        hasCmdXGUI = hasCmdXGUI,
        hasCmdClReady = hasCmdClReady,
        hasURPCReceiver = hasURPCReceiver,
        hasAddUserCmd = hasAddUserCmd,
        uclGroupCount = uclGroupCount,
        uclAuthedCount = uclAuthedCount,
        uclClientAuthed = uclClientAuthed,
        ulxDoneLoadingFired = ULibCompat.State.ulxDoneLoadingFired == true,
        hasULibHookLib = hasULibHookLib,
        hookCounts = counts,
        reinitCount = ULibCompat.State.hookReinitCount,
        lastMigrated = ULibCompat.State.lastMigratedHooks,
        loadedModules = table.Count(ULibCompat.State.loadedModules),
        rpcBuffered = ULibCompat.State.rpcBuffered or 0,
        rpcFlushed = ULibCompat.State.rpcFlushed or 0,
    }
end

concommand.Add("hotloader_ulib_status", function(ply)
    if SERVER and IsValid(ply) and not ply:IsSuperAdmin() and not ply:IsListenServerHost() then return end

    local st = ULibCompat.GetStatus()
    local realm = SERVER and "SERVER" or "CLIENT"

    TBH.Msg("=== ULib / ULX Compatibility Status (" .. realm .. ") ===")
    TBH.Msg("  ULib loaded:        " .. tostring(st.ulibLoaded) .. (st.ulibLoaded and _G.ULib.VERSION and (" (v" .. tostring(_G.ULib.VERSION) .. ")") or ""))
    TBH.Msg("  ULX loaded:         " .. tostring(st.ulxLoaded) .. " (adduser=" .. tostring(st.hasAddUserCmd) .. ", ulxDone=" .. tostring(st.ulxDoneLoadingFired) .. ")")
    TBH.Msg("  XGUI loaded:        " .. tostring(st.xguiLoaded))
    TBH.Msg("  UCL tables:         groups=" .. tostring(st.uclGroupCount) .. ", authed=" .. tostring(st.uclAuthedCount))
    TBH.Msg("  ULib hook library:  " .. tostring(st.hasULibHookLib) .. " (reinits=" .. st.reinitCount .. ", lastMigrated=" .. st.lastMigrated .. ")")
    TBH.Msg(string.format("  Hooks total=%d  [MON_HI=%d, HI=%d, NORM=%d, LO=%d, MON_LO=%d]",
        st.hookCounts.total, st.hookCounts[-2] or 0, st.hookCounts[-1] or 0, st.hookCounts[0] or 0, st.hookCounts[1] or 0, st.hookCounts[2] or 0))
    TBH.Msg("  Modules executed:   " .. tostring(st.loadedModules))
    if SERVER then
        TBH.Msg("  Commands:           ulx=" .. tostring(st.hasCmdULX) .. ", _u=" .. tostring(st.hasCmdRoute) .. ", _xgui=" .. tostring(st.hasCmdXGUI) .. ", ulib_cl_ready=" .. tostring(st.hasCmdClReady))
        TBH.Msg("  XGUI server ready:  !menu=" .. tostring(st.hasMenuSayCmd) .. ", sayHook=" .. tostring(st.hasPlayerSayHook) .. ", _xguiCmd=" .. tostring(st.hasXGuiSvCmds))
        TBH.Msg("  Deferred RPCs:      buffered=" .. tostring(st.rpcBuffered) .. ", flushed=" .. tostring(st.rpcFlushed))
    else
        TBH.Msg("  Commands/Net:       ulx=" .. tostring(st.hasCmdULX) .. ", URPC=" .. tostring(st.hasURPCReceiver))
        TBH.Msg("  XGUI client ready:  initialized=" .. tostring(st.xguiInitialized) .. ", installed=" .. tostring(st.xguiInstalled) .. ", anchor=" .. tostring(st.xguiAnchorValid) .. ", visible=" .. tostring(st.xguiAnchorVis) .. ", alpha=" .. tostring(st.xguiAnchorAlpha) .. ", anim=" .. tostring(st.xlibAnimState) .. ", uclAuthed=" .. tostring(st.uclClientAuthed))
    end
end)

-- Server: show where ULib RPC delivery stands (use when the XGUI menu says "Waiting for server")
concommand.Add("hotloader_rpcstatus", function(ply)
    if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end
    if not SERVER then return end

    local st = ULibCompat.State or {}
    MsgN(string.format("[Hotloader] ULib RPC: buffered=%d flushed=%d dropped=%d  wrapperInstalled=%s",
        st.rpcBuffered or 0, st.rpcFlushed or 0, st.rpcDropped or 0,
        tostring(ULibCompat.RPCWrapper ~= nil and istable(_G.ULib) and _G.ULib.clientRPC == ULibCompat.RPCWrapper)))

    local now = SysTime()
    for _, p in ipairs(player.GetAll()) do
        local q = ULibCompat.PendingRPCs and ULibCompat.PendingRPCs[p]
        local pend = {}
        local pmap = ULibCompat.PendingSync and ULibCompat.PendingSync[p]
        if istable(pmap) then
            for wsid, exp in pairs(pmap) do
                if exp > now then pend[#pend + 1] = tostring(wsid) .. " (" .. math.Round(exp - now, 1) .. "s)" end
            end
        end
        MsgN(string.format("  %s: queued=%d pendingBundles=[%s]", p:Nick(), istable(q) and #q or 0, table.concat(pend, ", ")))
    end
end)
