-- Optional binary module detection: gmsv_workshop (SERVER) & gmaunmount (SERVER/CLIENT).

local function BinaryModuleInstalled(name, realmPrefix)
    if util and isfunction(util.IsBinaryModuleInstalled) then
        local okI, res = pcall(util.IsBinaryModuleInstalled, name)
        if okI then return res == true end
    end

    local prefix = realmPrefix or (SERVER and "gmsv" or "gmcl")
    local suffixes = { "win32", "win64", "linux", "linux64", "osx", "osx64" }
    for i = 1, #suffixes do
        local dll = "lua/bin/" .. prefix .. "_" .. name .. "_" .. suffixes[i] .. ".dll"
        if file.Exists(dll, "MOD") or file.Exists(dll, "GAME") then
            return true
        end
    end

    return false
end

TBH.BinaryModuleInstalled = BinaryModuleInstalled

if SERVER then
    TBH.ServerCanUGC = (steamworks ~= nil and isfunction(steamworks.DownloadUGC))

    if not TBH.ServerCanUGC then
        if BinaryModuleInstalled("workshop", "gmsv") then
            local ok = pcall(require, "workshop")
            TBH.ServerCanUGC = ok and steamworks ~= nil and isfunction(steamworks.DownloadUGC)
        else
            TBH.ServerCanUGC = false
        end

        TBH.ModuleRequired = not TBH.ServerCanUGC
    end

    -- Singleplayer shares one process/filesystem between client and server;
    -- use the host-client download path to avoid mounting the same GMA twice.
    if game.SinglePlayer() then
        TBH.ServerCanUGC = false
    end

    TBH.ServerCanFileInfo = (steamworks ~= nil and isfunction(steamworks.FileInfo))
end

function TBH.DetectGmaUnmountModule()
    if gmaunmount ~= nil and isfunction(gmaunmount.Unmount) then
        return true
    end

    local realm = SERVER and "gmsv" or "gmcl"
    if not BinaryModuleInstalled("gmaunmount", realm) then
        return false, "module not installed (" .. realm .. "_gmaunmount_win64.dll in garrysmod/lua/bin)"
    end

    package.loaded["gmaunmount"] = nil
    local ok, err = pcall(require, "gmaunmount")

    if ok and gmaunmount ~= nil and isfunction(gmaunmount.Unmount) then
        return true
    end

    return false, tostring(err)
end

function TBH.ProbeGmaUnmount()
    local ok = TBH.DetectGmaUnmountModule()
    return ok == true
end

if SERVER then
    -- Fix: probe at startup so client "hello" -> "info" reports accurate ServerCanUnmount immediately
    TBH.ServerCanUnmount, TBH.ServerUnmountError = TBH.DetectGmaUnmountModule()
end

concommand.Add("hotloader_unmountdiag", function(ply)
    if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end

    local ok, err = TBH.DetectGmaUnmountModule()
    local realm = SERVER and "SERVER" or "CLIENT"

    if ok then
        MsgN("[Hotloader] " .. realm .. " gmaunmount module loaded:")
        if isfunction(gmaunmount.Diag) then
            MsgN(gmaunmount.Diag())
        end
    else
        MsgN("[Hotloader] " .. realm .. " gmaunmount module NOT loaded: " .. tostring(err))
    end
end)
