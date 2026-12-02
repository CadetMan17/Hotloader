-- Shared utility functions, optimized GMA header/title reader, logging, and crash diagnostics.

local string_find   = string.find
local string_match  = string.match
local string_gsub   = string.gsub
local string_sub    = string.sub
local string_lower  = string.lower
local string_char   = string.char
local table_concat  = table.concat

function TBH.IsValidWSID(wsid)
    if not isstring(wsid) then return false end
    if #wsid < 6 or #wsid > 15 then return false end
    return string_match(wsid, "^%d+$") ~= nil
end

function TBH.MatchGamemode(folder)
    if not isstring(folder) then return nil end
    folder = string_lower(folder)

    for i = 1, #TBH.Gamemodes do
        local gm = TBH.Gamemodes[i]
        for j = 1, #gm.match do
            if string_match(folder, gm.match[j]) then return gm end
        end
    end

    return nil
end

function TBH.GetGamemodeInfo()
    local folder = string_lower(tostring(engine.ActiveGamemode() or ""))
    local gm = istable(GAMEMODE) and GAMEMODE or {}
    local known = TBH.MatchGamemode(folder)

    return {
        folder = folder,
        name = (known and known.name) or tostring(gm.Name or folder),
        known = known,
        pureSandbox = folder == "sandbox",
        sandboxBased = folder == "sandbox" or gm.IsSandboxDerived == true,
    }
end

function TBH.GamemodeNotice(info)
    if info.pureSandbox then return nil end

    local who = info.name .. " (" .. info.folder .. ")"

    if info.sandboxBased then
        return "Game mode: " .. who .. " - based on Sandbox. Its Q menu can be limited; if the Hotloader tabs are missing, type hotloader_menu in the console."
    end

    return "Game mode: " .. who .. " - NOT Sandbox. It has no Q menu, so the Hotloader tabs are not there: type hotloader_menu in the console "
        .. "(or bind a key: bind F6 hotloader_menu). Hotloaded weapons, entities and tools only work if this game mode supports them."
end

function TBH.ExtractWSID(input)
    if input == nil then return nil end
    if isnumber(input) then input = tostring(input) end
    if not isstring(input) then return nil end

    input = string.Trim(input)
    if input == "" then return nil end

    if string_match(input, "^%d+$") then
        if TBH.IsValidWSID(input) then return input end
        return nil
    end

    local id = string_match(input, "[?&]id=(%d+)")
    if not id then id = string_match(input, "/(%d+)/?$") end
    if not id then id = string_match(input, "/(%d+)") end

    if id and TBH.IsValidWSID(id) then return id end
    return nil
end

-- Extract ALL unique valid WSIDs from arbitrary pasted multi-line/CSV/URL text.
function TBH.ExtractWSIDs(text)
    local out, seen = {}, {}
    if not isstring(text) or text == "" then return out end

    for token in string.gmatch(text, "[^%s,;]+") do
        local wsid = TBH.ExtractWSID(token)
        if wsid and not seen[wsid] then
            seen[wsid] = true
            out[#out + 1] = wsid
        end
    end

    if #out == 0 then
        for id in string.gmatch(text, "(%d+)") do
            if TBH.IsValidWSID(id) and not seen[id] then
                seen[id] = true
                out[#out + 1] = id
            end
        end
    end

    return out
end

function TBH.WorkshopURL(wsid)
    return "https://steamcommunity.com/sharedfiles/filedetails/?id=" .. tostring(wsid)
end

function TBH.ExtractMaps(files)
    local maps = {}
    if not istable(files) then return maps end

    for i = 1, #files do
        local mapname = string_match(files[i], "^maps/([%w_%-%.]+)%.bsp$")
        if mapname then
            maps[#maps + 1] = mapname
            if #maps >= 255 then break end
        end
    end

    return maps
end

--------------------------------------------------------------------------------
-- Optimized null-terminated string reader for GMA binary files
-- Reads in chunks when possible or uses ReadByte() instead of 1-char string allocs
--------------------------------------------------------------------------------

function TBH.ReadGMACString(f, maxBytes)
    maxBytes = maxBytes or 4096
    local bytes = {}
    local n = 0
    local readByte = f.ReadByte

    if readByte then
        while not f:EndOfFile() and n < maxBytes do
            local b = readByte(f)
            if not b or b == 0 then break end
            n = n + 1
            bytes[n] = string_char(b)
        end
    else
        while not f:EndOfFile() and n < maxBytes do
            local c = f:Read(1)
            if c == "\0" or c == "" or c == nil then break end
            n = n + 1
            bytes[n] = c
        end
    end

    return table_concat(bytes)
end

function TBH.GetGMATitle(path)
    local ok, title = pcall(function()
        local f = file.Open(path, "rb", "GAME")
        if not f then f = file.Open(path, "rb", "MOD") end
        if not f then return nil end

        local result = nil
        if f:Read(4) == "GMAD" then
            f:Skip(1 + 8 + 8) -- version + steamid64 + timestamp

            while not f:EndOfFile() do
                local req = TBH.ReadGMACString(f, 512)
                if req == "" then break end
            end

            result = TBH.ReadGMACString(f, 512)
        end

        f:Close()
        return result
    end)

    if ok then return title end
    return nil
end

function TBH.WhyNotAnAddon(path)
    if not isstring(path) then return nil end

    local ext = string_lower(string_match(path, "%.(%w+)$") or "")

    if ext == "dupe" then
        return "that workshop item is a DUPE, not an addon. Subscribe to it on Steam and it will show up in your Dupes tab."
    elseif ext == "sav" then
        return "that workshop item is a SAVE, not an addon. Subscribe to it on Steam and it will show up in your Saves tab."
    end

    local f = file.Open(path, "rb", "GAME")
    if f then
        local head = f:Read(4)
        f:Close()

        if isstring(head) and #head == 4 and head ~= "GMAD" then
            return "that workshop item isn't a GMA addon file (bad header), so it can't be hotloaded."
        end
    end

    return nil
end

--------------------------------------------------------------------------------
-- Console printing & notifications
--------------------------------------------------------------------------------

function TBH.Msg(msg, color)
    MsgC(TBH.Colors.tag, "[Hotloader] ", color or TBH.Colors.text, tostring(msg) .. "\n")
end

function TBH.LogError(msg)
    TBH.Msg(msg, TBH.Colors.error)
end

function TBH.NotifyLocally(msg, level, duration)
    if SERVER then
        local color = TBH.Colors.text
        if level == 1 then color = TBH.Colors.ok end
        if level == 2 then color = TBH.Colors.error end
        if level == 3 then color = TBH.Colors.warn end
        TBH.Msg(msg, color)
        return
    end

    local ntype = NOTIFY_GENERIC
    if level == 2 then ntype = NOTIFY_ERROR end

    local secs = isnumber(duration) and math.Clamp(duration, 1, 30) or 6

    notification.AddLegacy("[Hotloader] " .. tostring(msg), ntype, secs)
    MsgC(TBH.Colors.tag, "[Hotloader] ", TBH.Colors.text, tostring(msg) .. "\n")

    if level == 1 then surface.PlaySound("buttons/bell1.wav") end
    if level == 2 then surface.PlaySound("buttons/button10.wav") end

    TBH.StatusLog = TBH.StatusLog or {}
    TBH.StatusLog[#TBH.StatusLog + 1] = { msg = msg, level = level or 0 }

    if #TBH.StatusLog > 50 then
        table.remove(TBH.StatusLog, 1)
    end

    hook.Run("TBH.StatusLogged", msg, level)
end

--------------------------------------------------------------------------------
-- Collection crash diagnostics & verbose logger
--------------------------------------------------------------------------------

TBH.DiagState = TBH.DiagState or {
    Active = false,
    StartedAt = nil,
    CollectionConfirmed = false,
    RequestedWSID = nil,
    VerboseBannerWritten = false,
    Path = SERVER and "hotloader_crash_log_server.txt" or "hotloader_crash_log_client.txt",
}

function TBH.DiagStart(reason)
    if TBH.DiagState.Active then
        return TBH.Diag("(continuing the running log session: " .. tostring(reason) .. ")")
    end

    pcall(function()
        if file.Exists(TBH.DiagState.Path, "DATA") then
            local prev = file.Read(TBH.DiagState.Path, "DATA")
            if isstring(prev) and prev ~= "" and not string_find(prev, "diagnostics ended", 1, true) then
                local keep = "hotloader_crash_log_" .. (SERVER and "server" or "client") .. "_crashed_" .. os.time() .. ".txt"
                file.Write(keep, prev)
                TBH.Msg("Preserved an unfinished crash log -> garrysmod/data/" .. keep .. " (the last attempt never finished - it probably crashed!)", TBH.Colors.warn)
            end
        end
    end)

    TBH.DiagState.Active = true
    TBH.DiagState.StartedAt = SysTime()
    TBH.DiagState.CollectionConfirmed = false
    TBH.DiagState.RequestedWSID = nil

    local opened = false
    local ok = pcall(function()
        file.Delete(TBH.DiagState.Path)
        local f = file.Open(TBH.DiagState.Path, "w", "DATA")
        if f then
            opened = true
            f:Write("==============================================================\n")
            f:Write("HOTLOADER v" .. TBH.Version .. " COLLECTION CRASH LOG\n")
            f:Write("Realm: " .. (SERVER and "SERVER" or "CLIENT") .. " | Map: " .. game.GetMap() .. "\n")
            f:Write("Started: " .. os.date("%Y-%m-%d %H:%M:%S") .. " | " .. tostring(reason) .. "\n")
            f:Write("If the game crashed, the LAST lines show what was running.\n")
            f:Write("Big jumps in [+X.XXXs] elapsed time = frozen main thread.\n")
            f:Write("==============================================================\n")
            f:Close()
        end
    end)

    if not ok or not opened then
        TBH.DiagState.Active = false
        TBH.Msg("COULD NOT CREATE crash log garrysmod/data/" .. TBH.DiagState.Path, TBH.Colors.error)
        return
    end

    TBH.Diag("diagnostics started: " .. tostring(reason))
end

function TBH.Diag(msg)
    if not TBH.DiagState.Active then return end

    pcall(function()
        local elapsed = SysTime() - (TBH.DiagState.StartedAt or SysTime())
        local line = string.format("[%s][+%.3fs] %s", SERVER and "SERVER" or "CLIENT", elapsed, tostring(msg))

        MsgC(TBH.Colors.info, "[HotloaderDiag] ", TBH.Colors.text, line .. "\n")

        local f = file.Open(TBH.DiagState.Path, "a", "DATA")
        if f then
            f:Write(line .. "\n")
            f:Close()
        end
    end)
end

function TBH.DiagEnd(reason)
    if not TBH.DiagState.Active then return end
    TBH.Diag("diagnostics ended: " .. tostring(reason))
    TBH.DiagState.Active = false
end

function TBH.Verbose(msg)
    if not (TBH.CVarVerboseLog and TBH.CVarVerboseLog:GetBool()) then return end

    pcall(function()
        local elapsed = SysTime() - (TBH.DiagState.StartedAt or SysTime())
        local line = string.format("[VERBOSE][%s][+%.3fs] %s", SERVER and "SERVER" or "CLIENT", elapsed, tostring(msg))

        local f = file.Open(TBH.DiagState.Path, "a", "DATA")
        if f then
            if not TBH.DiagState.Active and not TBH.DiagState.VerboseBannerWritten then
                f:Write("==============================================================\n")
                f:Write("HOTLOADER V." .. TBH.Version .. " VERBOSE DEBUG LOG\n")
                f:Write("Realm: " .. (SERVER and "SERVER" or "CLIENT") .. " | Map: " .. game.GetMap() .. "\n")
                f:Write("Started: " .. os.date("%Y-%m-%d %H:%M:%S") .. "\n")
                f:Write("==============================================================\n")
                TBH.DiagState.VerboseBannerWritten = true
            end
            f:Write(line .. "\n")
            f:Close()
        end
    end)
end

if CLIENT then
    cvars.AddChangeCallback("hotloader_verbose_log", function()
        TBH.DiagState.VerboseBannerWritten = false
    end, "TBH.ResetVerboseBanner")
end

function TBH.DiagAutoCleanup(delay)
    timer.Create("TBH.DiagCleanup", math.Clamp(delay or 30, 5, 600), 1, function()
        if TBH.DiagState.CollectionConfirmed then
            return TBH.Diag("[diag] collection confirmed - keeping the crash log file")
        end

        if TBH.DiagState.Active then
            TBH.Diag("[diag] the request did not resolve as a collection - closing and removing the log file")
            TBH.DiagEnd("non-collection request (auto cleanup)")
        end

        pcall(file.Delete, TBH.DiagState.Path)
    end)
end

concommand.Add("hotloader_diagtest", function()
    local testPath = "hotloader_crash_log_test.txt"

    if file.Exists(TBH.DiagState.Path, "DATA") and not TBH.DiagState.Active then
        TBH.Msg("KEEPING existing garrysmod/data/" .. TBH.DiagState.Path .. " untouched.", TBH.Colors.warn)
        if CLIENT then
            TBH.NotifyLocally("Existing crash log found and preserved - check garrysmod/data/" .. TBH.DiagState.Path, 3, 8)
        end
    end

    local f = file.Open(testPath, "w", "DATA")
    if not f then
        TBH.Msg("FAILED to write garrysmod/data/" .. testPath, TBH.Colors.error)
        if CLIENT then
            TBH.NotifyLocally("Crash-log self-test FAILED - cannot write txt files", 2, 8)
        end
        return
    end

    f:Write("HOTLOADER v" .. TBH.Version .. " crash-log self-test (" .. (SERVER and "SERVER" or "CLIENT") .. " realm)\n")
    f:Write("Time: " .. os.date("%Y-%m-%d %H:%M:%S") .. "\n")
    f:Close()

    TBH.Msg("Self-test OK - wrote garrysmod/data/" .. testPath, TBH.Colors.ok)
    if CLIENT then
        TBH.NotifyLocally("Crash-log self-test OK - see garrysmod/data/" .. testPath, 1, 8)
    end
end)
