-- Multiplexed net layer and debounced client spawnmenu refresh.

TBH.Net = TBH.Net or { Receivers = {} }

if SERVER then
    util.AddNetworkString(TBH.NetString)
end

net.Receive(TBH.NetString, function(len, ply)
    local name = net.ReadString()
    TBH.Verbose("net.Receive '" .. tostring(name) .. "' from " .. tostring(IsValid(ply) and ply or "console") .. " (" .. tostring(len) .. " bits)")

    local receiver = TBH.Net.Receivers[name]
    if receiver then
        local ok, err = pcall(receiver, len, ply)
        if not ok then
            ErrorNoHalt("[Hotloader] net receiver '" .. tostring(name) .. "' failed: " .. tostring(err) .. "\n")
            TBH.Verbose("net.Receive '" .. tostring(name) .. "' HANDLER FAILED: " .. tostring(err))
        end
    else
        TBH.Verbose("net.Receive UNKNOWN receiver '" .. tostring(name) .. "' - ignored")
    end
end)

function TBH.Net:Receive(name, callback)
    self.Receivers[name] = callback
end

function TBH.Net:Start(name)
    net.Start(TBH.NetString)
    net.WriteString(name)
end

if CLIENT then
    function TBH.QueueSpawnMenuRefresh(delay)
        delay = math.Clamp(isnumber(delay) and delay or 3, 1, 15)

        timer.Create("TBH.SpawnMenuRefresh", delay, 1, function()
            if TBH.Client and (TBH.Client.Busy or #TBH.Client.Queue > 0) then
                TBH.QueueSpawnMenuRefresh(2)
                return
            end

            if TBH.Client and TBH.Client.HostLoading ~= nil then
                TBH.QueueSpawnMenuRefresh(2)
                return
            end

            if TBH.Client and TBH.Client.Batch and TBH.Client.Batch.active then
                TBH.QueueSpawnMenuRefresh(2)
                return
            end

            local gmInfo = TBH.GetGamemodeInfo()
            if not gmInfo.sandboxBased and not IsValid(g_SpawnMenu) then
                TBH.Diag("spawnmenu_reload SKIPPED - " .. gmInfo.name .. " has no Q menu (use hotloader_menu)")
                return
            end

            TBH.Diag("spawnmenu_reload EXECUTING")
            TBH.RepairTabsAfterReload = true
            RunConsoleCommand("spawnmenu_reload")
        end)
    end
end
