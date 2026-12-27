-- Server hotloading pipeline:
--   request -> requirements/collections -> DownloadUGC / listen-host fallback ->
--   MountGMA -> Bundle init -> broadcast & delivery check -> client sync gate ->
--   late-join sync -> unload/fullunload -> map & gamemode switch.

if not SERVER then return end

local string_find   = string.find
local string_match  = string.match
local string_gsub   = string.gsub
local string_sub    = string.sub
local string_gmatch = string.gmatch

TBH.Server = TBH.Server or {
    Queue          = {},
    Current        = nil,
    Mounted        = {},
    FailedUntil    = {},
    PlayerCooldown = {},
    HostBundles    = {},
    HostPending    = {},
    Sync           = {},
    Batch          = { title = nil, total = 0, done = 0 },
    AckWait        = nil,
    Delivery       = {},
    ClientReqs     = {},
    GmaPaths       = {},
}

--------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------

local function StatusTo(ply, msg, level)
    if IsValid(ply) then
        TBH.Net:Start("status")
        net.WriteUInt(level or 0, 8)
        net.WriteString(string_sub(msg, 1, 220))
        net.Send(ply)
    else
        local color = TBH.Colors.text
        if level == 1 then color = TBH.Colors.ok end
        if level == 2 then color = TBH.Colors.error end
        if level == 3 then color = TBH.Colors.warn end
        TBH.Msg(msg, color)
    end
end

local function ChatBroadcast(msg, level, duration)
    if not TBH.CVarAnnounce:GetBool() then return end

    TBH.Net:Start("chatmsg")
    net.WriteUInt(level or 0, 8)
    net.WriteUInt(isnumber(duration) and math.Clamp(duration, 0, 30) or 0, 8)
    net.WriteString(string_sub(msg, 1, 240))
    net.Broadcast()
end

local function CanHotload(ply)
    return true
end
TBH.Server.CanHotload = CanHotload

local function FindHostPlayer()
    for _, p in ipairs(player.GetAll()) do
        if p:IsListenServerHost() then return p end
    end
end

local function WriteMaps(maps)
    local count = istable(maps) and math.min(#maps, 255) or 0
    net.WriteUInt(count, 8)

    for i = 1, count do
        net.WriteString(maps[i])
    end
end

--------------------------------------------------------------------
-- Delivery check
--------------------------------------------------------------------

local DELIVERY_RESEND = { [25] = true, [70] = true }
local DELIVERY_FINAL  = 150

local function DeliveryCount(d)
    local ok, failed, pending = 0, 0, 0

    for _, st in pairs(d.players) do
        if st.state == "ok" then ok = ok + 1
        elseif st.state == "failed" then failed = failed + 1
        else pending = pending + 1 end
    end

    return ok, failed, pending
end

local function DeliveryNotify(d, msg, level)
    local told = {}

    if IsValid(d.requester) then
        StatusTo(d.requester, msg, level)
        told[d.requester] = true
    end

    for _, p in ipairs(player.GetAll()) do
        if p:IsListenServerHost() and not told[p] then StatusTo(p, msg, level) end
    end

    if not IsValid(d.requester) then StatusTo(nil, msg, level) end
end

local function DeliveryNames(d, state)
    local names = {}

    for _, st in pairs(d.players) do
        if st.state == state then
            local text = st.name
            if state == "failed" and st.err and st.err ~= "" then
                text = text .. " (" .. string_sub(st.err, 1, 60) .. ")"
            end
            names[#names + 1] = text
        end
    end

    table.sort(names)
    return table.concat(names, ", ")
end

local function DeliveryStop(wsid)
    timer.Remove("TBH.Delivery." .. wsid)
end

local function DeliveryReport(wsid, d, final)
    local ok, failed, pending = DeliveryCount(d)
    local total = ok + failed + pending
    local title = tostring(d.title)

    if failed == 0 and pending == 0 then
        d.finished = true
        DeliveryStop(wsid)
        TBH.Diag("[server] delivery check: '" .. title .. "' reached all " .. total .. " player(s)")
        DeliveryNotify(d, "\"" .. title .. "\" reached everyone (" .. ok .. "/" .. total .. " players have it)", 1)
        return
    end

    if not final then return end

    d.finished = true
    DeliveryStop(wsid)

    local parts = { "Delivery check for \"" .. title .. "\": " .. ok .. "/" .. total .. " players have it." }
    if pending > 0 then parts[#parts + 1] = "No answer from: " .. DeliveryNames(d, "pending") .. "." end
    if failed > 0 then parts[#parts + 1] = "Failed: " .. DeliveryNames(d, "failed") .. "." end
    parts[#parts + 1] = "They can type hotloader_resync."

    local msg = table.concat(parts, " ")
    TBH.Diag("[server] delivery check FINAL: " .. msg)
    DeliveryNotify(d, msg, 3)
    ChatBroadcast(msg, 3)
end

local function DeliveryResend(wsid, d, seconds)
    local targets = {}

    for ply, st in pairs(d.players) do
        if IsValid(ply) and st.state == "pending" then
            st.attempts = st.attempts + 1
            targets[#targets + 1] = ply
        end
    end

    if #targets == 0 then return end

    local mounted = TBH.Server.Mounted[wsid]

    TBH.Net:Start("mount")
    net.WriteString(wsid)
    net.WriteString(d.title)
    WriteMaps(mounted and mounted.maps or {})
    net.Send(targets)

    TBH.Diag("[server] delivery check: no answer after " .. seconds .. "s - resent '" .. tostring(d.title) .. "' to " .. #targets .. " player(s)")
end

local function DeliveryStart(wsid, title, requester, targets)
    local d = { wsid = wsid, title = title, requester = requester, started = CurTime(), players = {} }

    for _, p in ipairs(targets) do
        d.players[p] = { state = "pending", attempts = 1, name = p:Nick() }
    end

    TBH.Server.Delivery[wsid] = d

    local ticks = 0
    timer.Create("TBH.Delivery." .. wsid, 5, 0, function()
        ticks = ticks + 1
        local t = ticks * 5

        for ply in pairs(d.players) do
            if not IsValid(ply) then d.players[ply] = nil end
        end

        if next(d.players) == nil then
            d.finished = true
            DeliveryStop(wsid)
            return
        end

        DeliveryReport(wsid, d, false)
        if d.finished then return end

        if DELIVERY_RESEND[t] then DeliveryResend(wsid, d, t) end
        if t >= DELIVERY_FINAL then DeliveryReport(wsid, d, true) end
    end)
end

local function DeliveryOnResult(ply, wsid, ok, err)
    local d = TBH.Server.Delivery[wsid]
    if not d or d.finished then return end

    local st = d.players[ply]
    if not st then return end

    if ok then
        st.state, st.err = "ok", nil
    else
        st.state, st.err = "failed", err
    end

    DeliveryReport(wsid, d, false)
end

TBH.Server.DeliveryStart    = DeliveryStart
TBH.Server.DeliveryOnResult = DeliveryOnResult

concommand.Add("hotloader_delivery", function(ply)
    local any = false

    for wsid, d in pairs(TBH.Server.Delivery) do
        local ok, failed, pending = DeliveryCount(d)
        any = true

        local line = "\"" .. tostring(d.title) .. "\" (" .. wsid .. "): " .. ok .. " ok, " .. failed .. " failed, " .. pending .. " waiting"
        if pending > 0 then line = line .. " - waiting on " .. DeliveryNames(d, "pending") end
        if failed > 0 then line = line .. " - failed: " .. DeliveryNames(d, "failed") end

        StatusTo(IsValid(ply) and ply or nil, line, (failed > 0 or pending > 0) and 3 or 1)
    end

    if not any then StatusTo(IsValid(ply) and ply or nil, "No hotload delivery to check yet", 0) end
end)

--------------------------------------------------------------------
-- Forward declarations for queue / sync gate
--------------------------------------------------------------------

local ProcessQueue
local WaitForClientAcks

local function FinalizeMount(wsid, title, files, requester, skipHost, quiet)
    local cleanFiles, seen = {}, {}
    for _, f in pairs(files) do
        if not seen[f] then
            seen[f] = true
            cleanFiles[#cleanFiles + 1] = f
        end
    end

    local maps = TBH.ExtractMaps(cleanFiles)
    local bundle = TBH.Bundle:Create(cleanFiles, title, wsid)

    bundle:Initialize(function(b)
        TBH.Diag("[server] server init COMPLETE for '" .. string_sub(tostring(title), 1, 50) .. "' (" .. #b.Errors .. " lua error(s))")

        local ok, err = pcall(function()
            TBH.Server.Mounted[wsid] = {
                title = title,
                files = #cleanFiles,
                time = os.time(),
                errors = #b.Errors,
                maps = maps,
                bundle = b,
                unloaded = false,
            }

            local targets = {}
            for _, p in ipairs(player.GetAll()) do
                if not (skipHost and p:IsListenServerHost()) then
                    targets[#targets + 1] = p
                end
            end

            if #targets > 0 then
                TBH.Net:Start("mount")
                net.WriteString(wsid)
                net.WriteString(title)
                WriteMaps(maps)
                net.Send(targets)

                TBH.Diag("[server] mount broadcast sent to " .. #targets .. " player(s)")
                if not quiet then
                    TBH.Server.DeliveryStart(wsid, title, requester, targets)
                end
            end

            local mapInfo = ""
            if #maps > 0 then
                local preview = maps[1]
                if #maps > 1 then preview = preview .. " (+" .. (#maps - 1) .. " more)" end
                mapInfo = " - contains map \"" .. preview .. "\" - hit LOAD MAP in the Q menu!"
            end

            if not quiet then
                ChatBroadcast("Hotloaded \"" .. title .. "\" (" .. #cleanFiles .. " files)" .. mapInfo, 1)
            else
                local batch = TBH.Server.Batch
                batch.done = (batch.done or 0) + 1
                TBH.Diag("[server] batch progress: " .. batch.done .. "/" .. (batch.total or 0) .. " members done")

                TBH.Net:Start("batchprog")
                net.WriteUInt(math.Clamp(batch.done, 0, 255), 8)
                net.WriteUInt(math.Clamp(batch.total or 0, 0, 255), 8)
                net.WriteString(string_sub(batch.title or title, 1, 100))
                net.Broadcast()
            end

            if #maps > 0 then
                StatusTo(requester, "\"" .. title .. "\" hotloaded! Map(s): " .. table.concat(maps, ", "), 1)
            else
                StatusTo(requester, "\"" .. title .. "\" hotloaded on the server!", 1)
            end

            TBH.Server.Sync[wsid] = { ok = 0, failed = 0, total = #targets, failedNames = {} }

            timer.Simple(90, function()
                local track = TBH.Server.Sync[wsid]
                if not track or track.reported then return end
                track.reported = true

                if track.failed > 0 and (quiet or not TBH.Server.Delivery[wsid]) then
                    ChatBroadcast(track.failed .. "/" .. track.total .. " players failed to sync \"" .. title .. "\" (see server console)", 3)
                end
            end)

            hook.Run("TBH.ServerHotloaded", wsid, title, b)
        end)

        if not ok then
            TBH.LogError("FinalizeMount crashed: " .. tostring(err))
            TBH.Diag("[server] FinalizeMount completion CRASHED: " .. string_sub(tostring(err), 1, 200))
            StatusTo(requester, "Hotload of \"" .. title .. "\" crashed during initialization (see server console)", 2)
        end

        if skipHost and game.SinglePlayer() then
            local host = FindHostPlayer()
            if IsValid(host) then
                TBH.Diag("[server] singleplayer: server init done - telling client to run its init")
                TBH.Net:Start("hostgo")
                net.WriteString(wsid)
                net.Send(host)
            end
        end

        if not quiet and IsValid(requester) and not TBH.Server.GamemodeNoted then
            local gmInfo = TBH.GetGamemodeInfo()
            if not gmInfo.pureSandbox then
                TBH.Server.GamemodeNoted = true
                StatusTo(requester, "Note: active game mode is " .. gmInfo.name .. " (not Sandbox). No Q menu? Use hotloader_menu.", 3)
            end
        end

        if not quiet and IsValid(requester) and istable(files) then
            local seenGM = {}
            for i = 1, #files do
                local folder = string_match(string.lower(tostring(files[i])), "^gamemodes/([^/]+)/")
                if folder and not seenGM[folder] then
                    seenGM[folder] = true
                    local gm = TBH.MatchGamemode(folder)
                    if gm then
                        TBH.Net:Start("gmfound")
                        net.WriteString(folder)
                        net.WriteString(gm.key)
                        net.WriteString(gm.name)
                        net.WriteString(string_sub(tostring(title or ""), 1, 100))
                        net.Send(requester)
                        break
                    end
                end
            end
        end

        timer.Remove("TBH.AdvanceGuard." .. wsid)

        if TBH.Server.Current == wsid then
            TBH.Server.Current = nil

            if quiet then
                local settle = math.Clamp(TBH.CVarBatchDelay:GetInt(), 1, 30)
                WaitForClientAcks(wsid, function()
                    timer.Simple(settle, ProcessQueue)
                end)
            else
                timer.Simple(1, ProcessQueue)
            end
        end
    end)

    return bundle
end

--------------------------------------------------------------------
-- Client sync gate
--------------------------------------------------------------------

WaitForClientAcks = function(wsid, proceed)
    local pending, count = {}, 0

    for _, p in ipairs(player.GetAll()) do
        if IsValid(p) and not p:IsBot() then
            pending[p:SteamID()] = true
            count = count + 1
        end
    end

    if count == 0 then
        TBH.Diag("[server] sync gate: no human players")
        return proceed()
    end

    local finished = false

    local function Complete()
        if finished then return end
        finished = true
        timer.Remove("TBH.AckWait")
        if TBH.Server.AckWait and TBH.Server.AckWait.wsid == wsid then
            TBH.Server.AckWait = nil
        end
        proceed()
    end

    TBH.Server.AckWait = {
        wsid = wsid,
        pending = pending,
        Complete = Complete,
    }

    local maxWait = math.Clamp(TBH.CVarTimeout:GetInt(), 30, 300)
    TBH.Diag("[server] sync gate OPEN for " .. wsid .. " - waiting for " .. count .. " player(s), max " .. maxWait .. "s")

    timer.Create("TBH.AckWait", maxWait, 1, function()
        if not finished then
            finished = true
            if TBH.Server.AckWait and TBH.Server.AckWait.wsid == wsid then
                TBH.Server.AckWait = nil
            end
            TBH.Diag("[server] sync gate TIMED OUT after " .. maxWait .. "s")
            TBH.Msg("Batch gate timed out after " .. maxWait .. "s waiting for client syncs - carrying on")
            proceed()
        end
    end)
end

local function FeedAck(ply, wsid)
    local ack = TBH.Server.AckWait
    if ack and IsValid(ply) and not ply:IsBot() and ack.wsid == wsid then
        ack.pending[ply:SteamID()] = nil
        if table.IsEmpty(ack.pending) and ack.Complete then
            TBH.Diag("[server] sync gate COMPLETE for " .. wsid)
            ack.Complete()
        end
    end
end

hook.Add("PlayerDisconnected", "TBH.AckPlayerLeft", function(ply)
    local ack = TBH.Server.AckWait
    if ack and IsValid(ply) and not ply:IsBot() then
        ack.pending[ply:SteamID()] = nil
        if table.IsEmpty(ack.pending) and ack.Complete then
            ack.Complete()
        end
    end
end)

--------------------------------------------------------------------
-- Queue processing
--------------------------------------------------------------------

ProcessQueue = function()
    if TBH.Server.Current ~= nil then return end

    local entry = table.remove(TBH.Server.Queue, 1)

    if not entry then
        local batch = TBH.Server.Batch
        if batch and batch.total and batch.total > 0 then
            TBH.Diag("[server] queue drained - batch COMPLETE: " .. (batch.done or 0) .. "/" .. batch.total)
            TBH.Server.Batch = { title = nil, total = 0, done = 0 }

            TBH.Net:Start("batchend")
            net.WriteUInt(math.Clamp(batch.total, 0, 255), 8)
            net.WriteString(string_sub(batch.title or "collection", 1, 100))
            net.Broadcast()

            TBH.Msg("Collection batch complete: " .. (batch.done or 0) .. "/" .. batch.total .. " addons (" .. tostring(batch.title or "?") .. ")")

            timer.Simple(10, function()
                TBH.DiagEnd("server batch complete")
            end)
        end
        return
    end

    local wsid = entry.wsid
    local title = entry.title or wsid
    TBH.Server.Current = wsid

    if entry.quiet then
        local done = (TBH.Server.Batch.done or 0)
        local total = (TBH.Server.Batch.total or 0)
        TBH.Diag("[server] member " .. (done + 1) .. "/" .. total .. ": '" .. string_sub(tostring(title), 1, 50) .. "' (" .. wsid .. ")")
    else
        TBH.Diag("[server] hotload starting: '" .. string_sub(tostring(title), 1, 50) .. "' (" .. wsid .. ")")
    end

    local timeout = math.Clamp(TBH.CVarTimeout:GetInt(), 30, 900)
    local finished = false

    local function Finish(errMsg)
        if finished then return end
        finished = true
        timer.Remove("TBH.DL." .. wsid)

        if errMsg then
            TBH.Server.Current = nil

            if not entry.quiet and not game.IsDedicated() and string.find(tostring(errMsg), "download", 1, true) then
                local host = FindHostPlayer()
                if IsValid(host) and not TBH.Server.HostPending[wsid] then
                    TBH.Diag("[server] DownloadUGC failed -> falling back to host player")
                    TBH.Server.HostPending[wsid] = { requester = entry.requester }
                    StatusTo(entry.requester, "The server could not download it - trying through the host player's game instead...", 3)

                    timer.Create("TBH.HostWait." .. wsid, 90, 1, function()
                        if TBH.Server.HostPending[wsid] then
                            TBH.Server.HostPending[wsid] = nil
                            TBH.Server.FailedUntil[wsid] = CurTime() + 60
                            StatusTo(entry.requester, "Host download of " .. wsid .. " timed out", 2)
                        end
                    end)

                    TBH.Net:Start("hostdl")
                    net.WriteString(wsid)
                    net.WriteString(title or "")
                    net.Send(host)

                    timer.Simple(1, ProcessQueue)
                    return
                end
            end

            TBH.Server.FailedUntil[wsid] = CurTime() + 60
            TBH.Diag("[server] member FAILED: " .. tostring(errMsg))
            StatusTo(entry.requester, "Hotload of \"" .. title .. "\" failed: " .. errMsg, 2)
            TBH.LogError("Hotload of " .. wsid .. " failed: " .. errMsg)

            local settle = entry.quiet and math.Clamp(TBH.CVarBatchDelay:GetInt(), 1, 30) or 1
            timer.Simple(settle, ProcessQueue)
            return
        end

        local function Valve()
            if TBH.Server.Current ~= wsid then return end
            if TBH.Server.AckWait then
                timer.Create("TBH.AdvanceGuard." .. wsid, 120, 1, Valve)
                return
            end
            TBH.Server.Current = nil
            TBH.Msg("Stall valve: initialization of \"" .. title .. "\" never completed - skipping it")
            ProcessQueue()
        end

        timer.Create("TBH.AdvanceGuard." .. wsid, timeout + 300, 1, Valve)
    end

    timer.Create("TBH.DL." .. wsid, timeout, 1, function()
        Finish("download timed out after " .. timeout .. "s")
    end)

    StatusTo(entry.requester, "Downloading \"" .. title .. "\" on the server...", 0)
    TBH.Msg("Downloading workshop addon " .. wsid .. " (" .. title .. ")...")

    local okCall = pcall(steamworks.DownloadUGC, wsid, function(path, gmaFile)
        local okCB, errCB = pcall(function()
            if finished then return end

            if not path or not gmaFile then
                return Finish("download failed (addon hidden, removed, or Steam unreachable?)")
            end

            local notAddon = TBH.WhyNotAnAddon(path)
            if notAddon then
                return Finish("skipped, " .. notAddon)
            end

            local ok, files = game.MountGMA(path)
            if not ok or not istable(files) then
                return Finish("game.MountGMA failed")
            end

            TBH.Server.GmaPaths[wsid] = path

            local maxFiles = TBH.CVarMaxFiles:GetInt()
            if #files > maxFiles then
                return Finish("addon has " .. #files .. " files (limit: " .. maxFiles .. ", raise hotloader_max_files)")
            end

            local gmaTitle = TBH.GetGMATitle(path)
            if gmaTitle and #gmaTitle > 0 then
                title = gmaTitle
            end

            local okFinalize = pcall(FinalizeMount, wsid, title, files, entry.requester, false, entry.quiet)
            if not okFinalize then
                StatusTo(entry.requester, "Hotload of \"" .. title .. "\" crashed during initialization (see server console)", 2)
                return Finish("internal error: initialization crashed")
            end

            Finish(nil)
        end)

        if not okCB then
            Finish("internal error: " .. tostring(errCB))
        end
    end)

    if not okCall then
        Finish("download could not start (engine/module error?)")
    end
end

--------------------------------------------------------------------
-- Queueing + AlreadyKnown (allows re-hotloading unloaded addons)
--------------------------------------------------------------------

local function Enqueue(wsid, title, requester, ignoreCap, quiet)
    if not ignoreCap and #TBH.Server.Queue >= TBH.CVarMaxQueue:GetInt() then
        StatusTo(requester, "Hotload queue is full (" .. TBH.CVarMaxQueue:GetInt() .. ") - try again later", 3)
        return false
    end

    TBH.Server.Queue[#TBH.Server.Queue + 1] = {
        wsid = wsid,
        title = title,
        requester = requester,
        quiet = quiet or false,
    }

    return true
end

local function AlreadyKnown(wsid)
    local mounted = TBH.Server.Mounted[wsid]
    if mounted and not mounted.unloaded then
        return "already hotloaded (" .. (mounted.title or wsid) .. ")"
    end

    if TBH.Server.Current == wsid then
        return "already downloading right now"
    end

    for i = 1, #TBH.Server.Queue do
        if TBH.Server.Queue[i].wsid == wsid then
            return "already in the queue"
        end
    end

    return nil
end

--------------------------------------------------------------------
-- Singleplayer / Listen-Host Batch Pipeline
--------------------------------------------------------------------

local function SPBroadcastProgress()
    local batch = TBH.Server.Batch
    TBH.Net:Start("batchprog")
    net.WriteUInt(math.Clamp(batch.done or 0, 0, 255), 8)
    net.WriteUInt(math.Clamp(batch.total or 0, 0, 255), 8)
    net.WriteString(string_sub(batch.title or "collection", 1, 100))
    net.Broadcast()
end

local function SPBatchFinish()
    local batch = TBH.Server.Batch
    TBH.Server.SP = nil

    if batch and batch.total and batch.total > 0 then
        TBH.Server.Batch = { title = nil, total = 0, done = 0 }

        TBH.Net:Start("batchend")
        net.WriteUInt(math.Clamp(batch.total, 0, 255), 8)
        net.WriteString(string_sub(batch.title or "collection", 1, 100))
        net.Broadcast()

        TBH.Msg("Collection batch complete: " .. (batch.done or 0) .. "/" .. batch.total .. " addons (" .. tostring(batch.title or "?") .. ")")

        timer.Simple(10, function()
            TBH.DiagEnd("server batch complete")
        end)
    end
end

function TBH.Server.SPBatchNext()
    local sp = TBH.Server.SP
    if not sp or sp.current then return end

    sp.idx = sp.idx + 1
    local m = sp.members[sp.idx]
    if not m then return SPBatchFinish() end

    local host = FindHostPlayer()
    if not IsValid(host) then
        return SPBatchFinish()
    end

    local id = m.wsid
    sp.current = id
    sp.currentMember = m
    TBH.Server.HostPending[id] = { requester = m.requester or sp.requester, spBatch = m.batch == true or nil }

    if not m.batch then
        StatusTo(m.requester or sp.requester, "Downloading \"" .. tostring(m.title or id) .. "\" through your game (" .. sp.idx .. "/" .. #sp.members .. ")...", 0)
    end

    timer.Create("TBH.SPStep." .. id, 600, 1, function()
        if TBH.Server.SP and TBH.Server.SP.current == id then
            TBH.Server.HostPending[id] = nil
            TBH.Server.FailedUntil[id] = CurTime() + 60
            TBH.Server.SPBatchStepDone(id, false)
        end
    end)

    TBH.Net:Start("hostdl")
    net.WriteString(id)
    net.WriteString(m.title or "")
    net.Send(host)
end

function TBH.Server.SPBatchStepDone(id, ok)
    local sp = TBH.Server.SP
    if not sp or sp.current ~= id then return end

    timer.Remove("TBH.SPStep." .. id)
    sp.current = nil

    if not ok and sp.currentMember and sp.currentMember.batch then
        local batch = TBH.Server.Batch
        if batch then
            batch.done = (batch.done or 0) + 1
            SPBroadcastProgress()
        end
    end
    sp.currentMember = nil

    local settle = math.Clamp(TBH.CVarBatchDelay:GetInt(), 1, 30)
    timer.Simple(settle, TBH.Server.SPBatchNext)
end

function TBH.Server.HostChainAdd(requester, listTbl)
    local sp = TBH.Server.SP
    if sp then
        for i = 1, #listTbl do
            local dupe = false
            for j = (sp.idx or 0) + 1, #sp.members do
                if sp.members[j].wsid == listTbl[i].wsid then dupe = true break end
            end
            if sp.current == listTbl[i].wsid then dupe = true end
            if not dupe then sp.members[#sp.members + 1] = listTbl[i] end
        end
        return
    end

    TBH.Server.SP = { members = listTbl, idx = 0, requester = requester, current = nil }
    TBH.Server.SPBatchNext()
end

--------------------------------------------------------------------
-- Main Server Request
--------------------------------------------------------------------

function TBH.Server.Request(ply, input, includeReqs, titleHint)
    local allowed, reason = CanHotload(ply)
    if not allowed then
        StatusTo(ply, "Permission denied: " .. tostring(reason), 2)
        return
    end

    local wsid = TBH.ExtractWSID(input)
    if not wsid then
        StatusTo(ply, "That doesn't look like a workshop id or url", 2)
        return
    end

    if IsValid(ply) then
        local sid = ply:SteamID()
        local cooldownUntil = TBH.Server.PlayerCooldown[sid] or 0
        if CurTime() < cooldownUntil then
            StatusTo(ply, "Cooling down - wait " .. math.ceil(cooldownUntil - CurTime()) .. "s", 3)
            return
        end
        TBH.Server.PlayerCooldown[sid] = CurTime() + TBH.CVarCooldown:GetInt()
    end

    local known = AlreadyKnown(wsid)
    if known then
        StatusTo(ply, "Skipping " .. wsid .. ": " .. known, 3)
        return
    end

    -- Clear unloaded tombstone so re-hotloading starts clean
    if TBH.Server.Mounted[wsid] and TBH.Server.Mounted[wsid].unloaded then
        TBH.Server.Mounted[wsid] = nil
    end

    local failUntil = TBH.Server.FailedUntil[wsid] or 0
    if CurTime() < failUntil then
        StatusTo(ply, "That addon recently failed - retry in " .. math.ceil(failUntil - CurTime()) .. "s", 3)
        return
    end

    local title = (isstring(titleHint) and titleHint ~= "") and titleHint or nil

    if not TBH.ServerCanUGC and game.IsDedicated() then
        local wsFile = TBH.ModuleFileName("workshop", "gmsv")
        local why = TBH.WorkshopLoadError and (" (" .. tostring(TBH.WorkshopLoadError) .. ")") or ""
        StatusTo(ply, "Dedicated server needs " .. wsFile .. " loaded to download addons" .. why, 2)
        TBH.LogError("Hotload requested but " .. wsFile .. " is not active" .. why)
        return
    end

    local function LookupRequirements(id, cb)
        local pre = TBH.Server.ClientReqs[id]
        if pre ~= nil then
            TBH.Server.ClientReqs[id] = nil
            TBH.Diag("[server] using client-supplied " .. #pre .. " required item(s) for " .. id)
            return cb(pre)
        end
        TBH.GetRequiredAddons(id, cb)
    end

    local function HandleAddon(id, idTitle, reqs)
        if not TBH.ServerCanUGC then
            local host = FindHostPlayer()
            if not IsValid(host) then
                StatusTo(ply, "Host player not found yet - try again in a few seconds", 3)
                return
            end

            if TBH.Server.HostPending[id] then
                StatusTo(ply, "Already routing that one through the host player", 3)
                return
            end

            if reqs and TBH.CVarRequirements:GetBool() then
                StatusTo(ply, "Checking required addons for \"" .. (idTitle or id) .. "\"...", 0)
                local fired = false

                local function Proceed(reqIds)
                    if fired then return end
                    fired = true
                    timer.Remove("TBH.ReqTimeout." .. id)

                    local listTbl = {}
                    for i = 1, #reqIds do
                        local rid = reqIds[i]
                        if rid ~= id and not AlreadyKnown(rid) and not TBH.Server.HostPending[rid]
                            and CurTime() >= (TBH.Server.FailedUntil[rid] or 0) then
                            listTbl[#listTbl + 1] = { wsid = rid, title = "required addon " .. rid, requester = ply }
                        end
                    end

                    local function StartChain()
                        listTbl[#listTbl + 1] = { wsid = id, title = idTitle, requester = ply }
                        TBH.Server.HostChainAdd(ply, listTbl)
                    end

                    if #listTbl > 0 then
                        local ids = {}
                        for i = 1, #listTbl do ids[#ids + 1] = listTbl[i].wsid end

                        TBH.GetTitlesViaAPI(ids, function(titles)
                            local names = {}
                            for i = 1, #listTbl do
                                local t = titles[listTbl[i].wsid]
                                if isstring(t) and t ~= "" then listTbl[i].title = t end
                                names[#names + 1] = listTbl[i].title
                            end

                            StatusTo(ply, "Hotloading " .. #listTbl .. " required addon(s) first: " .. table.concat(names, ", "), 0)

                            if IsValid(ply) then
                                TBH.Net:Start("reqlist")
                                net.WriteString(id)
                                net.WriteString(string_sub(tostring(idTitle or ""), 1, 100))
                                net.WriteUInt(math.min(#listTbl, 32), 8)
                                for i = 1, math.min(#listTbl, 32) do
                                    net.WriteString(listTbl[i].wsid)
                                    net.WriteString(string_sub(tostring(listTbl[i].title or ""), 1, 100))
                                end
                                net.Send(ply)
                            end

                            StartChain()
                        end)
                    else
                        StartChain()
                    end
                end

                timer.Create("TBH.ReqTimeout." .. id, 20, 1, function() Proceed({}) end)
                LookupRequirements(id, Proceed)
                return
            end

            TBH.Server.HostChainAdd(ply, { { wsid = id, title = idTitle, requester = ply } })
            return
        end

        if reqs and TBH.CVarRequirements:GetBool() then
            StatusTo(ply, "Checking required addons for \"" .. (idTitle or id) .. "\"...", 0)
            local fired = false

            local function Proceed(reqIds)
                if fired then return end
                fired = true
                timer.Remove("TBH.ReqTimeout." .. id)

                local toLoad = {}
                for i = 1, #reqIds do
                    local rid = reqIds[i]
                    if not AlreadyKnown(rid) then
                        toLoad[#toLoad + 1] = rid
                    end
                end

                if #toLoad > 0 then
                    StatusTo(ply, "Hotloading " .. #toLoad .. " required addon(s) first", 0)
                    for i = 1, #toLoad do
                        Enqueue(toLoad[i], nil, ply)
                    end
                end

                Enqueue(id, idTitle, ply)
                ProcessQueue()
            end

            timer.Create("TBH.ReqTimeout." .. id, 20, 1, function() Proceed({}) end)
            LookupRequirements(id, Proceed)
            return
        end

        Enqueue(id, idTitle, ply)
        ProcessQueue()
    end

    TBH.DiagStart("hotload request received for " .. wsid .. " from " .. (IsValid(ply) and ply:Nick() or "console"))

    local function EnqueueCollectionMembers(colTitle, members)
        TBH.DiagState.CollectionConfirmed = true

        if not TBH.ServerCanUGC and game.IsDedicated() then
            local wsFile = TBH.ModuleFileName("workshop", "gmsv")
            TBH.Diag("[server] collection REFUSED: " .. wsFile .. " not active on dedicated server")
            StatusTo(ply, "Collection hotloading needs " .. wsFile .. " on dedicated servers.", 2)
            return
        end
        if not TBH.ServerCanUGC and not IsValid(FindHostPlayer()) then
            StatusTo(ply, "Host player not found yet - try again in a few seconds", 3)
            return
        end

        do
            local batch = TBH.Server.Batch
            if (batch and batch.total and batch.total > 0)
                or TBH.Server.Current ~= nil
                or TBH.Server.SP ~= nil
                or next(TBH.Server.HostPending) ~= nil
                or #TBH.Server.Queue > 0 then
                StatusTo(ply, "A hotload is already running - wait for it to finish before hotloading a collection", 3)
                return
            end
        end

        if IsValid(ply) then
            TBH.Net:Start("dropentry")
            net.WriteString(wsid)
            net.Send(ply)
        end

        local queued, skipped = 0, 0
        local spMode = not TBH.ServerCanUGC
        local spList = {}

        for i = 1, #members do
            local m = members[i]
            if AlreadyKnown(m.wsid) then
                skipped = skipped + 1
            else
                if spMode then
                    m.batch = true
                    m.requester = ply
                    spList[#spList + 1] = m
                else
                    Enqueue(m.wsid, m.title, ply, true, true)
                end
                queued = queued + 1
            end
        end

        if queued > 0 then
            TBH.Server.Batch = { title = colTitle, total = queued, done = 0 }

            TBH.Net:Start("batchprog")
            net.WriteUInt(0, 8)
            net.WriteUInt(math.Clamp(queued, 0, 255), 8)
            net.WriteString(string_sub(colTitle, 1, 100))
            net.Broadcast()

            ChatBroadcast("Hotloading collection \"" .. colTitle .. "\" - " .. queued .. " addons" ..
                (skipped > 0 and (" (" .. skipped .. " skipped)") or "") .. "...", 1)
            StatusTo(ply, "Collection \"" .. colTitle .. "\": hotloading " .. queued .. " addons" ..
                (skipped > 0 and (" (" .. skipped .. " skipped)") or "") .. "!", 1)
        else
            StatusTo(ply, "Collection \"" .. colTitle .. "\": nothing new to hotload" ..
                (skipped > 0 and (" (" .. skipped .. " skipped)") or ""), 3)
        end

        if spMode then
            if queued > 0 then
                TBH.Server.SP = { members = spList, idx = 0, requester = ply, current = nil }
                TBH.Server.SPBatchNext()
            end
        else
            ProcessQueue()
        end
    end

    local function VerifyWithAPI(reason)
        TBH.Diag("[server] " .. reason .. " - checking Steam Web API...")

        TBH.ServerAPI.GetCollectionChildren(wsid, function(children)
            if istable(children) and #children > 0 then
                TBH.ServerAPI.EnumerateCollectionMembers(wsid, function(members)
                    if not istable(members) or #members == 0 then
                        StatusTo(ply, "Could not enumerate collection '" .. (title or wsid) .. "' via Steam API. Aborting to avoid a crash.", 2)
                        TBH.DiagAutoCleanup(30)
                        return
                    end
                    EnqueueCollectionMembers(title or wsid, members)
                end)
                return
            end

            TBH.ServerAPI.GetFileType(wsid, function(file_type, apiTitle, details)
                if file_type == 2 then
                    TBH.ServerAPI.EnumerateCollectionMembers(wsid, function(members)
                        if not istable(members) or #members == 0 then
                            StatusTo(ply, "Could not enumerate collection '" .. (apiTitle or title or wsid) .. "' via Steam API.", 2)
                            TBH.DiagAutoCleanup(30)
                            return
                        end
                        EnqueueCollectionMembers(apiTitle or title or wsid, members)
                    end)
                    return
                end

                if file_type == 0 or (istable(details) and isstring(details.hcontent_file) and details.hcontent_file ~= "") then
                    TBH.DiagAutoCleanup(90)
                    return HandleAddon(wsid, isstring(apiTitle) and apiTitle or title, includeReqs)
                end

                TBH.Diag("[server] REFUSED ambiguous wsid " .. wsid)
                StatusTo(ply, "Cannot verify whether '" .. (title or wsid) .. "' is a collection or single addon via Steam Web API. Aborting to prevent a native crash.", 2)
                TBH.DiagAutoCleanup(30)
            end)
        end)
    end

    http.Fetch(TBH.WorkshopURL(wsid), function(body, _, _, code)
        local function PageHasCollectionMarkers(b)
            if not isstring(b) or b == "" then return false end
            if string_find(b, "collectionChildren", 1, true) then return true end
            if string_find(b, 'class="collectionBrowse"', 1, true) then return true end
            if string_find(b, 'class="collectionItems"', 1, true) then return true end
            if string_find(b, 'id="collectionItems"', 1, true) then return true end
            if string_find(b, 'class="collectionItem"', 1, true) then return true end
            if string_find(b, "workshopBrowseItems", 1, true) and string_find(b, "filedetails/?id=", 1, true) then return true end
            return false
        end

        if not isstring(body) or body == "" or (code and (code < 200 or code > 299)) then
            return VerifyWithAPI((not isstring(body) or body == "") and "empty workshop page" or ("HTTP " .. tostring(code)))
        end

        if not PageHasCollectionMarkers(body) then
            return VerifyWithAPI("no collection markers on page")
        end

        local colTitle = string_match(body, '<div class="workshopItemTitle">([^<]-)</div>') or title or wsid
        local members, seen = {}, {}
        local cap = math.Clamp(TBH.CVarMaxCollection:GetInt(), 1, 100)

        for id, name in string_gmatch(body, '<div class="collectionItem.-filedetails/%?id=(%d+).-workshopItemTitle[^>]*>([^<]*)<') do
            if not seen[id] and id ~= wsid then
                seen[id] = true
                members[#members + 1] = { wsid = id, title = string_gsub(name, "^%s+", "") }
                if #members >= cap then break end
            end
        end

        if #members == 0 then
            for id, name in string_gmatch(body, 'filedetails/%?id=(%d+).-workshopItemTitle[^>]*>([^<]*)<') do
                if not seen[id] and id ~= wsid then
                    seen[id] = true
                    members[#members + 1] = { wsid = id, title = string_gsub(name, "^%s+", "") }
                    if #members >= cap then break end
                end
            end
        end

        if #members > 0 then
            return EnqueueCollectionMembers(colTitle, members)
        end

        return VerifyWithAPI("collection markers present but 0 members parsed")
    end, function(err)
        VerifyWithAPI("workshop page fetch failed: " .. tostring(err))
    end)
end

--------------------------------------------------------------------
-- Net receivers
--------------------------------------------------------------------

TBH.Net:Receive("req", function(len, ply)
    local wsid = net.ReadString()
    local includeReqs = net.ReadBool()
    local titleHint = net.ReadString()

    local hasList = net.ReadBool()
    if hasList then
        local ids = {}
        local n = math.min(net.ReadUInt(8), 32)
        for i = 1, n do
            local id = net.ReadString()
            if string_match(id, "^%d+$") and #id <= 20 and id ~= wsid then
                ids[#ids + 1] = id
            end
        end
        TBH.Server.ClientReqs[wsid] = ids
    else
        TBH.Server.ClientReqs[wsid] = nil
    end

    TBH.Server.Request(ply, wsid, includeReqs, titleHint)
end)

TBH.Net:Receive("forcereload", function(len, ply)
    local wsid = net.ReadString()
    local titleHint = net.ReadString()

    local allowed, reason = CanHotload(ply)
    if not allowed then
        StatusTo(ply, "Permission denied: " .. tostring(reason), 2)
        return
    end

    if not TBH.IsValidWSID(wsid) then return end

    if TBH.Server.Current == wsid then
        StatusTo(ply, "That addon is being downloaded right now - wait for it to finish", 3)
        return
    end

    if TBH.Server.HostPending[wsid] then
        TBH.Server.HostPending[wsid] = nil
        timer.Remove("TBH.HostWait." .. wsid)
        if TBH.Server.SP and TBH.Server.SP.current == wsid then
            TBH.Server.SPBatchStepDone(wsid, false)
        end
    end

    local entry = TBH.Server.Mounted[wsid]
    if istable(entry) and istable(entry.bundle) and isfunction(entry.bundle.Unload) then
        pcall(entry.bundle.Unload, entry.bundle, false)
    end
    TBH.Server.Mounted[wsid] = nil
    TBH.Server.FailedUntil[wsid] = nil

    if IsValid(ply) then
        TBH.Server.PlayerCooldown[ply:SteamID()] = nil
    end

    TBH.Net:Start("forcereload")
    net.WriteString(wsid)
    net.Broadcast()

    StatusTo(ply, "Force reloading " .. ((titleHint ~= "" and titleHint) or wsid) .. "...", 0)
    TBH.Msg("Force reload of " .. wsid .. " requested")

    timer.Simple(0.5, function()
        TBH.Server.Request(ply, wsid, false, titleHint)
    end)
end)

TBH.Net:Receive("pinsreq", function(len, ply)
    local allowed, reason = CanHotload(ply)
    if not allowed then
        StatusTo(ply, "Permission denied: " .. tostring(reason), 2)
        return
    end

    if IsValid(ply) then
        local sid = ply:SteamID()
        local cooldownUntil = TBH.Server.PlayerCooldown[sid] or 0
        if CurTime() < cooldownUntil then
            StatusTo(ply, "Cooling down - wait " .. math.ceil(cooldownUntil - CurTime()) .. "s", 3)
            return
        end
        TBH.Server.PlayerCooldown[sid] = CurTime() + TBH.CVarCooldown:GetInt()
    end

    local count = math.Clamp(net.ReadUInt(8), 0, 25)
    local queued, skipped = 0, 0

    for i = 1, count do
        local wsid = TBH.ExtractWSID(net.ReadString() or "")
        local titleHint = net.ReadString()

        if not wsid or AlreadyKnown(wsid) then
            skipped = skipped + 1
        else
            if TBH.Server.Mounted[wsid] and TBH.Server.Mounted[wsid].unloaded then
                TBH.Server.Mounted[wsid] = nil
            end

            local okEnqueue = pcall(function()
                if TBH.ServerCanUGC then
                    Enqueue(wsid, titleHint ~= "" and titleHint or nil, ply, true, false)
                else
                    TBH.Server.HostChainAdd(ply, { { wsid = wsid, title = (titleHint ~= "" and titleHint or nil), requester = ply } })
                end
            end)

            if okEnqueue then queued = queued + 1 else skipped = skipped + 1 end
        end
    end

    if TBH.ServerCanUGC and queued > 0 then
        ProcessQueue()
    end

    TBH.Msg("Pin/Batch request from " .. (IsValid(ply) and ply:Nick() or "console") .. ": queued " .. queued .. ", skipped " .. skipped)
    StatusTo(ply, "Batch: queued " .. queued .. " addon(s)" .. (skipped > 0 and (", skipped " .. skipped) or ""), 0)
end)

TBH.Net:Receive("result", function(len, ply)
    local wsid = net.ReadString()
    local ok = net.ReadBool()
    local _ = net.ReadUInt(16)
    local errSummary = net.ReadString()

    FeedAck(ply, wsid)
    TBH.Server.DeliveryOnResult(ply, wsid, ok, errSummary)

    if IsValid(ply) and TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.OnClientBundleReady then
        pcall(TBH.Compat.ULib.OnClientBundleReady, ply, wsid)
    end

    local track = TBH.Server.Sync[wsid]
    if not track then return end

    if ok then
        track.ok = track.ok + 1
    else
        track.failed = track.failed + 1
        track.failedNames[#track.failedNames + 1] = (IsValid(ply) and ply:Nick() or "?") .. ": " .. errSummary
    end
end)

TBH.Net:Receive("resync", function(len, ply)
    if not IsValid(ply) then return end
    TBH.Server.SendSyncList(ply)
end)

--------------------------------------------------------------------
-- Listen-server host fallback receivers
--------------------------------------------------------------------

TBH.Net:Receive("hostchunk", function(len, ply)
    if not IsValid(ply) or not ply:IsListenServerHost() then return end

    local wsid = net.ReadString()
    local total = net.ReadUInt(8)
    local idx = net.ReadUInt(8)
    local dlen = net.ReadUInt(16)
    local data = net.ReadData(dlen)

    if total < 1 or total > 255 or idx < 1 or idx > total then return end

    local entry = TBH.Server.HostBundles[wsid]
    if not entry then
        entry = { total = total, chunks = {}, got = 0, title = "" }
        TBH.Server.HostBundles[wsid] = entry

        timer.Create("TBH.HostBundle." .. wsid, 60, 1, function()
            TBH.Server.HostBundles[wsid] = nil
        end)
    end

    if not entry.chunks[idx] then
        entry.chunks[idx] = data
        entry.got = entry.got + 1
    end
end)

TBH.Net:Receive("hostdone", function(len, ply)
    if not IsValid(ply) or not ply:IsListenServerHost() then return end

    local wsid = net.ReadString()
    local title = net.ReadString()
    local entry = TBH.Server.HostBundles[wsid]
    local pending = TBH.Server.HostPending[wsid]

    timer.Remove("TBH.HostBundle." .. wsid)
    timer.Remove("TBH.HostWait." .. wsid)
    TBH.Server.HostBundles[wsid] = nil
    TBH.Server.HostPending[wsid] = nil

    if not entry or entry.got < entry.total then
        TBH.Server.FailedUntil[wsid] = CurTime() + 60
        if pending then StatusTo(pending.requester, "Host transfer for " .. wsid .. " was incomplete", 2) end
        TBH.Server.SPBatchStepDone(wsid, false)
        return
    end

    local buffer = {}
    for i = 1, entry.total do buffer[#buffer + 1] = entry.chunks[i] end

    local json = util.Decompress(table.concat(buffer))
    local files = json and util.JSONToTable(json)

    if not istable(files) then
        TBH.Server.FailedUntil[wsid] = CurTime() + 60
        if pending then StatusTo(pending.requester, "Host transfer for " .. wsid .. " was corrupt", 2) end
        TBH.Server.SPBatchStepDone(wsid, false)
        return
    end

    local maxFiles = TBH.CVarMaxFiles:GetInt()
    if #files > maxFiles then
        TBH.Server.FailedUntil[wsid] = CurTime() + 60
        if pending then StatusTo(pending.requester, "Addon has " .. #files .. " files (limit: " .. maxFiles .. ")", 2) end
        TBH.Server.SPBatchStepDone(wsid, false)
        return
    end

    if not isstring(title) or title == "" then title = wsid end
    local requester = pending and pending.requester or nil

    local okFinalize, errFinalize = pcall(FinalizeMount, wsid, title, files, requester, true, pending and pending.spBatch or nil)
    if not okFinalize then
        TBH.LogError("FinalizeMount crashed: " .. tostring(errFinalize))
        if requester then StatusTo(requester, "Hotload of \"" .. title .. "\" crashed during initialization", 2) end
        TBH.Server.SPBatchStepDone(wsid, false)
    end
end)

TBH.Net:Receive("hostfail", function(len, ply)
    if not IsValid(ply) or not ply:IsListenServerHost() then return end

    local wsid = net.ReadString()
    local pending = TBH.Server.HostPending[wsid]

    timer.Remove("TBH.HostWait." .. wsid)
    TBH.Server.HostPending[wsid] = nil
    TBH.Server.FailedUntil[wsid] = CurTime() + 60

    if pending then
        StatusTo(pending.requester, "Host download of " .. wsid .. " failed (hidden or removed from Workshop)", 2)
    end

    TBH.Server.SPBatchStepDone(wsid, false)
end)

TBH.Net:Receive("hostclientdone", function(len, ply)
    if not IsValid(ply) or not ply:IsListenServerHost() then return end
    local wsid = net.ReadString()
    if TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.OnClientBundleReady then
        pcall(TBH.Compat.ULib.OnClientBundleReady, ply, wsid)
    end
    TBH.Server.SPBatchStepDone(wsid, true)
end)

--------------------------------------------------------------------
-- Late-join sync
--------------------------------------------------------------------

function TBH.Server.SendSyncList(ply)
    if not IsValid(ply) then return end

    local entries = {}
    for wsid, data in pairs(TBH.Server.Mounted) do
        if not data.unloaded then
            entries[#entries + 1] = { wsid = wsid, title = data.title or wsid, maps = data.maps }
        end
    end

    if #entries > 400 then
        for i = #entries, 401, -1 do entries[i] = nil end
    end

    TBH.Server.LastSync = TBH.Server.LastSync or setmetatable({}, { __mode = "k" })
    TBH.Server.LastSync[ply] = CurTime()

    TBH.Net:Start("sync")
    net.WriteUInt(#entries, 16)
    for i = 1, #entries do
        net.WriteString(entries[i].wsid)
        net.WriteString(entries[i].title)
        WriteMaps(entries[i].maps)
    end
    net.Send(ply)
end

TBH.Server.LastSync = TBH.Server.LastSync or setmetatable({}, { __mode = "k" })

hook.Add("PlayerInitialSpawn", "TBH.LateSync", function(ply)
    if not TBH.CVarLateSync:GetBool() then return end
    timer.Simple(4, function()
        if not IsValid(ply) then return end
        if (TBH.Server.LastSync[ply] or -100) > CurTime() - 10 then return end
        TBH.Server.SendSyncList(ply)
    end)
end)

concommand.Add("hotloader_syncstatus", function(ply)
    if IsValid(ply) and not ply:IsAdmin() then return end
    for wsid, track in pairs(TBH.Server.Sync) do
        if track.failed > 0 then
            TBH.Msg(wsid .. ": " .. track.ok .. " ok, " .. track.failed .. " failed")
            for i = 1, #track.failedNames do
                TBH.Msg("    " .. track.failedNames[i], TBH.Colors.textdim)
            end
        end
    end
end)

--------------------------------------------------------------------
-- Map & Gamemode switching
--------------------------------------------------------------------

local mapChangeArmed = false

local function LoadMap(ply, mapname)
    if mapChangeArmed then
        StatusTo(ply, "A map change is already in progress...", 3)
        return
    end

    if not isstring(mapname) or mapname == "" then
        StatusTo(ply, "No map name given", 2)
        return
    end

    mapname = string.match(mapname, "^([%w_%-%.]+)$")
    if not mapname then
        StatusTo(ply, "That is not a valid map name", 2)
        return
    end

    if not file.Exists("maps/" .. mapname .. ".bsp", "GAME") then
        StatusTo(ply, "Map \"" .. mapname .. "\" does not exist on the server (hotload the map addon first!)", 2)
        return
    end

    mapChangeArmed = true

    ChatBroadcast("Changing level to \"" .. mapname .. "\" in 5 seconds - everyone has the map!", 1)
    ChatBroadcast("If stuck on \"Establishing connection\", the map is DOWNLOADING - please wait.", 3, 10)
    TBH.Msg("Changing level to " .. mapname .. " (requested by " .. (IsValid(ply) and ply:Nick() or "console") .. ")")

    timer.Simple(5, function()
        pcall(file.Write, "hotloader_keep_mounts.txt", tostring(os.time()))
        game.ConsoleCommand("changelevel " .. mapname .. "\n")
        timer.Simple(30, function() mapChangeArmed = false end)
    end)
end

TBH.Net:Receive("loadmap", function(len, ply)
    if not IsValid(ply) then return end
    LoadMap(ply, net.ReadString())
end)

local function FindGamemodeFolder(gm)
    local _, dirs = file.Find("gamemodes/*", "GAME")
    for _, d in ipairs(dirs or {}) do
        if TBH.MatchGamemode(d) == gm and file.Exists("gamemodes/" .. d .. "/" .. d .. ".txt", "GAME") then
            return d
        end
    end
    return nil
end

local function PickMapFor(gm)
    local cur = game.GetMap()
    local prefix = gm.mapPrefix
    if not prefix or prefix == "" or string.sub(cur, 1, #prefix) == prefix then return cur end
    local maps = file.Find("maps/" .. prefix .. "*.bsp", "GAME")
    if maps and maps[1] then return string.StripExtension(maps[1]) end
    return nil
end

local function SwitchGamemode(ply, what)
    what = string.lower(string.Trim(tostring(what or "")))
    if what == "" then
        StatusTo(ply, "Usage: hotloader_gamemode <ttt | darkrp | prophunt | fazbear>", 3)
        return
    end

    local gm = TBH.GamemodeByKey[what] or TBH.MatchGamemode(what)
    if not gm then
        StatusTo(ply, "Unknown game mode \"" .. what .. "\" - supported: ttt, darkrp, prophunt, fazbear", 2)
        return
    end

    local folder = FindGamemodeFolder(gm)
    if not folder then
        StatusTo(ply, gm.name .. " is not installed on the server - hotload its addon first", 2)
        return
    end

    if string.lower(engine.ActiveGamemode()) == string.lower(folder) then
        StatusTo(ply, gm.name .. " is already the active game mode", 3)
        return
    end

    if mapChangeArmed then
        StatusTo(ply, "A map change is already in progress...", 3)
        return
    end

    local mapname = PickMapFor(gm)
    if not mapname then
        StatusTo(ply, gm.name .. " needs a map starting with \"" .. gm.mapPrefix .. "\"", 2)
        return
    end

    mapChangeArmed = true
    ChatBroadcast("Switching game mode to " .. gm.name .. " - the map restarts in 5 seconds!", 1)
    TBH.Msg("Switching game mode to " .. folder .. " on " .. mapname)

    timer.Simple(5, function()
        pcall(file.Write, "hotloader_keep_mounts.txt", tostring(os.time()))
        RunConsoleCommand("gamemode", folder)
        game.ConsoleCommand("changelevel " .. mapname .. "\n")
        timer.Simple(30, function() mapChangeArmed = false end)
    end)
end

TBH.Net:Receive("gmswitch", function(len, ply)
    if not IsValid(ply) then return end
    SwitchGamemode(ply, net.ReadString())
end)

concommand.Add("hotloader_gamemode", function(ply, _, args)
    SwitchGamemode(ply, args and args[1])
end, nil, "Switch to a game mode: hotloader_gamemode <ttt|darkrp|prophunt|fazbear>")

concommand.Add("hotloader_loadmap", function(ply, _, args)
    LoadMap(ply, args and args[1] or "")
end)

--------------------------------------------------------------------
-- Soft Unload & Full Unload
--------------------------------------------------------------------

local function UnloadAddon(wsid, ply, removeEntities)
    local entry = TBH.Server.Mounted[wsid]
    if not entry then
        StatusTo(ply, "Nothing hotloaded under id " .. tostring(wsid), 2)
        return
    end

    if entry.unloaded then
        StatusTo(ply, "\"" .. (entry.title or wsid) .. "\" is already unloaded", 3)
        return
    end

    local bundle = entry.bundle
    if istable(bundle) and isfunction(bundle.Unload) then
        local ok, err = pcall(bundle.Unload, bundle, removeEntities)
        if not ok then TBH.LogError("Unload crashed for " .. wsid .. ": " .. tostring(err)) end
    end

    entry.unloaded = true

    TBH.Net:Start("unload")
    net.WriteString(wsid)
    net.WriteBool(removeEntities or false)
    net.Broadcast()

    ChatBroadcast("Unloaded \"" .. (entry.title or wsid) .. "\" (Lua removed; files stay mounted)", 3)
    StatusTo(ply, "Unloaded \"" .. (entry.title or wsid) .. "\" - hooks/timers/entities gone", 1)
    TBH.Msg("Soft-unloaded " .. wsid .. " (" .. (entry.title or "?") .. ")")
end

concommand.Add("hotloader_unload", function(ply, _, args)
    local wsid = TBH.ExtractWSID(args and args[1] or "")
    if not wsid then
        StatusTo(ply, "Usage: hotloader_unload <id or url> [1 = remove entities]", 3)
        return
    end
    UnloadAddon(wsid, ply, tobool(args[2]))
end)

TBH.Net:Receive("unloadreq", function(_, ply)
    if not IsValid(ply) then return end
    UnloadAddon(net.ReadString(), ply, net.ReadBool())
end)

local function TryUnmountServerGMA(wsid, sampleFile)
    local removed, detail = false, "not-mounted"
    local gmaPath = TBH.Server.GmaPaths and TBH.Server.GmaPaths[wsid]

    for _ = 1, 6 do
        local ok, dispatched, msg = pcall(gmaunmount.Unmount, wsid)
        detail = tostring(ok and msg or dispatched)

        if (not ok or not dispatched) and isstring(gmaPath) and gmaPath ~= "" then
            ok, dispatched, msg = pcall(gmaunmount.Unmount, gmaPath)
            detail = tostring(ok and msg or dispatched)
        end

        if sampleFile and not file.Exists(sampleFile, "GAME") then
            removed = true
            detail = "files unmounted"
            break
        end

        if ok and dispatched and not sampleFile then
            removed = true
            detail = "unmount dispatched"
            break
        end

        if ok and not dispatched and isstring(msg) and (string_find(msg, "not in the engine", 1, true) or string_find(msg, "engine not ready", 1, true)) then
            break
        end
        if ok and dispatched and msg == "not-mounted" then
            break
        end
    end

    return removed, detail
end

local function FullUnloadAddon(wsid, ply, removeEntities)
    local entry = TBH.Server.Mounted[wsid]
    if not entry then
        StatusTo(ply, "Nothing hotloaded under id " .. tostring(wsid), 2)
        return
    end

    local sampleFile = nil
    if istable(entry.bundle) and istable(entry.bundle.FlatFiles) then
        for i = 1, math.min(#entry.bundle.FlatFiles, 50) do
            local f = entry.bundle.FlatFiles[i]
            if isstring(f) and file.Exists(f, "GAME") then
                sampleFile = f
                break
            end
        end
    end

    if not entry.unloaded then
        local bundle = entry.bundle
        if istable(bundle) and isfunction(bundle.Unload) then
            local ok, err = pcall(bundle.Unload, bundle, removeEntities)
            if not ok then TBH.LogError("Full-unload crashed for " .. wsid .. ": " .. tostring(err)) end
        end
        entry.unloaded = true
    end

    if not TBH.ServerCanUnmount then
        TBH.ServerCanUnmount, TBH.ServerUnmountError = TBH.DetectGmaUnmountModule()
    end

    local moduleOk, serverRemoved, serverDetail = false, false, "no-module"
    if TBH.ServerCanUnmount then
        moduleOk = true
        serverRemoved, serverDetail = TryUnmountServerGMA(wsid, sampleFile)
    end

    local title = entry.title or wsid
    if serverRemoved then
        TBH.Server.Mounted[wsid] = nil
        TBH.Server.GmaPaths[wsid] = nil
    end

    TBH.Net:Start("fullunload")
    net.WriteString(wsid)
    net.WriteBool(removeEntities or false)
    net.Broadcast()

    if serverRemoved then
        ChatBroadcast("FULL-unloaded \"" .. title .. "\" - Lua AND files unmounted", 1)
        StatusTo(ply, "Fully unloaded \"" .. title .. "\" - hooks, entities AND mounted files are gone", 1)
    elseif not moduleOk then
        ChatBroadcast("Unloaded \"" .. title .. "\" (Lua removed; files stay mounted - install gmaunmount DLL for FULL Unload)", 3)
        StatusTo(ply, "Soft-unloaded \"" .. title .. "\" - unmount module not installed: " .. tostring(TBH.ServerUnmountError), 3)
    else
        ChatBroadcast("Unloaded \"" .. title .. "\" (Lua removed; file unmount: " .. serverDetail .. ")", 3)
        StatusTo(ply, "Soft-unloaded \"" .. title .. "\" - unmount result: " .. serverDetail, 2)
    end
end

concommand.Add("hotloader_fullunload", function(ply, _, args)
    local wsid = TBH.ExtractWSID(args and args[1] or "")
    if not wsid then
        StatusTo(ply, "Usage: hotloader_fullunload <id or url> [1 = remove entities]", 3)
        return
    end
    FullUnloadAddon(wsid, ply, tobool(args[2]))
end)

TBH.Net:Receive("fullunloadreq", function(_, ply)
    if not IsValid(ply) then return end
    FullUnloadAddon(net.ReadString(), ply, net.ReadBool())
end)

--------------------------------------------------------------------
-- Session safeguard & shared server console commands
--------------------------------------------------------------------

local function WipeSession()
    TBH.Server.Mounted = {}
    TBH.Server.Queue = {}
    TBH.Server.Sync = {}
    for wsid in pairs(TBH.Server.Delivery or {}) do timer.Remove("TBH.Delivery." .. wsid) end
    TBH.Server.Delivery = {}
    TBH.Server.FailedUntil = {}
    TBH.Server.PlayerCooldown = {}
    TBH.Server.HostBundles = {}
    TBH.Server.HostPending = {}
    TBH.Server.Current = nil
end

TBH.Server.WipeSession = WipeSession

hook.Add("PlayerDisconnected", "TBH.CleanupOnEmpty", function()
    if not TBH.CVarCleanupEmpty:GetBool() then return end
    timer.Simple(2, function()
        if #player.GetAll() == 0 then
            WipeSession()
            TBH.Msg("Server is empty - hotload session wiped.")
        end
    end)
end)

hook.Add("ShutDown", "TBH.Cleanup", WipeSession)

concommand.Add("hotloader_wipe", function(ply)
    if IsValid(ply) and not ply:IsAdmin() then return end
    WipeSession()
    TBH.Msg("Hotload session wiped by " .. (IsValid(ply) and ply:Nick() or "console"))
end)

concommand.Add("hotloader_hotload", function(ply, _, args)
    local input = args and args[1]
    if not input or input == "" then
        TBH.Msg("Usage: hotloader_hotload <workshop id or url>")
        return
    end
    TBH.Server.Request(ply, input, true, "")
end)

concommand.Add("hotloader_list", function(ply)
    if IsValid(ply) and not ply:IsAdmin() then return end
    local count = 0
    MsgC(TBH.Colors.tag, "\n[Hotloader] server hotload registry:\n")
    for wsid, data in pairs(TBH.Server.Mounted) do
        count = count + 1
        MsgC(TBH.Colors.textdim, "  ", TBH.Colors.text, wsid, TBH.Colors.textdim,
            " - " .. (data.title or "?") .. " (" .. data.files .. " files, " ..
            tostring(data.errors) .. " errors" .. (data.unloaded and ", UNLOADED" or "") .. ")\n")
    end
    if count == 0 then MsgC(TBH.Colors.textdim, "  nothing yet\n") end
    MsgC(TBH.Colors.tag, "\n")
end)

concommand.Add("hotloader_resync", function(ply)
    if IsValid(ply) then return end
    for _, p in ipairs(player.GetAll()) do
        TBH.Server.SendSyncList(p)
    end
    TBH.Msg("Re-synced every player.")
end)

TBH.Net:Receive("hello", function(_, ply)
    if not IsValid(ply) then return end

    TBH.Net:Start("info")
    net.WriteUInt(0, 8)
    net.WriteBool(TBH.CVarRequirements:GetBool())
    net.WriteBool(TBH.ServerCanUGC or false)
    net.WriteUInt(math.Clamp(table.Count(TBH.Server.Mounted), 0, 65535), 16)
    net.WriteString(TBH.Version)
    net.WriteUInt(math.Clamp(TBH.CVarBatchDelay:GetInt(), 0, 255), 8)
    TBH.EnsureServerUnmountProbe()
    net.WriteBool(TBH.ServerCanUnmount or false)
    net.Send(ply)

    if TBH.CVarLateSync:GetBool() then
        timer.Simple(0.5, function()
            if IsValid(ply) then TBH.Server.SendSyncList(ply) end
        end)
    end
end)

function TBH.ServerStartup()
    timer.Simple(3, function()
        MsgC(TBH.Colors.tag, "\n  ============================================================\n")
        MsgC(TBH.Colors.tag, "   HOTLOADER v" .. TBH.Version .. " (SERVER)\n")
        MsgC(TBH.Colors.tag, "  ============================================================\n")

        if TBH.ServerCanUGC then
            MsgC(TBH.Colors.ok, "   gmsv_workshop module: LOADED - server-side downloads enabled\n")
        elseif game.IsDedicated() then
            local wsFile = TBH.ModuleFileName("workshop", "gmsv")
            if TBH.WorkshopInstalled then
                MsgC(TBH.Colors.error, "   " .. wsFile .. ": FOUND but FAILED TO LOAD (" .. tostring(TBH.WorkshopLoadError or "unknown") .. ")\n")
            else
                MsgC(TBH.Colors.error, "   " .. wsFile .. ": MISSING (dedicated server requires it in garrysmod/lua/bin)\n")
            end
        elseif game.SinglePlayer() then
            MsgC(TBH.Colors.ok, "   Singleplayer mode: listen-host route active (gmsv_workshop not needed)\n")
        else
            local wsNote = TBH.WorkshopInstalled and "detected on disk; used on dedicated servers only" or "only needed on dedicated servers"
            MsgC(TBH.Colors.ok, "   Listen server: listen-host route active (gmsv_workshop " .. wsNote .. ")\n")
        end

        local gmInfo = TBH.GetGamemodeInfo()
        if gmInfo.pureSandbox then
            MsgC(TBH.Colors.ok, "   Game mode: sandbox\n")
        else
            MsgC(TBH.Colors.warn, "   Game mode: " .. gmInfo.name .. " (" .. gmInfo.folder .. ")\n")
        end

        MsgC(TBH.Colors.text, "   Commands: hotloader_hotload | hotloader_stats | hotloader_workshop_status | hotloader_unmountdiag\n")
        MsgC(TBH.Colors.tag, "  ============================================================\n\n")
    end)
end
