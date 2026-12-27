-- Optional binary module detection: gmsv_workshop (SERVER) & gmaunmount (SERVER/CLIENT).
--
-- Module files are platform specific.  GMod only ever loads the one that matches the
-- running branch, so we only ever look for / require THAT file:
--   64-bit (Windows default since Dec 2026) : *_win64.dll (Windows)  *_linux64.dll (Linux)
--   32-bit (opt-in launch option)           : *_win32.dll (Windows)  *_linux.dll   (Linux)
--
-- Crash isolation: create  garrysmod/data/hotloader_nomodules.txt  (any content) and
-- Hotloader will not load ANY binary module (the addon still works, soft-unload only).

-- "win32" / "win64" / "linux" / "linux64" / "osx" / "osx64"
function TBH.ModuleSuffix()
    local is64 = (jit and jit.arch == "x64") or false
    if system.IsWindows() then return is64 and "win64" or "win32" end
    if system.IsLinux() then return is64 and "linux64" or "linux" end
    return is64 and "osx64" or "osx"
end

function TBH.ModuleFileName(name, realmPrefix)
    local prefix = realmPrefix or (SERVER and "gmsv" or "gmcl")
    return prefix .. "_" .. name .. "_" .. TBH.ModuleSuffix() .. ".dll"
end

function TBH.ModulesDisabled()
    return file.Exists("hotloader_nomodules.txt", "DATA")
end

-- Crash breadcrumbs: written (and closed) BEFORE a module is loaded, so if the game dies inside a DLL the
-- last line of garrysmod/data/hotloader_modload.txt names the module that was loading.
function TBH.ModLoadLog(msg)
    pcall(file.Append, "hotloader_modload.txt", os.date("%H:%M:%S ") .. (SERVER and "[SV] " or "[CL] ") .. msg .. "\n")
end

local function ModuleDisabledBySwitch(name)
    if TBH.ModulesDisabled() then
        return true, "disabled by data/hotloader_nomodules.txt"
    end
    if file.Exists("hotloader_no_" .. name .. ".txt", "DATA") then
        return true, "disabled by data/hotloader_no_" .. name .. ".txt"
    end
    return false
end

local function InspectBinaryModule(name, realmPrefix)
    local disabled, reason = ModuleDisabledBySwitch(name)
    local dll = "lua/bin/" .. TBH.ModuleFileName(name, realmPrefix)
    local onDisk = file.Exists(dll, "MOD") or file.Exists(dll, "GAME")
    local engineReports = nil

    if util and isfunction(util.IsBinaryModuleInstalled) then
        local okI, res = pcall(util.IsBinaryModuleInstalled, name)
        if okI then
            engineReports = (res == true)
        end
    end

    if disabled then
        return false, reason, onDisk, engineReports
    end

    if engineReports == true then
        return true, "util.IsBinaryModuleInstalled", onDisk, engineReports
    end

    if onDisk then
        return true, "file.Exists(" .. dll .. ")", onDisk, engineReports
    end

    return false, "not found (" .. dll .. ")", onDisk, engineReports
end

local function BinaryModuleInstalled(name, realmPrefix)
    local installed = InspectBinaryModule(name, realmPrefix)
    return installed
end

TBH.InspectBinaryModule = InspectBinaryModule
TBH.BinaryModuleInstalled = BinaryModuleInstalled

if SERVER then
    local wsInstalled, wsSource, wsOnDisk, wsEngineFlag = InspectBinaryModule("workshop", "gmsv")
    TBH.WorkshopInstalled = wsInstalled
    TBH.WorkshopInstallSource = wsSource
    TBH.WorkshopOnDisk = wsOnDisk
    TBH.WorkshopEngineFlag = wsEngineFlag
    TBH.WorkshopLoadError = nil

    TBH.ServerCanUGC = (steamworks ~= nil and isfunction(steamworks.DownloadUGC))

    if not TBH.ServerCanUGC and not game.IsDedicated() then
        -- Listen server / singleplayer: gmsv_workshop wraps ISteamGameServerUGC, which requires a dedicated
        -- server Steam session. On listen/singleplayer hosts, the host player's client downloads addons
        -- natively via steamworks.DownloadUGC instead.
        TBH.ModuleRequired = false
        TBH.WorkshopSkippedReason = "listen server / singleplayer uses host-client download route"
    elseif not TBH.ServerCanUGC then
        if wsInstalled then
            local wsFile = TBH.ModuleFileName("workshop", "gmsv")
            MsgN("[Hotloader] loading binary module " .. wsFile .. " ...")
            TBH.ModLoadLog("LOADING " .. wsFile)
            local ok, werr = pcall(require, "workshop")
            local hasFn = ok and steamworks ~= nil and isfunction(steamworks.DownloadUGC)
            TBH.ServerCanUGC = hasFn
            if hasFn then
                MsgN("[Hotloader] loaded binary module " .. wsFile .. " OK")
                TBH.ModLoadLog("OK workshop")
            else
                TBH.WorkshopLoadError = ok and "loaded, but steamworks.DownloadUGC is missing" or tostring(werr)
                MsgN("[Hotloader] FAILED binary module " .. wsFile .. ": " .. TBH.WorkshopLoadError)
                TBH.ModLoadLog("FAILED workshop: " .. TBH.WorkshopLoadError)
            end
        else
            TBH.ServerCanUGC = false
            TBH.WorkshopLoadError = wsSource
        end

        TBH.ModuleRequired = not TBH.ServerCanUGC
    end

    -- Singleplayer shares one process/filesystem between client and server;
    -- use the host-client download path to avoid mounting the same GMA twice.
    if game.SinglePlayer() then
        TBH.ServerCanUGC = false
    end

    TBH.ServerCanFileInfo = (steamworks ~= nil and isfunction(steamworks.FileInfo))

    concommand.Add("hotloader_workshop_status", function(ply)
        if IsValid(ply) and not ply:IsSuperAdmin() then return end
        local installed, source, onDisk, engineFlag = InspectBinaryModule("workshop", "gmsv")
        local expected = TBH.ModuleFileName("workshop", "gmsv")
        MsgN("[Hotloader] Workshop Module Status (v" .. tostring(TBH.Version) .. "):")
        MsgN("  platform suffix           : " .. TBH.ModuleSuffix() .. " (expected garrysmod/lua/bin/" .. expected .. ")")
        MsgN("  game.IsDedicated()        : " .. tostring(game.IsDedicated()))
        MsgN("  game.SinglePlayer()       : " .. tostring(game.SinglePlayer()))
        MsgN("  util.IsBinaryModule...    : " .. tostring(engineFlag))
        MsgN("  file.Exists(lua/bin/...)  : " .. tostring(onDisk))
        MsgN("  detected source           : " .. tostring(source))
        MsgN("  module installed          : " .. tostring(installed))
        MsgN("  TBH.ServerCanUGC          : " .. tostring(TBH.ServerCanUGC))
        if TBH.WorkshopSkippedReason then
            MsgN("  note                      : " .. TBH.WorkshopSkippedReason)
        end
        if TBH.WorkshopLoadError then
            MsgN("  last load error           : " .. TBH.WorkshopLoadError)
        end
    end)
end

function TBH.DetectGmaUnmountModule()
    if gmaunmount ~= nil and isfunction(gmaunmount.Unmount) then
        return true
    end

    local realm = SERVER and "gmsv" or "gmcl"
    local installed, source = InspectBinaryModule("gmaunmount", realm)
    if not installed then
        if TBH.ModulesDisabled() then
            return false, "binary modules disabled (data/hotloader_nomodules.txt exists)"
        end
        if file.Exists("hotloader_no_gmaunmount.txt", "DATA") then
            return false, "disabled by data/hotloader_no_gmaunmount.txt"
        end
        return false, "module not installed (" .. TBH.ModuleFileName("gmaunmount", realm) .. " in garrysmod/lua/bin; " .. tostring(source) .. ")"
    end

    local dllName = TBH.ModuleFileName("gmaunmount", realm)
    -- printed BEFORE the load: if the game ever dies inside the DLL, this is the last line in the log
    MsgN("[Hotloader] loading binary module " .. dllName .. " ...")

    TBH.ModLoadLog("LOADING " .. dllName)
    package.loaded["gmaunmount"] = nil
    local ok, err = pcall(require, "gmaunmount")
    if ok and gmaunmount ~= nil and isfunction(gmaunmount.Unmount) then
        MsgN("[Hotloader] loaded binary module " .. dllName .. " OK")
        TBH.ModLoadLog("OK gmaunmount")
        return true
    end

    local reason = ok and "loaded, but gmaunmount.Unmount is missing" or tostring(err)
    MsgN("[Hotloader] FAILED binary module " .. dllName .. ": " .. reason)
    TBH.ModLoadLog("FAILED gmaunmount: " .. reason)
    return false, reason
end

function TBH.ProbeGmaUnmount()
    local ok = TBH.DetectGmaUnmountModule()
    return ok == true
end

-- The server-side probe used to run here, during the loading screen.  It now runs the first time it is
-- needed (a client asking for info / an addon being unmounted), once the game is fully up.
function TBH.EnsureServerUnmountProbe()
    if not SERVER or TBH.ServerUnmountProbed then return end
    TBH.ServerUnmountProbed = true
    TBH.ServerCanUnmount, TBH.ServerUnmountError = TBH.DetectGmaUnmountModule()
end

concommand.Add("hotloader_unmountdiag", function(ply)
    if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end

    local ok, err = TBH.DetectGmaUnmountModule()
    local realm = SERVER and "SERVER" or "CLIENT"

    MsgN("[Hotloader] platform suffix: " .. TBH.ModuleSuffix() .. "  (expects " .. TBH.ModuleFileName("gmaunmount") .. ")")
    if ok then
        MsgN("[Hotloader] " .. realm .. " gmaunmount module loaded:")
        if isfunction(gmaunmount.Diag) then
            MsgN(gmaunmount.Diag())
        end
        if isfunction(gmaunmount.List) then
            MsgN(gmaunmount.List())
        end
    else
        MsgN("[Hotloader] " .. realm .. " gmaunmount module NOT loaded: " .. tostring(err))
    end
end)
