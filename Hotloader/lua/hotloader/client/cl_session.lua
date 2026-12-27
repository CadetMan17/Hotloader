-- Client hotloading pipeline:
--   * Session lifecycle & disconnect/singleplayer cleanup
--   * Download progress toasts & tracked SteamUGC downloads
--   * Post-mount model/material content refresh
--   * Frame-spread client queue + listen-host fallback download relay
--   * Soft/full unload & force-reload net handlers
--   * Workshop Required Items DOM scraper + stuck-request watchdog

if not CLIENT then return end

local string_find  = string.find
local string_match = string.match
local string_sub   = string.sub
local string_lower = string.lower

TBH.Client = TBH.Client or {
    Queue       = {},
    Busy        = false,
    Current     = nil,
    Mounted     = {},
    Known       = {},
    HostLoading = nil,
    AutoLoadMap = {},
    Meta        = {},
    GmaPaths    = {},
    Retries     = {},
    Batch       = { active = false },
}

TBH.CVarUnloadOnDisconnect = GetConVar("hotloader_unload_on_disconnect") or CreateClientConVar(
    "hotloader_unload_on_disconnect", "1", true, false,
    "Fully unload (Lua + files, needs the gmaunmount module for the files) the addons hotloaded in your previous session when joining a different server or leaving singleplayer."
)

TBH.CVarRefreshContent = GetConVar("hotloader_refresh_content") or CreateClientConVar(
    "hotloader_refresh_content", "1", true, false,
    "After a hotloaded addon is mounted, re-apply its models and reload its materials on entities created before it."
)

TBH.CVarRefreshMaterials = GetConVar("hotloader_refresh_materials") or CreateClientConVar(
    "hotloader_refresh_materials", "1", true, false,
    "Part of hotloader_refresh_content: also reload the addon's materials."
)

TBH.CVarAutoRetry = GetConVar("hotloader_auto_retry") or CreateClientConVar(
    "hotloader_auto_retry", "0", true, false,
    "Automatically force-reload a requested addon if the server does not answer within 45s."
)

local PumpHostRetry

local function IsLiveMounted(wsid)
    local m = TBH.Client.Mounted and TBH.Client.Mounted[wsid]
    return istable(m) and not m.unloaded
end

-- Clear pending watchdog/queue state when an addon is unloaded, cancelled, or fails.
-- Without this, TBH.RequestWatchdog sees entry.requested=true with IsLiveMounted()=false
-- and automatically fires force-reload 45s later.
local function ClearPendingRequest(wsid, markUnloaded)
    if not wsid then return end

    local known = TBH.Client.Known and TBH.Client.Known[wsid]
    if istable(known) then
        known.requested = nil
        known.autoForce = nil
        if markUnloaded then
            known.unloaded = true
        end
    end

    if TBH.Client.AutoLoadMap then
        TBH.Client.AutoLoadMap[wsid] = nil
    end

    timer.Remove("TBH.HostGo." .. wsid)
    timer.Remove("TBH.HostGuard." .. wsid)
    if TBH.Client.HostGo then
        TBH.Client.HostGo[wsid] = nil
    end

    if istable(TBH.Client.HostRetry) then
        for i = #TBH.Client.HostRetry, 1, -1 do
            if TBH.Client.HostRetry[i] and TBH.Client.HostRetry[i].wsid == wsid then
                table.remove(TBH.Client.HostRetry, i)
            end
        end
    end

    if istable(TBH.Client.Queue) then
        for i = #TBH.Client.Queue, 1, -1 do
            if TBH.Client.Queue[i] and TBH.Client.Queue[i].wsid == wsid then
                table.remove(TBH.Client.Queue, i)
            end
        end
    end

    if markUnloaded and TBH.Client.HostLoading == wsid then
        TBH.Client.HostLoading = nil
        if isfunction(PumpHostRetry) then PumpHostRetry() end
    end
end

--------------------------------------------------------------------------------
-- Session reset & disconnect cleanup
--------------------------------------------------------------------------------

local function UnloadPreviousSession(newAddr)
    local prev = TBH.Client.SessionAddr
    TBH.Client.SessionAddr = newAddr

    if not prev or prev == newAddr then return end
    if not TBH.CVarUnloadOnDisconnect:GetBool() then return end

    TBH.UnloadAllMounted("left " .. tostring(prev))
end

function TBH.UnloadAllMounted(reason)
    local ids = {}
    for wsid, entry in pairs(TBH.Client.Mounted or {}) do
        if istable(entry) and not entry.unloaded then
            ids[#ids + 1] = wsid
        end
    end

    if #ids == 0 then return 0, 0 end

    local hasModule = TBH.ProbeGmaUnmount()
    local luaCount, fileCount = 0, 0

    for i = 1, #ids do
        local wsid = ids[i]
        local entry = TBH.Client.Mounted[wsid]
        local bundle = entry and entry.bundle

        if istable(bundle) and isfunction(bundle.Unload) then
            local ok = pcall(bundle.Unload, bundle, false)
            if ok then luaCount = luaCount + 1 end
        end

        if entry then entry.unloaded = true end
        ClearPendingRequest(wsid, true)

        if hasModule then
            for _ = 1, 6 do
                local ok, removed, detail = pcall(gmaunmount.Unmount, tostring(wsid))
                if (not ok or not removed) and TBH.Client.GmaPaths and TBH.Client.GmaPaths[wsid] then
                    ok, removed, detail = pcall(gmaunmount.Unmount, TBH.Client.GmaPaths[wsid])
                end
                if not ok or not removed then break end
                fileCount = fileCount + 1
                if not (isstring(detail) and string_find(detail, "more mount", 1, true)) then break end
            end
        end
    end

    TBH.NotifyLocally(string.format(
        "Unloaded %d addon(s) from the previous session (%s): Lua %d, files %d%s",
        #ids, tostring(reason or "?"), luaCount, fileCount,
        hasModule and "" or " - gmaunmount module missing, files stay mounted"
    ), fileCount > 0 and 1 or 3)

    return luaCount, fileCount
end

concommand.Add("hotloader_unloadall", function()
    TBH.UnloadAllMounted("manual")
    hook.Run("TBH.ClientListChanged")
end)

local KEEP_FLAG = "hotloader_keep_mounts.txt"

local function KeepForMapChange()
    if not file.Exists(KEEP_FLAG, "DATA") then return false end
    local stamp = tonumber(file.Read(KEEP_FLAG, "DATA") or "") or 0
    return (os.time() - stamp) < 180
end

local function UnloadHotloadedSession(reason)
    local ids = {}
    for wsid, entry in pairs(TBH.Client.Mounted or {}) do
        if istable(entry) then
            ids[#ids + 1] = wsid
        end
    end

    if #ids == 0 then return end

    local hasModule = TBH.ProbeGmaUnmount()
    local luaCount, fileCount = 0, 0

    for i = 1, #ids do
        local wsid = ids[i]
        local entry = TBH.Client.Mounted[wsid]
        local bundle = entry and entry.bundle

        if istable(bundle) and isfunction(bundle.Unload) and not entry.unloaded then
            if pcall(bundle.Unload, bundle, false) then luaCount = luaCount + 1 end
        end

        if entry then entry.unloaded = true end
        ClearPendingRequest(wsid, true)

        if hasModule then
            for _ = 1, 6 do
                local ok, done, detail = pcall(gmaunmount.Unmount, tostring(wsid))
                if (not ok or not done) and TBH.Client.GmaPaths and TBH.Client.GmaPaths[wsid] then
                    ok, done, detail = pcall(gmaunmount.Unmount, TBH.Client.GmaPaths[wsid])
                end
                if not ok or not done then break end
                fileCount = fileCount + 1
                if not (isstring(detail) and string_find(detail, "more mount", 1, true)) then break end
            end
        end
    end

    TBH.Diag(string.format(
        "[client] %s: unloaded %d hotloaded addon(s) - Lua %d, file mounts removed %d%s",
        tostring(reason), #ids, luaCount, fileCount,
        hasModule and "" or " (gmaunmount module missing - files stay mounted)"
    ))
end

hook.Add("InitPostEntity", "TBH.GamemodeNotice", function()
    timer.Simple(8, function()
        local info = TBH.GetGamemodeInfo()
        local text = TBH.GamemodeNotice(info)

        TBH.Client.GamemodeNoticed = TBH.Client.GamemodeNoticed or {}

        TBH.Diag("[client] game mode detected: " .. info.folder .. " (" .. info.name .. "), sandbox-based: " .. tostring(info.sandboxBased))

        if not text or TBH.Client.GamemodeNoticed[info.folder] then return end
        TBH.Client.GamemodeNoticed[info.folder] = true

        MsgC(TBH.Colors.tag, "[Hotloader] ", TBH.Colors.warn, text .. "\n")
        TBH.NotifyLocally(text, 3, 14)
    end)
end)

hook.Add("ShutDown", "TBH.ClientLeaveSession", function()
    if not TBH.CVarUnloadOnDisconnect:GetBool() then return end

    if game.SinglePlayer() then
        if KeepForMapChange() then return end
        pcall(UnloadHotloadedSession, "leaving singleplayer")
    elseif gui and isfunction(gui.IsGameUIVisible) and gui.IsGameUIVisible() then
        pcall(UnloadHotloadedSession, "disconnected from the server")
    end
end)

hook.Add("InitPostEntity", "TBH.SessionReset", function()
    TBH.DiagEnd("session reset (map change or (re)spawn)")

    if game.SinglePlayer() and TBH.CVarUnloadOnDisconnect:GetBool() then
        if KeepForMapChange() then
            pcall(file.Delete, KEEP_FLAG)
        else
            pcall(UnloadHotloadedSession, "new singleplayer session")
        end
    end

    local okAddr, addr = pcall(game.GetIPAddress)
    UnloadPreviousSession(okAddr and addr or "?")

    TBH.Client.Known       = {}
    TBH.Client.Queue       = {}
    TBH.Client.Mounted     = {}
    TBH.Client.AutoLoadMap = {}
    TBH.Client.GmaPaths    = {}
    TBH.Client.Retries     = {}
    TBH.Client.Busy        = false
    TBH.Client.Current     = nil
    TBH.Client.HostLoading = nil
    TBH.Client.Batch       = { active = false }

    hook.Run("TBH.ClientListChanged")
end)

--------------------------------------------------------------------------------
-- Result reporting
--------------------------------------------------------------------------------

local function ReportResult(wsid, ok, errCount, errSummary)
    TBH.Diag("[client] reporting result to server: " .. tostring(wsid) .. " ok=" .. tostring(ok) ..
        ((errCount or 0) > 0 and (" errors=" .. tostring(errCount) .. " " .. string_sub(tostring(errSummary or ""), 1, 100)) or ""))

    TBH.Net:Start("result")
    net.WriteString(wsid)
    net.WriteBool(ok)
    net.WriteUInt(math.Clamp(errCount or 0, 0, 65535), 16)
    net.WriteString(string_sub(tostring(errSummary or ""), 1, 180))
    net.SendToServer()
end
TBH.ClientReportResult = ReportResult

--------------------------------------------------------------------------------
-- Tracked download progress toasts
--------------------------------------------------------------------------------

TBH.DLToasts = TBH.DLToasts or {}

local function FmtMB(bytes)
    return string.format("%.1f MB", (bytes or 0) / 1048576)
end

local function SnapshotWorkshopCache()
    local snap = {}
    local names = file.Find("cache/workshop/*", "MOD") or {}

    for i = 1, #names do
        snap[names[i]] = file.Size("cache/workshop/" .. names[i], "MOD") or 0
    end

    return snap
end

local function LayoutDLToasts()
    local y = 16
    for _, t in pairs(TBH.DLToasts) do
        if IsValid(t) then
            t:SetPos((ScrW() - t:GetWide()) / 2, y)
            y = y + t:GetTall() + 6
        end
    end
end

function TBH.DLToastStart(wsid, title)
    if IsValid(TBH.DLToasts[wsid]) then return end

    local okMake, toast = pcall(function()
        local panel = vgui.Create("DPanel")
        panel:SetSize(440, 62)
        panel:SetAlpha(0)
        panel:AlphaTo(255, 0.2, 0)

        panel.WSID       = wsid
        panel.Title      = tostring(title or wsid)
        panel.StartTime  = SysTime()
        panel.Total      = 0
        panel.Real       = false
        panel.Progress   = 0
        panel.Shown      = 0
        panel.Done       = false
        panel.Failed     = false
        panel.Snap       = SnapshotWorkshopCache()
        panel.NextDetect = 0
        panel.Got        = 0

        local function Detect(self)
            local best

            local function consider(path)
                local size = file.Size(path, "MOD")
                if size and size > 0 and (not best or size > best) then best = size end
            end

            if self.FileID then
                consider("cache/workshop/" .. self.FileID .. ".cache")
                consider("cache/workshop/" .. self.FileID .. ".gma")
            end

            consider("cache/workshop/" .. wsid .. ".gma")
            consider("cache/workshop/" .. wsid .. ".cache")
            consider("download/workshop/" .. wsid .. ".gma")

            local names = file.Find("cache/workshop/*", "MOD") or {}
            for i = 1, #names do
                local size = file.Size("cache/workshop/" .. names[i], "MOD") or 0
                if size > 0 and self.Snap[names[i]] ~= size and (not best or size > best) then
                    best = size
                end
            end

            return best
        end

        if steamworks and isfunction(steamworks.FileInfo) then
            pcall(steamworks.FileInfo, wsid, function(res)
                if not (IsValid(panel) and istable(res)) then return end
                if tonumber(res.size) then panel.Total = tonumber(res.size) end
                if isstring(res.fileid) and res.fileid ~= "" then panel.FileID = res.fileid end
            end)
        end

        panel.Think = function(self)
            if self.Done then
                self.Progress = self.Failed and self.Progress or 1
            else
                local now = SysTime()
                local elapsed = now - self.StartTime

                if now >= self.NextDetect then
                    self.NextDetect = now + 0.3
                    local okDetect, size = pcall(Detect, self)
                    self.LastSize = okDetect and size or nil
                end

                local est
                local size = self.LastSize

                if size and self.Total > 0 then
                    self.Real = true
                    self.Got = size
                    est = math.min(0.99, size / self.Total)
                else
                    local speed = TBH.DLSpeed or (20 * 1048576)
                    local expected = (self.Total > 0) and math.max(2, self.Total / speed) or 40
                    est = math.min(0.95, 1 - math.exp(-2.2 * elapsed / expected))
                end

                self.Progress = math.max(self.Progress, est)
            end

            self.Shown = Lerp(FrameTime() * 12, self.Shown, self.Progress)
        end

        panel.Paint = function(self, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
            draw.RoundedBoxEx(6, 0, 0, 5, h, self.Failed and TBH.Colors.error or TBH.Colors.accent, true, false, true, false)

            local dispTitle = self.Title
            if #dispTitle > 48 then dispTitle = string_sub(dispTitle, 1, 48) .. "..." end

            draw.SimpleText(
                self.Done and (self.Failed and "DOWNLOAD FAILED" or "DOWNLOADED") or "DOWNLOADING",
                "TBH.Small", 16, 8, self.Failed and TBH.Colors.error or TBH.Colors.tag
            )
            draw.SimpleText(dispTitle, "TBH.Body", 16, 22, TBH.Colors.text)

            local bx, by, bw, bh = 16, h - 16, w - 32 - 76, 8
            draw.RoundedBox(4, bx, by, bw, bh, TBH.Colors.bg)
            if self.Shown > 0.005 then
                draw.RoundedBox(4, bx, by, math.max(8, bw * math.Clamp(self.Shown, 0, 1)), bh,
                    self.Failed and TBH.Colors.error or TBH.Colors.accent)
            end

            local pct = math.floor(math.Clamp(self.Shown, 0, 1) * 100 + 0.5)
            local prefix = (self.Real or self.Done) and "" or "~"
            draw.SimpleText(prefix .. pct .. "%", "TBH.Small", w - 16, by + bh / 2, TBH.Colors.text, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)

            if self.Total > 0 then
                local label = FmtMB(self.Total)
                if self.Real and not self.Done and (self.Got or 0) > 0 then
                    label = FmtMB(math.min(self.Got, self.Total)) .. " / " .. label
                end
                draw.SimpleText(label, "TBH.Small", w - 16, 10, TBH.Colors.textdim, TEXT_ALIGN_RIGHT)
            end
        end

        return panel
    end)

    if okMake and IsValid(toast) then
        TBH.DLToasts[wsid] = toast
        LayoutDLToasts()
    end
end

function TBH.DLToastDone(wsid, ok)
    local t = TBH.DLToasts[wsid]
    if not IsValid(t) then
        TBH.DLToasts[wsid] = nil
        return
    end

    local took = SysTime() - (t.StartTime or SysTime())
    if ok and (t.Total or 0) > 0 and took > 2 then
        local speed = math.Clamp(t.Total / took, 1048576, 400 * 1048576)
        TBH.DLSpeed = TBH.DLSpeed and (TBH.DLSpeed * 0.5 + speed * 0.5) or speed
    end

    t.Done = true
    t.Failed = not ok

    t:AlphaTo(0, 0.4, ok and 1.2 or 3, function()
        if IsValid(t) then t:Remove() end
        TBH.DLToasts[wsid] = nil
        LayoutDLToasts()
    end)
end

function TBH.DownloadUGCTracked(wsid, title, callback)
    if not title or title == "" or title == wsid then
        local meta = TBH.Client.Meta and TBH.Client.Meta[wsid]
        local known = TBH.Client.Known and TBH.Client.Known[wsid]
        title = (meta and meta.title) or (known and known.title) or wsid
    end

    TBH.DLToastStart(wsid, title)

    return steamworks.DownloadUGC(wsid, function(path, gmaFile)
        TBH.DLToastDone(wsid, path ~= nil and gmaFile ~= nil)
        return callback(path, gmaFile)
    end)
end

--------------------------------------------------------------------------------
-- Post-mount model & material refresh
--------------------------------------------------------------------------------

TBH.Client.RefreshModels = TBH.Client.RefreshModels or {}
TBH.Client.RefreshVMTs   = TBH.Client.RefreshVMTs or {}

function TBH.RefreshContent(files)
    if not TBH.CVarRefreshContent:GetBool() or not istable(files) then return end

    local any = false

    for i = 1, #files do
        local lf = string_lower(tostring(files[i]))
        if string_sub(lf, -4) == ".mdl" then
            TBH.Client.RefreshModels[lf] = true
            pcall(util.PrecacheModel, lf)
            any = true
        elseif string_sub(lf, -4) == ".vmt" and string_sub(lf, 1, 10) == "materials/" then
            TBH.Client.RefreshVMTs[#TBH.Client.RefreshVMTs + 1] = string_sub(lf, 11, -5)
            any = true
        end
    end

    if not any then return end

    timer.Create("TBH.ContentRefresh", 1.5, 1, function()
        local models = TBH.Client.RefreshModels
        local vmts = TBH.Client.RefreshVMTs
        TBH.Client.RefreshModels, TBH.Client.RefreshVMTs = {}, {}

        if TBH.CVarRefreshMaterials:GetBool() and #vmts > 0 then
            if #vmts <= 12 then
                for i = 1, #vmts do RunConsoleCommand("mat_reloadmaterial", vmts[i]) end
            else
                RunConsoleCommand("mat_reloadallmaterials")
            end
        end

        local refreshed = 0
        local allEnts = ents.GetAll()
        for i = 1, #allEnts do
            local ent = allEnts[i]
            if IsValid(ent) then
                local m = ent:GetModel()
                if isstring(m) and models[string_lower(m)] then
                    ent:SetModel(m)
                    ent:InvalidateBoneCache()
                    ent:SetupBones()
                    refreshed = refreshed + 1
                end
            end
        end

        if refreshed > 0 then
            TBH.Diag("[client] content refresh: re-applied models on " .. refreshed .. " entity(ies)")
        end
    end)
end

--------------------------------------------------------------------------------
-- Client sync queue & retries
--------------------------------------------------------------------------------

TBH.Client.Retries = TBH.Client.Retries or {}

function TBH.ClientScheduleRetry(wsid, title)
    local n = (TBH.Client.Retries[wsid] or 0) + 1

    if n > 3 then
        TBH.NotifyLocally("Gave up on \"" .. tostring(title or wsid) .. "\" after 3 retries - type hotloader_resync to try again", 3, 8)
        return
    end

    TBH.Client.Retries[wsid] = n
    local delay = ({ 15, 45, 120 })[n]

    TBH.NotifyLocally("Will retry \"" .. tostring(title or wsid) .. "\" in " .. delay .. "s (attempt " .. n .. "/3)", 3)

    timer.Create("TBH.ClientRetry." .. wsid, delay, 1, function()
        if IsLiveMounted(wsid) then return end
        if not TBH.Client.Known[wsid] then return end

        TBH.Diag("[client] retrying " .. tostring(wsid) .. " (attempt " .. n .. ")")
        TBH.ClientEnqueue(wsid, title)
    end)
end

function TBH.ClientEnqueue(wsid, title)
    for i = 1, #TBH.Client.Queue do
        if TBH.Client.Queue[i].wsid == wsid then return end
    end

    if IsLiveMounted(wsid) then return end

    if TBH.Client.Current == wsid then
        TBH.Diag("[client] enqueue skipped (already in flight): " .. tostring(wsid))
        return
    end

    if #TBH.Client.Queue >= 40 then
        TBH.Diag("[client] enqueue REFUSED - queue full (40): " .. tostring(wsid))
        TBH.NotifyLocally("Sync queue is full (40) - skipping " .. tostring(title or wsid), 3)
        ReportResult(wsid, false, 1, "client sync queue full")
        return
    end

    if TBH.MarkWatched then TBH.MarkWatched(wsid) end

    TBH.Client.Queue[#TBH.Client.Queue + 1] = { wsid = wsid, title = title }
    TBH.Diag("[client] enqueued '" .. string_sub(tostring(title or wsid), 1, 50) .. "' (" .. tostring(wsid) .. ") - queue depth " .. #TBH.Client.Queue)
    TBH.ProcessClientQueue()
end

function TBH.ProcessClientQueue()
    if TBH.Client.Busy then return end

    local entry = table.remove(TBH.Client.Queue, 1)
    if not entry then
        hook.Run("TBH.ClientListChanged")
        return
    end

    TBH.Client.Busy = true
    TBH.Client.Current = entry.wsid

    local wsid = entry.wsid
    local title = entry.title or wsid
    local finished = false

    local function Finish(ok, errCount, errSummary)
        if finished then return end
        finished = true

        timer.Remove("TBH.ClientDL." .. wsid)
        TBH.Client.Busy = false
        TBH.Client.Current = nil

        TBH.Diag("[client] sync finished " .. (ok and "OK" or ("FAILED: " .. tostring(errSummary))) ..
            " - " .. (#TBH.Client.Queue > 0 and ("next in " .. ((TBH.ServerInfo and TBH.ServerInfo.batchDelay) or 3) .. "s") or "queue empty"))

        if ok then
            TBH.Client.Retries[wsid] = nil
            local inBatch = TBH.Client.Batch and TBH.Client.Batch.active
            if not inBatch then
                TBH.NotifyLocally("\"" .. title .. "\" hotloaded!", 1)
            end
        else
            TBH.NotifyLocally("Failed to sync \"" .. title .. "\": " .. tostring(errSummary or "unknown error"), 2)
            if not IsLiveMounted(wsid) then
                TBH.ClientScheduleRetry(wsid, title)
            end
        end

        hook.Run("TBH.ClientListChanged")

        local batchDelay = 3
        if TBH.ServerInfo and TBH.ServerInfo.batchDelay then
            batchDelay = math.Clamp(TBH.ServerInfo.batchDelay, 1, 30)
        end

        local nextDelay = (#TBH.Client.Queue > 0) and batchDelay or 0.5
        timer.Simple(nextDelay, TBH.ProcessClientQueue)
    end

    if not (TBH.Client.Batch and TBH.Client.Batch.active) then
        TBH.NotifyLocally("Downloading \"" .. title .. "\"...", 0)
    end

    local watchdog = { bundle = nil }

    local function WatchdogFire(reason)
        if watchdog.bundle then
            watchdog.bundle.PumpAlive = false
        end
        Finish(false, 1, reason)
    end

    timer.Create("TBH.ClientDL." .. wsid, 600, 1, function()
        WatchdogFire("download timed out")
    end)

    TBH.Diag("[client] DownloadUGC CALLING for '" .. string_sub(tostring(title), 1, 50) .. "' (" .. tostring(wsid) .. ")")

    local okCall = pcall(TBH.DownloadUGCTracked, wsid, title, function(path, gmaFile)
        local okCB, errCB = pcall(function()
            if finished then return end

            TBH.Diag("[client] DownloadUGC callback fired for " .. tostring(wsid))

            if not path or not gmaFile then
                TBH.Diag("[client] DownloadUGC FAILED for " .. tostring(wsid))
                ReportResult(wsid, false, 1, "download failed")
                return Finish(false, 1, "download failed (hidden/removed addon or Steam offline?)")
            end

            local notAddon = TBH.WhyNotAnAddon(path)
            if notAddon then
                TBH.Diag("[client] not an addon file: " .. tostring(path))
                TBH.NotifyLocally(notAddon, 3, 8)
                ReportResult(wsid, false, 1, "not an addon")
                return Finish(false, 1, notAddon)
            end

            TBH.Diag("[client] MountGMA CALLING: " .. tostring(path))
            local ok, files = game.MountGMA(path)

            if not ok or not istable(files) then
                TBH.Diag("[client] MountGMA FAILED for " .. tostring(wsid))
                ReportResult(wsid, false, 1, "mount failed")
                return Finish(false, 1, "could not mount the addon")
            end

            TBH.Diag("[client] MountGMA ok: " .. #files .. " files mounted")
            TBH.Client.GmaPaths[wsid] = path

            local cleanFiles, seen = {}, {}
            for _, f in pairs(files) do
                if not seen[f] then
                    seen[f] = true
                    cleanFiles[#cleanFiles + 1] = f
                end
            end

            local gmaTitle = TBH.GetGMATitle(path)
            if gmaTitle and #gmaTitle > 0 then
                title = gmaTitle
            end

            local initDelay = (#TBH.Client.Queue > 0) and 0.8 or 0.3
            TBH.Diag("[client] scheduling client init in " .. initDelay .. "s")

            timer.Simple(initDelay, function()
                if finished then return end

                timer.Create("TBH.ClientDL." .. wsid, 600, 1, function()
                    WatchdogFire("initialization timed out")
                end)

                TBH.Diag("[client] Bundle:Create CALLING (" .. #cleanFiles .. " files)")

                if TBH.ScanConflicts then pcall(TBH.ScanConflicts, wsid, title, cleanFiles) end

                local okCreate, bundle = pcall(TBH.Bundle.Create, TBH.Bundle, cleanFiles, title, wsid)
                bundle = (okCreate and istable(bundle)) and bundle or nil

                if not bundle then
                    TBH.Client.Mounted[wsid] = {
                        title = title,
                        files = #cleanFiles,
                        time = os.time(),
                        errors = 1,
                    }
                    ReportResult(wsid, false, 1, "client initialization crashed")
                    return Finish(false, 1, "client initialization crashed")
                end

                watchdog.bundle = bundle
                TBH.Diag("[client] client init starting (frame-spread): '" .. string_sub(tostring(title), 1, 50) .. "'")

                local okInit = pcall(bundle.Initialize, bundle, function(b)
                    if finished then return end

                    TBH.Diag("[client] client init COMPLETE: " .. #b.Errors .. " lua error(s)")

                    local okDone, errDone = pcall(function()
                        TBH.Client.Mounted[wsid] = {
                            title    = title,
                            files    = #cleanFiles,
                            time     = os.time(),
                            errors   = #b.Errors,
                            maps     = TBH.ExtractMaps(cleanFiles),
                            bundle   = b,
                            unloaded = false,
                        }

                        pcall(TBH.RefreshContent, cleanFiles)

                        local okResult = (#b.Errors == 0)
                        ReportResult(wsid, okResult, #b.Errors, b.Errors[1])
                        Finish(okResult, #b.Errors, b.Errors[1])
                    end)

                    if not okDone then
                        TBH.Client.Mounted[wsid] = TBH.Client.Mounted[wsid] or {
                            title = title,
                            files = #cleanFiles,
                            time = os.time(),
                            errors = 1,
                        }
                        ReportResult(wsid, false, 1, "client initialization crashed")
                        Finish(false, 1, "client initialization crashed: " .. string_sub(tostring(errDone), 1, 120))
                    end
                end)

                if not okInit then
                    TBH.Client.Mounted[wsid] = {
                        title = title,
                        files = #cleanFiles,
                        time = os.time(),
                        errors = 1,
                    }
                    ReportResult(wsid, false, 1, "client initialization crashed")
                    Finish(false, 1, "client initialization crashed")
                end
            end)
        end)

        if not okCB then
            Finish(false, 1, "download callback error: " .. tostring(errCB))
        end
    end)

    if not okCall then
        Finish(false, 1, "download could not start (engine error?)")
    end
end

--------------------------------------------------------------------------------
-- Server net receivers
--------------------------------------------------------------------------------

local function ReadMaps()
    local count = net.ReadUInt(8)
    local maps = {}
    for i = 1, count do
        maps[i] = net.ReadString()
    end
    return maps
end

TBH.Net:Receive("forcereload", function()
    local wsid = net.ReadString()
    local entry = TBH.Client.Mounted[wsid]

    if istable(entry) and istable(entry.bundle) and isfunction(entry.bundle.Unload) then
        TBH.Client.LastClasses = TBH.Client.LastClasses or {}
        if TBH.ClassSetOf then TBH.Client.LastClasses[wsid] = TBH.ClassSetOf(entry.bundle) end
        pcall(entry.bundle.Unload, entry.bundle, false)
    end

    TBH.Client.Mounted[wsid] = nil
    timer.Remove("TBH.HostGo." .. wsid)
    timer.Remove("TBH.HostGuard." .. wsid)
    if TBH.Client.HostGo then TBH.Client.HostGo[wsid] = nil end
    if istable(TBH.Client.Known[wsid]) then
        TBH.Client.Known[wsid].autoForce = 0
    end

    if TBH.Client.HostLoading == wsid and not (TBH.DLToasts and IsValid(TBH.DLToasts[wsid])) then
        TBH.Client.HostLoading = nil
    end

    TBH.Diag("[client] force reload: dropped our copy of " .. tostring(wsid))
    hook.Run("TBH.ClientListChanged")
end)

TBH.Net:Receive("mount", function()
    local wsid  = net.ReadString()
    local title = net.ReadString()
    local maps  = ReadMaps()

    TBH.Diag("[client] mount received: " .. tostring(wsid) .. " '" .. string_sub(tostring(title), 1, 50) .. "'")

    if TBH.DiagState.Active and wsid == TBH.DiagState.RequestedWSID and not TBH.DiagState.CollectionConfirmed then
        TBH.DiagState.RequestedWSID = nil
        TBH.Diag("[client] WARNING: server is hotloading our request as a SINGLE addon")
        TBH.DiagAutoCleanup(120)
    end

    TBH.Client.Known[wsid] = { title = title, time = os.time(), maps = maps }
    if TBH.FetchAddonMeta then TBH.FetchAddonMeta(wsid) end
    hook.Run("TBH.ClientListChanged")

    if TBH.Client.AutoLoadMap[wsid] then
        TBH.Client.AutoLoadMap[wsid] = nil

        timer.Simple(3, function()
            if istable(maps) and #maps == 1 then
                TBH.NotifyLocally("Map addon is on the server - switching to \"" .. maps[1] .. "\"...", 0)
                TBH.RequestLoadMap(maps[1])
            elseif istable(maps) and #maps > 1 then
                TBH.NotifyLocally("That addon contains " .. #maps .. " maps - right-click it in the Hotloader tab to pick one", 3)
            else
                TBH.NotifyLocally("That addon turned out to contain no maps!", 2)
            end
        end)
    end

    if IsLiveMounted(wsid) then
        TBH.Diag("[client] already mounted - acking immediately: " .. tostring(wsid))
        ReportResult(wsid, true, 0, "already mounted")
        return
    end

    TBH.ClientEnqueue(wsid, title)
end)

TBH.Net:Receive("sync", function()
    local count = net.ReadUInt(16)
    local pending = 0
    local serverList = {}

    for _ = 1, count do
        local wsid  = net.ReadString()
        local title = net.ReadString()
        local maps  = ReadMaps()

        serverList[wsid] = true
        TBH.Client.Known[wsid] = { title = title, time = os.time(), maps = maps }
        if TBH.FetchAddonMeta then TBH.FetchAddonMeta(wsid) end

        if not IsLiveMounted(wsid) then
            TBH.ClientEnqueue(wsid, title)
            pending = pending + 1
        end
    end

    for wsid, _ in pairs(TBH.Client.Known) do
        if not serverList[wsid] and not IsLiveMounted(wsid) then
            local queued = false
            for i = 1, #TBH.Client.Queue do
                if TBH.Client.Queue[i].wsid == wsid then
                    queued = true
                    break
                end
            end
            if not queued then
                TBH.Client.Known[wsid] = nil
            end
        end
    end

    if pending > 0 then
        TBH.NotifyLocally("Syncing " .. pending .. " hotloaded addon(s) - sit tight...", 0)
    end

    hook.Run("TBH.ClientListChanged")
end)

TBH.Net:Receive("status", function()
    local level = net.ReadUInt(8)
    local msg = net.ReadString()
    TBH.Diag("[client] server status: " .. msg)
    TBH.NotifyLocally(msg, level)
end)

--------------------------------------------------------------------------------
-- Batch progress HUD
--------------------------------------------------------------------------------

TBH.Client.Batch = TBH.Client.Batch or { active = false }

TBH.Net:Receive("batchprog", function()
    local done  = net.ReadUInt(8)
    local total = net.ReadUInt(8)
    local title = net.ReadString()

    if not TBH.DiagState.Active then
        TBH.DiagStart("collection batch announced by server: '" .. string_sub(tostring(title), 1, 60) .. "' (" .. total .. " addons)")
    else
        TBH.Diag("[client] batch progress: " .. done .. "/" .. total)
    end

    TBH.DiagState.CollectionConfirmed = true
    TBH.Client.Batch = { active = true, done = done, total = total, title = title }
end)

TBH.Net:Receive("batchend", function()
    local total = net.ReadUInt(8)
    local title = net.ReadString()

    TBH.Diag("[client] collection COMPLETE: " .. total .. " addons - rebuilding spawnmenu once")
    TBH.Client.Batch = { active = false }

    if total > 0 then
        TBH.NotifyLocally("Collection \"" .. title .. "\" complete - " .. total .. " addons hotloaded!", 1, 8)
    end

    TBH.QueueSpawnMenuRefresh(1)

    timer.Simple(10, function()
        TBH.DiagEnd("collection complete + menu rebuild settled")
    end)
end)

hook.Add("HUDPaint", "TBH.BatchProgress", function()
    local b = TBH.Client.Batch
    if not b or not b.active or (b.total or 0) <= 0 then return end

    local w, h = 300, 66
    local x = ScrW() - w - 24
    local y = ScrH() - h - 80

    draw.RoundedBox(6, x, y, w, h, Color(16, 20, 17, 235))
    draw.RoundedBoxEx(6, x, y, 5, h, TBH.Colors.accent, true, false, true, false)

    draw.SimpleText("HOTLOADING COLLECTION", "TBH.Small", x + 14, y + 8, TBH.Colors.tag)
    draw.SimpleText(string_sub(b.title or "?", 1, 36), "TBH.Body", x + 14, y + 24, TBH.Colors.text)
    draw.SimpleText((b.done or 0) .. " / " .. b.total, "TBH.Body", x + w - 14, y + 8, TBH.Colors.tag, TEXT_ALIGN_RIGHT)

    local bw = w - 28
    local frac = math.Clamp((b.done or 0) / math.max(b.total or 1, 1), 0, 1)

    draw.RoundedBox(2, x + 14, y + 46, bw, 8, TBH.Colors.bgPanel2)
    if frac > 0 then
        draw.RoundedBox(2, x + 14, y + 46, bw * frac, 8, TBH.Colors.tag)
    end
end)

TBH.Net:Receive("dropentry", function()
    local wsid = net.ReadString()

    if not TBH.DiagState.Active then
        TBH.DiagStart("server resolved our request as a COLLECTION (" .. tostring(wsid) .. ")")
    end

    TBH.DiagState.CollectionConfirmed = true
    TBH.Diag("[client] dropping optimistic card for collection id " .. tostring(wsid))

    if TBH.Client.Known[wsid] and not IsLiveMounted(wsid) then
        TBH.Client.Known[wsid] = nil
        hook.Run("TBH.ClientListChanged")
    end
end)

TBH.Net:Receive("unload", function()
    local wsid = net.ReadString()
    local removeEntities = net.ReadBool()

    local entry = TBH.Client.Mounted[wsid]
    if istable(entry) then
        local bundle = entry.bundle
        if istable(bundle) and isfunction(bundle.Unload) then
            local ok, err = pcall(bundle.Unload, bundle, removeEntities)
            if not ok then
                MsgC(TBH.Colors.error, "[Hotloader] unload crashed: " .. tostring(err) .. "\n")
            end
        end
        entry.unloaded = true
    end

    ClearPendingRequest(wsid, true)

    hook.Run("TBH.ClientListChanged")
end)

local function ClientHasUnmountModule()
    if TBH.ClientCanUnmount then return true end

    local ok, err = TBH.DetectGmaUnmountModule()
    if ok then
        TBH.ClientCanUnmount = true
        TBH.ClientUnmountError = nil
        return true
    end

    TBH.ClientUnmountError = err
    return false
end

TBH.Net:Receive("fullunload", function()
    local wsid = net.ReadString()
    local removeEntities = net.ReadBool()

    local entry = TBH.Client.Mounted[wsid]
    local sampleFile = nil

    if istable(entry) and istable(entry.bundle) and istable(entry.bundle.FlatFiles) then
        for i = 1, math.min(#entry.bundle.FlatFiles, 50) do
            local f = entry.bundle.FlatFiles[i]
            if isstring(f) and file.Exists(f, "GAME") then
                sampleFile = f
                break
            end
        end
    end

    if istable(entry) then
        local bundle = entry.bundle
        if istable(bundle) and isfunction(bundle.Unload) then
            local ok, err = pcall(bundle.Unload, bundle, removeEntities)
            if not ok then
                MsgC(TBH.Colors.error, "[Hotloader] full-unload crashed: " .. tostring(err) .. "\n")
            end
        end
        entry.unloaded = true
    end

    ClearPendingRequest(wsid, true)

    if ClientHasUnmountModule() then
        local removed = false
        local lastDetail = nil

        for _ = 1, 6 do
            local ok, dispatched, detail = pcall(gmaunmount.Unmount, tostring(wsid))
            if (not ok or not dispatched) and TBH.Client.GmaPaths and TBH.Client.GmaPaths[wsid] then
                ok, dispatched, detail = pcall(gmaunmount.Unmount, TBH.Client.GmaPaths[wsid])
            end
            lastDetail = ok and detail or dispatched
            if not ok or not dispatched then break end
            removed = true
            if not (isstring(detail) and string_find(detail, "more mount", 1, true)) then break end
        end

        if removed and sampleFile then
            removed = not file.Exists(sampleFile, "GAME")
        end

        if removed then
            TBH.Client.Mounted[wsid] = nil
            TBH.NotifyLocally("Fully unloaded \"" .. (entry and entry.title or wsid) .. "\" - Lua AND files unmounted", 1)
        else
            TBH.NotifyLocally("Soft-unloaded \"" .. (entry and entry.title or wsid) .. "\" - local files stayed mounted (" .. tostring(lastDetail or "unmount failed") .. ")", 3)
        end
    else
        TBH.NotifyLocally("Unloaded \"" .. (entry and entry.title or wsid) .. "\" (Lua removed; local files stay mounted - client module: " .. tostring(TBH.ClientUnmountError or "") .. ")", 3)
    end

    TBH.Client.GmaPaths[wsid] = nil
    hook.Run("TBH.ClientListChanged")
end)

TBH.Net:Receive("chatmsg", function()
    local level    = net.ReadUInt(8)
    local duration = net.ReadUInt(8)
    local msg      = net.ReadString()

    local color = TBH.Colors.text
    if level == 1 then color = Color(190, 240, 160) end
    if level == 3 then color = TBH.Colors.warn end

    chat.AddText(TBH.Colors.tag, "[Hotloader] ", color, msg)

    if isnumber(duration) and duration > 0 then
        notification.AddLegacy("[Hotloader] " .. string_sub(msg, 1, 140), NOTIFY_GENERIC, math.Clamp(duration, 1, 30))
    end
end)

--------------------------------------------------------------------------------
-- Listen host fallback: download on the server's behalf
--------------------------------------------------------------------------------

local StartHostDownload

PumpHostRetry = function()
    if TBH.Client.HostLoading ~= nil then return end
    if not TBH.Client.HostRetry then return end

    local nextUp = table.remove(TBH.Client.HostRetry, 1)
    if not nextUp then return end

    timer.Simple(1, function()
        if TBH.Client.HostLoading ~= nil then
            table.insert(TBH.Client.HostRetry, 1, nextUp)
            return
        end

        if isfunction(StartHostDownload) then
            TBH.NotifyLocally("Starting queued host download \"" .. (nextUp.title ~= "" and nextUp.title or nextUp.wsid) .. "\"...", 0)
            StartHostDownload(nextUp.wsid, nextUp.title or "")
        end
    end)
end

StartHostDownload = function(wsid, titleHint)
    if TBH.MarkWatched then TBH.MarkWatched(wsid) end

    TBH.Diag("[client] host download starting: " .. tostring(wsid))

    if IsLiveMounted(wsid) then return end
    if TBH.Client.HostLoading == wsid then return end

    TBH.Client.HostLoading = wsid

    local function HostFail(reason)
        if TBH.Client.HostLoading ~= wsid then return end
        TBH.Client.HostLoading = nil
        ClearPendingRequest(wsid, false)
        PumpHostRetry()

        TBH.Diag("[client] host download FAILED: " .. tostring(reason))
        TBH.NotifyLocally("Host download of " .. wsid .. " failed: " .. tostring(reason), 2)

        TBH.Net:Start("hostfail")
        net.WriteString(wsid)
        net.SendToServer()
    end

    TBH.Diag("[client] host DownloadUGC CALLING for " .. tostring(wsid))

    TBH.DownloadUGCTracked(wsid, titleHint, function(path, gmaFile)
        if TBH.Client.HostLoading ~= wsid then return end

        if not path or not gmaFile then
            return HostFail("download failed")
        end

        local notAddon = TBH.WhyNotAnAddon(path)
        if notAddon then
            return HostFail(notAddon)
        end

        TBH.Diag("[client] host MountGMA CALLING: " .. tostring(path))
        local ok, files = game.MountGMA(path)

        if not ok or not istable(files) then
            return HostFail("mount failed")
        end

        TBH.Diag("[client] host MountGMA ok: " .. #files .. " files mounted")
        TBH.Client.GmaPaths[wsid] = path

        local cleanFiles, seen = {}, {}
        for _, f in pairs(files) do
            if not seen[f] then
                seen[f] = true
                cleanFiles[#cleanFiles + 1] = f
            end
        end

        local title = TBH.GetGMATitle(path) or titleHint
        if not isstring(title) or title == "" then title = wsid end

        local compressed = util.Compress(util.TableToJSON(cleanFiles))
        if not compressed then
            return HostFail("could not package the file list")
        end

        local total = math.ceil(#compressed / 60000)
        if total < 1 or total > 255 then
            return HostFail("addon file list too big")
        end

        for i = 1, total do
            local chunk = string_sub(compressed, (i - 1) * 60000 + 1, i * 60000)
            TBH.Net:Start("hostchunk")
            net.WriteString(wsid)
            net.WriteUInt(total, 8)
            net.WriteUInt(i, 8)
            net.WriteUInt(#chunk, 16)
            net.WriteData(chunk, #chunk)
            net.SendToServer()
        end

        TBH.Net:Start("hostdone")
        net.WriteString(wsid)
        net.WriteString(title)
        net.SendToServer()

        if not game.SinglePlayer() then
            TBH.Client.HostLoading = nil
            PumpHostRetry()
        end

        local function FinishHostClient()
            timer.Remove("TBH.HostGuard." .. wsid)

            if game.SinglePlayer() and TBH.Client.HostLoading == wsid then
                TBH.Client.HostLoading = nil
            end

            TBH.Net:Start("hostclientdone")
            net.WriteString(wsid)
            net.SendToServer()

            if game.SinglePlayer() then PumpHostRetry() end
        end

        local function RunClientInit()
            if TBH.ScanConflicts then pcall(TBH.ScanConflicts, wsid, title, cleanFiles) end

            local okCreate, bundle = pcall(TBH.Bundle.Create, TBH.Bundle, cleanFiles, title, wsid)
            bundle = (okCreate and istable(bundle)) and bundle or nil

            if not bundle then
                TBH.Client.Mounted[wsid] = {
                    title = title,
                    files = #cleanFiles,
                    time = os.time(),
                    errors = 1,
                    maps = TBH.ExtractMaps(cleanFiles),
                    unloaded = false,
                }
                TBH.NotifyLocally("Client init of \"" .. title .. "\" crashed (see console)", 2)
                hook.Run("TBH.ClientListChanged")
                FinishHostClient()
                return
            end

            local okInit = pcall(bundle.Initialize, bundle, function(b)
                local okDone = pcall(function()
                    TBH.Client.Mounted[wsid] = {
                        title    = title,
                        files    = #cleanFiles,
                        time     = os.time(),
                        errors   = #b.Errors,
                        maps     = TBH.ExtractMaps(cleanFiles),
                        bundle   = b,
                        unloaded = false,
                    }
                end)

                if not okDone then
                    TBH.Client.Mounted[wsid] = {
                        title = title,
                        files = #cleanFiles,
                        time = os.time(),
                        errors = 1,
                        maps = TBH.ExtractMaps(cleanFiles),
                        unloaded = false,
                    }
                    TBH.NotifyLocally("Client init of \"" .. title .. "\" crashed (see console)", 2)
                elseif #b.Errors > 0 then
                    TBH.NotifyLocally("\"" .. title .. "\" hotloaded with " .. #b.Errors .. " Lua error(s) (see console)", 3)
                else
                    TBH.NotifyLocally("\"" .. title .. "\" hotloaded!", 1)
                end

                hook.Run("TBH.ClientListChanged")
                FinishHostClient()
            end)

            if not okInit then
                TBH.Client.Mounted[wsid] = {
                    title = title,
                    files = #cleanFiles,
                    time = os.time(),
                    errors = 1,
                    maps = TBH.ExtractMaps(cleanFiles),
                    unloaded = false,
                }
                TBH.NotifyLocally("Client init of \"" .. title .. "\" crashed (see console)", 2)
                hook.Run("TBH.ClientListChanged")
                FinishHostClient()
            end
        end

        if game.SinglePlayer() then
            TBH.Client.HostGo = TBH.Client.HostGo or {}

            local fired = false
            local function Go()
                if fired then return end
                fired = true

                timer.Remove("TBH.HostGo." .. wsid)
                TBH.Client.HostGo[wsid] = nil
                timer.Simple(0.5, RunClientInit)
            end

            TBH.Client.HostGo[wsid] = Go
            timer.Create("TBH.HostGo." .. wsid, 120, 1, Go)

            timer.Create("TBH.HostGuard." .. wsid, 600, 1, function()
                if TBH.Client.HostLoading == wsid then
                    TBH.Client.HostLoading = nil
                    PumpHostRetry()
                end
            end)
        else
            timer.Simple(1.5, RunClientInit)
        end
    end)
end

TBH.Net:Receive("hostgo", function()
    local wsid = net.ReadString()
    local go = TBH.Client.HostGo and TBH.Client.HostGo[wsid]
    TBH.Diag("[client] server finished initializing " .. tostring(wsid) .. " - running client init now")
    if isfunction(go) then go() end
end)

function TBH.RequestGamemode(what)
    TBH.Net:Start("gmswitch")
    net.WriteString(what)
    net.SendToServer()
end

TBH.Net:Receive("gmfound", function()
    local _, key, name, title = net.ReadString(), net.ReadString(), net.ReadString(), net.ReadString()

    TBH.NotifyLocally("\"" .. title .. "\" contains the game mode " .. name, 1, 8)

    Derma_Query(
        "\"" .. title .. "\" contains the game mode " .. name .. ".\n\n" ..
        "Garry's Mod can only change game mode by restarting the map.\n" ..
        "Switch to " .. name .. " now? (everything you hotloaded stays mounted)",
        "Hotloader - game mode",
        "Switch now", function() TBH.RequestGamemode(key) end,
        "Not now", function() end
    )
end)

TBH.Net:Receive("reqlist", function()
    local mainId = net.ReadString()
    local mainTitle = net.ReadString()
    local n = net.ReadUInt(8)

    local main = TBH.Client.Known[mainId]
    local baseTime = (istable(main) and main.time or os.time()) + 1
    local label = mainTitle ~= "" and mainTitle or mainId

    for _ = 1, n do
        local rid = net.ReadString()
        local rtitle = net.ReadString()

        if TBH.IsValidWSID(rid) then
            local k = TBH.Client.Known[rid]
            if not istable(k) then
                k = { time = baseTime }
                TBH.Client.Known[rid] = k
            end
            if rtitle ~= "" then k.title = rtitle end
            k.requiredFor = label
        end
    end

    hook.Run("TBH.ClientListChanged")
end)

TBH.Net:Receive("hostdl", function()
    local wsid = net.ReadString()
    local titleHint = net.ReadString()

    TBH.Diag("[client] server routed download through host client: " .. tostring(wsid))

    local known = TBH.Client.Known[wsid]
    if not istable(known) then
        TBH.Client.Known[wsid] = { title = titleHint ~= "" and titleHint or wsid, time = os.time() }
    else
        known.unloaded = nil
        if titleHint ~= "" and (not known.title or known.title == wsid or string_find(known.title, "^required addon")) then
            known.title = titleHint
        end
    end
    hook.Run("TBH.ClientListChanged")

    if TBH.MarkWatched then TBH.MarkWatched(wsid) end

    if IsLiveMounted(wsid) then return end
    if TBH.Client.HostLoading == wsid then return end

    if TBH.Client.HostLoading ~= nil then
        TBH.Client.HostRetry = TBH.Client.HostRetry or {}
        TBH.Client.HostRetry[#TBH.Client.HostRetry + 1] = { wsid = wsid, title = titleHint }
        TBH.NotifyLocally("Another host download is running - \"" .. (titleHint ~= "" and titleHint or wsid) .. "\" queued next", 3)
        return
    end

    StartHostDownload(wsid, titleHint)
end)

--------------------------------------------------------------------------------
-- Client request helpers & Required Items scraper
--------------------------------------------------------------------------------

function TBH.RequestLoadMap(mapname)
    if not isstring(mapname) or mapname == "" then return end

    surface.PlaySound("buttons/button15.wav")
    TBH.NotifyLocally("Requesting map change to \"" .. mapname .. "\"...", 0)

    TBH.Net:Start("loadmap")
    net.WriteString(mapname)
    net.SendToServer()
end

function TBH.RequestUnload(wsid, removeEntities)
    if not TBH.IsValidWSID(wsid) then return end

    ClearPendingRequest(wsid, false)

    TBH.Net:Start("unloadreq")
    net.WriteString(wsid)
    net.WriteBool(removeEntities or false)
    net.SendToServer()
end

function TBH.RequestFullUnload(wsid, removeEntities)
    if not TBH.IsValidWSID(wsid) then return end

    ClearPendingRequest(wsid, false)

    TBH.Net:Start("fullunloadreq")
    net.WriteString(wsid)
    net.WriteBool(removeEntities or false)
    net.SendToServer()
end

function TBH.RequestForceReload(wsid, titleHint)
    if not TBH.IsValidWSID(wsid) then return false end

    surface.PlaySound("buttons/button15.wav")

    TBH.Net:Start("forcereload")
    net.WriteString(wsid)
    net.WriteString(string_sub(tostring(titleHint or ""), 1, 100))
    net.SendToServer()

    return true
end

local REQ_JS = [==[
(function () {
    try {
        var ids = [];

        function take(root) {
            var as = root.querySelectorAll('a[href]');
            for (var i = 0; i < as.length; i++) {
                var m = /[?&]id=(\d+)/.exec(as[i].getAttribute('href') || '');
                if (m && ids.indexOf(m[1]) < 0) { ids.push(m[1]); }
            }
        }

        var box = document.getElementById('RequiredItems') || document.querySelector('.requiredItemsContainer');
        if (box) { take(box); }

        if (!ids.length) {
            var heads = document.querySelectorAll('div, span, h1, h2, h3, h4');
            for (var h = 0; h < heads.length && !ids.length; h++) {
                var t = (heads[h].childElementCount === 0 ? (heads[h].textContent || '') : '').trim().toLowerCase();
                if (t === 'required items') {
                    var p = heads[h].parentNode;
                    for (var up = 0; up < 3 && p && !ids.length; up++) { take(p); p = p.parentNode; }
                }
            }
        }

        tbhreq.found(ids.join(','));
    } catch (e) {
        tbhreq.found('');
    }
})();
]==]

local function ScrapeRequired(wsid, callback)
    local done = false
    local panel

    local function Finish(ids)
        if done then return end
        done = true

        timer.Remove("TBH.ReqScrape." .. wsid)
        if IsValid(panel) then panel:Remove() end
        callback(ids)
    end

    panel = vgui.Create("DHTML")
    if not IsValid(panel) then return callback(nil) end

    panel:SetSize(320, 240)
    panel:SetPos(-3000, -3000)
    panel:SetMouseInputEnabled(false)
    panel:SetKeyboardInputEnabled(false)

    panel:AddFunction("tbhreq", "found", function(csv)
        local ids = {}
        for id in string.gmatch(tostring(csv or ""), "%d+") do
            if id ~= tostring(wsid) then ids[#ids + 1] = id end
        end
        Finish(ids)
    end)

    panel.OnDocumentReady = function(s, url)
        if not string_find(tostring(url or ""), "filedetails", 1, true) then return end
        s:RunJavascript(REQ_JS)
    end

    timer.Create("TBH.ReqScrape." .. wsid, 12, 1, function() Finish(nil) end)
    panel:OpenURL("https://steamcommunity.com/sharedfiles/filedetails/?id=" .. wsid)
end

function TBH.LookupRequiredClient(wsid, callback)
    local ordered, seen, lookups = {}, { [wsid] = true }, 0
    local finished = false

    local function Done(ok)
        if finished then return end
        finished = true
        timer.Remove("TBH.ReqLookupAll." .. wsid)
        callback((ok and #ordered > 0) and ordered or nil)
    end

    timer.Create("TBH.ReqLookupAll." .. wsid, 30, 1, function() Done(#ordered > 0) end)

    local function Walk(id, depth, done)
        lookups = lookups + 1

        ScrapeRequired(id, function(ids)
            if finished then return end
            if not ids then return done(false) end

            if depth >= 2 or lookups >= 8 then
                for _, rid in ipairs(ids) do
                    if not seen[rid] then
                        seen[rid] = true
                        ordered[#ordered + 1] = rid
                    end
                end
                return done(true)
            end

            local i = 0
            local function NextChild()
                i = i + 1
                local rid = ids[i]
                if not rid then return done(true) end
                if seen[rid] then return NextChild() end

                seen[rid] = true
                Walk(rid, depth + 1, function()
                    ordered[#ordered + 1] = rid
                    NextChild()
                end)
            end

            NextChild()
        end)
    end

    Walk(wsid, 0, function(ok) Done(ok) end)
end

local AUTO_FORCE_AFTER = 45
local AUTO_FORCE_MAX   = 2

timer.Create("TBH.RequestWatchdog", 5, 0, function()
    local now = os.time()

    for wsid, entry in pairs(TBH.Client.Known or {}) do
        if istable(entry) and entry.requested and not entry.unloaded and not IsLiveMounted(wsid) then
            local alive = TBH.Client.HostLoading ~= nil
                or TBH.Client.Current ~= nil
                or (TBH.DLToasts and next(TBH.DLToasts) ~= nil)

            if not alive and istable(TBH.Client.Queue) then
                for i = 1, #TBH.Client.Queue do
                    if TBH.Client.Queue[i].wsid == wsid then
                        alive = true
                        break
                    end
                end
            end

            if alive then
                entry.time = now
            elseif now - (entry.time or now) >= AUTO_FORCE_AFTER then
                if TBH.CVarAutoRetry and TBH.CVarAutoRetry:GetBool() then
                    entry.autoForce = (entry.autoForce or 0) + 1
                    entry.time = now

                    if entry.autoForce <= AUTO_FORCE_MAX then
                        TBH.NotifyLocally("No answer for \"" .. tostring(entry.title or wsid) .. "\" after " .. AUTO_FORCE_AFTER .. "s - forcing an addon reload automatically (" .. entry.autoForce .. "/" .. AUTO_FORCE_MAX .. ")", 3, 6)
                        TBH.Diag("[client] request watchdog: no answer for " .. tostring(wsid) .. " - auto force reload " .. entry.autoForce)
                        TBH.RequestForceReload(wsid, entry.title)
                    elseif entry.autoForce == AUTO_FORCE_MAX + 1 then
                        entry.requested = nil
                        TBH.NotifyLocally("Still no answer for \"" .. tostring(entry.title or wsid) .. "\" - check the Activity feed, or right-click it -> Force addon reload", 2, 8)
                    end
                else
                    entry.requested = nil
                    entry.autoForce = nil
                    entry.time = now
                    TBH.Diag("[client] request watchdog: no answer for " .. tostring(wsid) .. " after " .. AUTO_FORCE_AFTER .. "s (auto-retry disabled)")
                    TBH.NotifyLocally("No answer for \"" .. tostring(entry.title or wsid) .. "\" after " .. AUTO_FORCE_AFTER .. "s - auto-retry is off (right-click it -> Force addon reload if needed)", 3, 6)
                    hook.Run("TBH.ClientListChanged")
                end
            end
        end
    end
end)

function TBH.RequestHotload(input, titleHint, autoLoadMap)
    local wsid = TBH.ExtractWSID(input)

    if not wsid then
        TBH.NotifyLocally("That doesn't look like a workshop id or url", 2)
        return false
    end

    TBH.DiagStart("hotload request submitted for " .. wsid .. (autoLoadMap and " (LOAD MAP button)" or ""))
    TBH.DiagState.RequestedWSID = wsid
    TBH.DiagAutoCleanup(30)

    local existing = TBH.Client.Known[wsid]
    if not existing then
        TBH.Client.Known[wsid] = {
            title     = (titleHint ~= nil and titleHint ~= "" and titleHint) or wsid,
            time      = os.time(),
            requested = true,
        }
        if TBH.FetchAddonMeta then TBH.FetchAddonMeta(wsid) end
        hook.Run("TBH.ClientListChanged")
    elseif existing.unloaded or not IsLiveMounted(wsid) then
        existing.unloaded = nil
        existing.requested = true
        existing.time = os.time()
        existing.autoForce = 0
        hook.Run("TBH.ClientListChanged")
    end

    if autoLoadMap then
        TBH.Client.AutoLoadMap[wsid] = true
    end

    surface.PlaySound("buttons/button15.wav")
    TBH.NotifyLocally("Requesting hotload of \"" .. ((titleHint and titleHint ~= "") and titleHint or wsid) .. "\"...", 0)

    local function SendRequest(reqIds)
        TBH.Net:Start("req")
        net.WriteString(wsid)
        net.WriteBool(true)
        net.WriteString(string_sub(tostring(titleHint or ""), 1, 100))

        net.WriteBool(istable(reqIds))
        if istable(reqIds) then
            local n = math.min(#reqIds, 32)
            net.WriteUInt(n, 8)
            for i = 1, n do net.WriteString(reqIds[i]) end
        end

        net.SendToServer()
    end

    if TBH.ServerInfo and TBH.ServerInfo.requirements == false then
        SendRequest(nil)
    else
        TBH.LookupRequiredClient(wsid, function(reqIds)
            TBH.Diag("[client] required items read from workshop page of " .. wsid .. ": " .. (reqIds and #reqIds or "none / unreadable"))
            SendRequest(reqIds)
        end)
    end

    return true
end
