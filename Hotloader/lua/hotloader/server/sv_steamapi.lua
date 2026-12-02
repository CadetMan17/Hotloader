-- Server-side Steam Workshop page scraping & Steam Web API helpers.

if not SERVER then return end

local string_find   = string.find
local string_match  = string.match
local string_sub    = string.sub
local string_gmatch = string.gmatch

local API_FILE_DETAILS       = "https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/"
local API_COLLECTION_DETAILS = "https://api.steampowered.com/ISteamRemoteStorage/GetCollectionDetails/v1/"

TBH.ServerAPI = TBH.ServerAPI or {}

local function SteamAPIRequest(endpoint, params, callback)
    TBH.Diag("[server] Steam Web API POST -> " .. endpoint)

    local watchName = "TBH.APIWatchdog." .. tostring(SysTime()) .. "." .. math.random(1, 1000000)

    local fired = false
    local function Dispatch(result)
        if fired then return end
        fired = true
        if timer.Exists(watchName) then timer.Remove(watchName) end
        callback(result)
    end

    timer.Create(watchName, 18, 1, function()
        if not fired then
            TBH.Diag("[server] Steam API WATCHDOG: no response within 18s - dispatching nil")
            Dispatch(nil)
        end
    end)

    local req = {
        method = "POST",
        url = endpoint,
        parameters = params,
        timeout = 15,
        headers = {
            ["Accept"] = "application/json",
        },
        success = function(code, body)
            if not isstring(body) then body = tostring(body or "") end

            TBH.Diag("[server] Steam API HTTP " .. tostring(code) .. " (body " .. #body .. " bytes)")
            if code ~= 200 or body == "" then
                return Dispatch(nil)
            end

            local okJson, tbl = pcall(util.JSONToTable, body)
            if not okJson or not istable(tbl) then
                TBH.Diag("[server] Steam API JSON parse FAILED: " .. tostring(tbl))
                return Dispatch(nil)
            end

            Dispatch(tbl)
        end,
        failed = function(reason)
            TBH.Diag("[server] Steam API request FAILED: " .. tostring(reason))
            Dispatch(nil)
        end,
    }

    local started
    local ok, err = pcall(function() started = HTTP(req) end)

    if not ok then
        TBH.Diag("[server] HTTP() threw: " .. tostring(err))
        Dispatch(nil)
    elseif started == false then
        TBH.Diag("[server] HTTP() refused to start request (returned false)")
        Dispatch(nil)
    end
end

function TBH.GetTitlesViaAPI(ids, callback)
    if not istable(ids) or #ids == 0 then return callback({}) end

    local params = { itemcount = tostring(#ids) }
    for i = 1, #ids do
        params["publishedfileids[" .. (i - 1) .. "]"] = tostring(ids[i])
    end

    SteamAPIRequest(API_FILE_DETAILS, params, function(tbl)
        local titles = {}
        local items = istable(tbl) and istable(tbl.response) and tbl.response.publishedfiledetails or nil
        if istable(items) then
            for _, d in ipairs(items) do
                if istable(d) and d.result == 1 and isstring(d.title) and d.title ~= "" and d.publishedfileid ~= nil then
                    titles[tostring(d.publishedfileid)] = d.title
                end
            end
        end
        callback(titles)
    end)
end

function TBH.GetRequiredViaAPI(wsid, callback)
    SteamAPIRequest(API_FILE_DETAILS,
        { itemcount = "1", ["publishedfileids[0]"] = tostring(wsid) },
        function(tbl)
            local ids = {}
            local det = istable(tbl) and istable(tbl.response) and istable(tbl.response.publishedfiledetails)
                and tbl.response.publishedfiledetails[1] or nil

            if istable(det) and istable(det.children) then
                for _, child in ipairs(det.children) do
                    local id = istable(child) and child.publishedfileid or nil
                    if (isstring(id) or isnumber(id)) and tostring(id) ~= "" then
                        ids[#ids + 1] = tostring(id)
                    end
                end
            end

            TBH.Diag("[server] required items of " .. tostring(wsid) .. " via GetPublishedFileDetails: " .. #ids)
            if #ids > 0 then return callback(ids) end

            local done = false
            local function Out(listTbl)
                if done then return end
                done = true
                callback(listTbl)
            end

            timer.Simple(16, function() Out({}) end)

            local started = HTTP({
                method = "GET",
                url = "https://api.steampowered.com/IPublishedFileService/GetDetails/v1/",
                parameters = { ["publishedfileids[0]"] = tostring(wsid), includechildren = "true" },
                timeout = 15,
                success = function(code, body)
                    local listTbl = {}
                    local t = isstring(body) and util.JSONToTable(body) or nil
                    local d = istable(t) and istable(t.response) and istable(t.response.publishedfiledetails)
                        and t.response.publishedfiledetails[1] or nil

                    if istable(d) and istable(d.children) then
                        for _, child in ipairs(d.children) do
                            local cid = istable(child) and child.publishedfileid or nil
                            if cid ~= nil and tostring(cid) ~= "" then listTbl[#listTbl + 1] = tostring(cid) end
                        end
                    end

                    TBH.Diag("[server] required items of " .. tostring(wsid) .. " via IPublishedFileService: HTTP " .. tostring(code) .. ", " .. #listTbl)
                    Out(listTbl)
                end,
                failed = function(err)
                    TBH.Diag("[server] IPublishedFileService required items request failed: " .. tostring(err))
                    Out({})
                end,
            })

            if started == false then Out({}) end
        end)
end

function TBH.GetRequiredAddons(wsid, callback, required, pending)
    required = required or {}
    pending = pending or {}
    pending[wsid] = true

    local function CheckDone()
        if next(pending) == nil and isfunction(callback) then
            callback(table.GetKeys(required))
        end
    end

    http.Fetch("https://steamcommunity.com/sharedfiles/filedetails/?id=" .. wsid, function(body)
        body = isstring(body) and body or ""
        local found, nScrape = {}, 0

        local function Add(id)
            if not found[id] then
                found[id] = true
                nScrape = nScrape + 1
            end
        end

        for id in string_gmatch(body, '<a href="https://steamcommunity%.com/workshop/filedetails/%?id=(%d+)" target="_blank">') do
            Add(id)
        end

        for id in string_gmatch(body, '<a[^>]-href="[^"]-filedetails/%?id=(%d+)"[^>]->%s*<div class="requiredItem"') do
            Add(id)
        end

        local startPos = string_find(body, 'id="RequiredItems"', 1, true)
            or string_find(body, 'class="requiredItemsContainer"', 1, true)

        if startPos then
            local block = string_sub(body, startPos, startPos + 4000)
            local stop = string_find(block, '<div class="detailBox', 20, true)
                or string_find(block, '<div class="rightDetailsBlock', 20, true)
                or string_find(block, "<script", 20, true)
            if stop then block = string_sub(block, 1, stop) end

            for id in string_gmatch(block, "filedetails/%?id=(%d+)") do
                Add(id)
            end
        end

        TBH.Diag("[server] required items page scrape for " .. tostring(wsid) .. ": " .. #body .. " bytes, " .. nScrape .. " id(s)")

        local function Finish(apiIds)
            for _, id in ipairs(apiIds or {}) do found[id] = true end

            for id in pairs(found) do
                if id ~= tostring(wsid) and not required[id] and table.Count(required) < 64 then
                    required[id] = true
                    TBH.GetRequiredAddons(id, callback, required, pending)
                end
            end

            pending[wsid] = nil
            CheckDone()
        end

        TBH.GetRequiredViaAPI(wsid, Finish)
    end, function()
        pending[wsid] = nil
        CheckDone()
    end)
end

function TBH.ServerAPI.GetFileType(wsid, callback)
    SteamAPIRequest(API_FILE_DETAILS,
        { itemcount = "1", ["publishedfileids[0]"] = tostring(wsid) },
        function(tbl)
            if not istable(tbl) or not istable(tbl.response) then
                return callback(nil)
            end

            local pfd = tbl.response.publishedfiledetails
            local det = istable(pfd) and pfd[1] or nil
            if not istable(det) or det.result ~= 1 then
                TBH.Diag("[server] GetFileType: missing details or result ~= 1")
                return callback(nil)
            end

            local ft = tonumber(det.file_type)
            callback(ft, isstring(det.title) and det.title or nil, det)
        end)
end

function TBH.ServerAPI.GetCollectionChildren(wsid, callback)
    SteamAPIRequest(API_COLLECTION_DETAILS,
        { collectioncount = "1", ["publishedfileids[0]"] = tostring(wsid) },
        function(tbl)
            if not istable(tbl) or not istable(tbl.response) then
                return callback(nil)
            end

            local cd = tbl.response.collectiondetails
            local det = istable(cd) and cd[1] or nil
            if not istable(det) or det.result ~= 1 or not istable(det.children) then
                return callback(nil)
            end

            local out = {}
            for i = 1, #det.children do
                local child = det.children[i]
                if istable(child) and isstring(child.publishedfileid) then
                    local ft = tonumber(child.file_type) or tonumber(child.filetype) or 0
                    out[#out + 1] = {
                        wsid = child.publishedfileid,
                        file_type = ft,
                    }
                end
            end

            TBH.Diag("[server] GetCollectionChildren: OK - enumerated " .. #out .. " child(ren)")
            callback(out)
        end)
end

function TBH.ServerAPI.EnumerateCollectionMembers(rootId, callback)
    local members, seen, queue = {}, { [tostring(rootId)] = true }, { tostring(rootId) }
    local maxTotal = math.Clamp(TBH.CVarMaxCollection:GetInt(), 1, 100)

    local function Pump()
        local id = table.remove(queue, 1)
        if not id or #members >= maxTotal then
            return callback(members)
        end

        TBH.ServerAPI.GetCollectionChildren(id, function(children)
            if istable(children) then
                for i = 1, #children do
                    local child = children[i]
                    if not seen[child.wsid] then
                        seen[child.wsid] = true
                        if child.file_type == 2 then
                            queue[#queue + 1] = child.wsid
                        elseif #members < maxTotal then
                            members[#members + 1] = { wsid = child.wsid, title = "workshop item " .. child.wsid }
                        end
                    end
                end
            end

            Pump()
        end)
    end

    Pump()
end
