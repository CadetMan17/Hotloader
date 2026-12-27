-- Client metadata, thumbnails, pinned favorites, session profiles, batch importer/exporter,
-- Conflict Radar, and Steam subscribe / addon enable auto-hotload watcher.

if not CLIENT then return end

local string_find  = string.find
local string_match = string.match
local string_gsub  = string.gsub
local string_sub   = string.sub
local string_lower = string.lower
local string_char  = string.char

--------------------------------------------------------------------------------
-- Persisted metadata & thumbnail cache (data/hotloader_meta_cache.json)
--------------------------------------------------------------------------------

local metaFetching  = {}
local metaQueue     = {}
local metaPumpActive = false
local metaRetried   = {}
local metaRefreshed = {}
local metaRefresh   = {}
local metaAttempts  = {}
local apiReqId      = 0

local META_CACHE_FILE = "hotloader_meta_cache.json"
local META_CACHE_VER  = 3

local KNOWN_REQUIRED = {
    ["557962280"] = { { wsid = "557962238", title = "ULib" } }, -- ULX -> ULib
}

local function DetectImageBytesKind(body)
    if not isstring(body) or #body < 16 then return nil end

    -- Reject HTML/text responses mistakenly returned with HTTP 200
    local lead = string_match(string_sub(body, 1, 64), "^%s*(.-)$") or ""
    local lowLead = string_lower(string_sub(lead, 1, 16))
    if string_sub(lowLead, 1, 1) == "<" or string_sub(lowLead, 1, 1) == "{" then
        return nil
    end

    if string_sub(body, 1, 4) == string_char(0x89, 0x50, 0x4E, 0x47) then
        return "png"
    end
    if string_sub(body, 1, 3) == string_char(0xFF, 0xD8, 0xFF) then
        return "jpg"
    end
    local hdr6 = string_sub(body, 1, 6)
    if hdr6 == "GIF87a" or hdr6 == "GIF89a" then
        return "gif"
    end
    if string_sub(body, 1, 4) == "RIFF" and string_sub(body, 9, 12) == "WEBP" then
        return "webp"
    end

    return nil
end

local function TryMaterial(path)
    local ok, mat = pcall(Material, path, "smooth")
    if ok and mat and not mat:IsError() then
        return mat
    end
    ok, mat = pcall(Material, path)
    if ok and mat and not mat:IsError() then
        return mat
    end
    return nil
end

local function LoadMetaCache()
    local body = file.Read(META_CACHE_FILE, "DATA")
    if not isstring(body) or body == "" then return end

    local ok, tbl = pcall(util.JSONToTable, body)
    if not ok or not istable(tbl) then return end

    for wsid, entry in pairs(tbl) do
        if istable(entry) and TBH.IsValidWSID(wsid) and not TBH.Client.Meta[wsid] then
            if entry.imageFile then
                local fpath = "hotloader_icons/" .. entry.imageFile
                if not file.Exists(fpath, "DATA") then
                    entry.imageFile = nil
                    entry.imageKind = nil
                else
                    local head = file.Read(fpath, "DATA")
                    local realKind = DetectImageBytesKind(head)
                    if not realKind then
                        pcall(file.Delete, fpath)
                        entry.imageFile = nil
                        entry.imageKind = nil
                    else
                        entry.imageKind = realKind
                        if realKind == "gif" then entry.isAnimated = true end

                        local wantHTMLFile = (realKind == "gif" or realKind == "webp")
                        local curExt = string_lower(string_match(entry.imageFile, "%.([^%.]+)$") or "")
                        local needsRename = (wantHTMLFile and curExt ~= "dat") or ((not wantHTMLFile) and curExt ~= realKind)
                        if needsRename then
                            local fixedName
                            if wantHTMLFile then
                                local stem = string_gsub(entry.imageFile, "%.[^%.]+$", "")
                                fixedName = stem .. "_" .. realKind .. ".dat"
                            else
                                fixedName = string_gsub(entry.imageFile, "%.[^%.]+$", "." .. realKind)
                            end
                            file.Write("hotloader_icons/" .. fixedName, head)
                            if file.Exists("hotloader_icons/" .. fixedName, "DATA") then
                                pcall(file.Delete, fpath)
                                entry.imageFile = fixedName
                            end
                        end
                    end
                end
            end

            if tonumber(entry.cacheVer or 1) < META_CACHE_VER then
                entry.imageFailed = nil
                if not entry.imageFile and not ((entry.imageKind == "gif" or entry.imageKind == "webp") and isstring(entry.preview_url) and entry.preview_url ~= "") then
                    entry.fetched = nil
                end
            end
            if entry.fetched and not entry.imageFile and not ((entry.imageKind == "gif" or entry.imageKind == "webp") and isstring(entry.preview_url) and entry.preview_url ~= "") then
                entry.fetched = nil
            end
            TBH.Client.Meta[wsid] = entry
        end
    end
end

local function SaveMetaCache()
    timer.Remove("TBH.SaveMetaCache")
    timer.Create("TBH.SaveMetaCache", 1, 1, function()
        local snapshot = {}
        for wsid, meta in pairs(TBH.Client.Meta) do
            if istable(meta) and (meta.imageFile or meta.preview_url or meta.title or meta.required) then
                snapshot[wsid] = {
                    cacheVer    = META_CACHE_VER,
                    title       = meta.title,
                    author      = meta.author,
                    imageFile   = meta.imageFile,
                    imageKind   = meta.imageKind,
                    isAnimated  = meta.isAnimated,
                    preview_url = meta.preview_url,
                    required    = meta.required,
                    fetched     = meta.fetched,
                }
            end
        end

        local ok, json = pcall(util.TableToJSON, snapshot, true)
        if ok and isstring(json) then
            file.Write(META_CACHE_FILE, json)
        end
    end)
end

LoadMetaCache()

--------------------------------------------------------------------------------
-- Pinned favorites (data/hotloader_favorites.json)
--------------------------------------------------------------------------------

local FAVORITES_FILE = "hotloader_favorites.json"
TBH.Client.Favorites = TBH.Client.Favorites or {}

local function LoadFavorites()
    local body = file.Read(FAVORITES_FILE, "DATA")
    if not isstring(body) or body == "" then return end

    local ok, tbl = pcall(util.JSONToTable, body)
    if not ok or not istable(tbl) then return end

    for wsid, data in pairs(tbl) do
        if istable(data) and TBH.IsValidWSID(wsid) then
            TBH.Client.Favorites[wsid] = {
                title  = isstring(data.title) and data.title or wsid,
                author = isstring(data.author) and data.author or nil,
                time   = tonumber(data.time) or os.time(),
                map    = data.map == true or nil,
                maps   = istable(data.maps) and data.maps or nil,
            }
        end
    end
end

local function SaveFavorites()
    timer.Remove("TBH.SaveFavorites")
    timer.Create("TBH.SaveFavorites", 1, 1, function()
        local ok, json = pcall(util.TableToJSON, TBH.Client.Favorites, true)
        if ok and isstring(json) then
            file.Write(FAVORITES_FILE, json)
        end
    end)
end

LoadFavorites()

function TBH.IsFavorite(wsid)
    return TBH.Client.Favorites[wsid] ~= nil
end

function TBH.ToggleFavorite(wsid)
    if not TBH.IsValidWSID(wsid) then return false end

    if TBH.Client.Favorites[wsid] then
        TBH.Client.Favorites[wsid] = nil
        SaveFavorites()
        hook.Run("TBH.ClientListChanged")
        return false
    end

    local meta  = TBH.Client.Meta and TBH.Client.Meta[wsid]
    local known = TBH.Client.Known and TBH.Client.Known[wsid]

    TBH.Client.Favorites[wsid] = {
        title  = (meta and meta.title) or (known and known.title) or wsid,
        author = meta and meta.author or nil,
        time   = os.time(),
        map    = (known and istable(known.maps) and #known.maps > 0) or nil,
        maps   = (known and istable(known.maps) and #known.maps > 0) and known.maps or nil,
    }

    SaveFavorites()
    hook.Run("TBH.ClientListChanged")
    return true
end

function TBH.PinAddon(input, titleHint, isMap, silent)
    local wsid = TBH.ExtractWSID(input)

    if not wsid then
        if not silent then
            TBH.NotifyLocally("That doesn't look like a workshop id or url", 2)
        end
        return false
    end

    if TBH.Client.Favorites[wsid] then
        if not silent then
            TBH.NotifyLocally("That addon is already pinned", 0)
        end
        return true
    end

    local meta = TBH.Client.Meta and TBH.Client.Meta[wsid]

    TBH.Client.Favorites[wsid] = {
        title  = (isstring(titleHint) and titleHint ~= "" and titleHint) or (meta and meta.title) or wsid,
        author = meta and meta.author or nil,
        time   = os.time(),
        map    = isMap == true or nil,
    }

    SaveFavorites()
    TBH.FetchAddonMeta(wsid)
    hook.Run("TBH.ClientListChanged")

    if not silent then
        TBH.NotifyLocally("Pinned " .. wsid .. " - it stays in your list, hit HOTLOAD on it whenever you want", 0)
    end
    return true
end

hook.Add("TBH.ClientListChanged", "TBH.PinTitleSync", function()
    local changed = false

    for wsid, fav in pairs(TBH.Client.Favorites) do
        local meta = TBH.Client.Meta and TBH.Client.Meta[wsid]
        if meta and isstring(meta.title) and meta.title ~= "" then
            if fav.title ~= meta.title then
                fav.title = meta.title
                changed = true
            end
            if isstring(meta.author) and meta.author ~= "" and fav.author ~= meta.author then
                fav.author = meta.author
                changed = true
            end
        end

        local known = TBH.Client.Known and TBH.Client.Known[wsid]
        if known and istable(known.maps) and #known.maps > 0 and (not fav.map or not istable(fav.maps)) then
            fav.map = true
            fav.maps = known.maps
            changed = true
        end
    end

    if changed then SaveFavorites() end
end)

function TBH.LoadMapForAddon(wsid, title)
    local mounted = TBH.Client.Mounted and TBH.Client.Mounted[wsid]
    local fav     = TBH.Client.Favorites and TBH.Client.Favorites[wsid]
    local known   = TBH.Client.Known and TBH.Client.Known[wsid]

    local maps = (istable(mounted) and not mounted.unloaded and istable(mounted.maps) and #mounted.maps > 0 and mounted.maps)
        or (known and istable(known.maps) and #known.maps > 0 and known.maps)
        or nil

    local live = istable(mounted) and not mounted.unloaded

    if live and maps then
        if #maps == 1 then
            TBH.RequestLoadMap(maps[1])
        else
            local menu = DermaMenu()
            for i = 1, math.min(#maps, 20) do
                menu:AddOption(maps[i], function() TBH.RequestLoadMap(maps[i]) end):SetIcon("icon16/map.png")
            end
            menu:Open()
        end
        return
    end

    TBH.NotifyLocally("Hotloading the map addon first, then switching to it...", 0)
    TBH.RequestHotload(wsid, title or (fav and fav.title) or "", true)
end

function TBH.GetFavorites()
    local out = {}
    for wsid, data in pairs(TBH.Client.Favorites) do
        out[#out + 1] = {
            wsid   = wsid,
            title  = data.title or wsid,
            author = data.author,
            time   = data.time or 0,
            map    = data.map,
            maps   = data.maps,
        }
    end
    table.sort(out, function(a, b) return (a.time or 0) > (b.time or 0) end)
    return out
end

-- Chunked batch hotload helper (matches server's 25-per-message pinsreq contract)
function TBH.RequestBatchHotload(items, label)
    if not istable(items) or #items == 0 then return 0 end

    local normalized = {}
    local seen = {}
    for i = 1, #items do
        local item = items[i]
        local wsid = istable(item) and item.wsid or TBH.ExtractWSID(item)
        if wsid and TBH.IsValidWSID(wsid) and not seen[wsid] then
            seen[wsid] = true
            local title = (istable(item) and item.title) or nil
            if not isstring(title) or title == "" then
                local meta = TBH.Client.Meta and TBH.Client.Meta[wsid]
                local known = TBH.Client.Known and TBH.Client.Known[wsid]
                title = (meta and meta.title) or (known and known.title) or wsid
            end

            normalized[#normalized + 1] = { wsid = wsid, title = string_sub(title, 1, 100) }

            if not TBH.Client.Known[wsid] then
                TBH.Client.Known[wsid] = {
                    title     = title,
                    time      = os.time(),
                    requested = true,
                }
            else
                TBH.Client.Known[wsid].unloaded = nil
                TBH.Client.Known[wsid].requested = true
                TBH.Client.Known[wsid].time = os.time()
                TBH.Client.Known[wsid].autoForce = 0
            end
            TBH.FetchAddonMeta(wsid)
        end
    end

    if #normalized == 0 then return 0 end
    hook.Run("TBH.ClientListChanged")

    local BATCH_CAP = 25
    local function SendChunk(startIdx, endIdx)
        local n = endIdx - startIdx + 1
        TBH.Net:Start("pinsreq")
        net.WriteUInt(n, 8)
        for i = startIdx, endIdx do
            net.WriteString(normalized[i].wsid)
            net.WriteString(normalized[i].title)
        end
        net.SendToServer()
    end

    local chunks = math.ceil(#normalized / BATCH_CAP)
    for c = 1, chunks do
        local s = (c - 1) * BATCH_CAP + 1
        local e = math.min(#normalized, c * BATCH_CAP)
        if c == 1 then
            SendChunk(s, e)
        else
            timer.Simple((c - 1) * 1.5, function()
                SendChunk(s, e)
            end)
        end
    end

    surface.PlaySound("buttons/button15.wav")
    TBH.NotifyLocally("Queued " .. #normalized .. " addon(s)" .. (label and (" (" .. label .. ")") or "") .. "...", 0)
    return #normalized
end

function TBH.HotloadAllFavorites()
    local pins = TBH.GetFavorites()

    if #pins == 0 then
        TBH.NotifyLocally("Nothing pinned yet - pin addons with the star button on their row.", 3)
        return
    end

    TBH.RequestBatchHotload(pins, "pinned addons")
end

--------------------------------------------------------------------------------
-- Session Profiles / Presets (data/hotloader_profiles.json)
--------------------------------------------------------------------------------

local PROFILES_FILE = "hotloader_profiles.json"
TBH.Client.Profiles = TBH.Client.Profiles or {}

local function LoadProfiles()
    local body = file.Read(PROFILES_FILE, "DATA")
    if not isstring(body) or body == "" then return end

    local ok, tbl = pcall(util.JSONToTable, body)
    if not ok or not istable(tbl) then return end

    for name, prof in pairs(tbl) do
        if isstring(name) and name ~= "" and istable(prof) and istable(prof.addons) then
            local cleanAddons = {}
            for i = 1, #prof.addons do
                local a = prof.addons[i]
                local wsid = istable(a) and TBH.ExtractWSID(a.wsid)
                if wsid then
                    cleanAddons[#cleanAddons + 1] = {
                        wsid  = wsid,
                        title = isstring(a.title) and a.title or wsid,
                    }
                end
            end
            if #cleanAddons > 0 then
                TBH.Client.Profiles[name] = {
                    name    = name,
                    savedAt = tonumber(prof.savedAt) or os.time(),
                    addons  = cleanAddons,
                }
            end
        end
    end
end

local function SaveProfiles()
    local ok, json = pcall(util.TableToJSON, TBH.Client.Profiles, true)
    if ok and isstring(json) then
        file.Write(PROFILES_FILE, json)
    end
end

LoadProfiles()

function TBH.GetProfiles()
    local out = {}
    for name, prof in pairs(TBH.Client.Profiles or {}) do
        out[#out + 1] = {
            name    = name,
            savedAt = prof.savedAt or 0,
            addons  = prof.addons or {},
            count   = #(prof.addons or {}),
        }
    end
    table.sort(out, function(a, b) return (a.savedAt or 0) > (b.savedAt or 0) end)
    return out
end

function TBH.SaveProfile(name)
    name = string.Trim(tostring(name or ""))
    if name == "" then
        TBH.NotifyLocally("Please enter a profile name.", 3)
        return false
    end

    local addons = {}
    local seen = {}

    for wsid, m in pairs(TBH.Client.Mounted or {}) do
        if istable(m) and not m.unloaded and TBH.IsValidWSID(wsid) and not seen[wsid] then
            seen[wsid] = true
            local meta = TBH.Client.Meta and TBH.Client.Meta[wsid]
            addons[#addons + 1] = {
                wsid  = wsid,
                title = (meta and meta.title) or m.title or wsid,
            }
        end
    end

    -- If nothing is actively mounted yet, fall back to live non-unloaded known items
    if #addons == 0 then
        for wsid, k in pairs(TBH.Client.Known or {}) do
            if istable(k) and not k.unloaded and TBH.IsValidWSID(wsid) and not seen[wsid] then
                seen[wsid] = true
                local meta = TBH.Client.Meta and TBH.Client.Meta[wsid]
                addons[#addons + 1] = {
                    wsid  = wsid,
                    title = (meta and meta.title) or k.title or wsid,
                }
            end
        end
    end

    if #addons == 0 then
        TBH.NotifyLocally("No active session addons to save into a profile.", 3)
        return false
    end

    table.sort(addons, function(a, b) return string_lower(a.title) < string_lower(b.title) end)

    TBH.Client.Profiles[name] = {
        name    = name,
        savedAt = os.time(),
        addons  = addons,
    }
    SaveProfiles()
    TBH.NotifyLocally("Saved profile \"" .. name .. "\" (" .. #addons .. " addon(s)).", 1)
    return true
end

local function ExtractRequiredFromHTML(body, ownerWsid)
    if not isstring(body) or body == "" then return nil end

    local out, seen = {}, {}
    local function Add(id, title)
        if id and TBH.IsValidWSID(id) and id ~= tostring(ownerWsid) and not seen[id] then
            seen[id] = true
            local cleanTitle = isstring(title) and string.Trim((string_gsub(title, "<[^>]->", ""))) or ""
            if cleanTitle == "" then
                local m = TBH.Client.Meta and TBH.Client.Meta[id]
                cleanTitle = (m and m.title) or nil
            end
            out[#out + 1] = { wsid = id, title = cleanTitle }
        end
    end

    local startPos = string_find(body, 'id="RequiredItems"', 1, true)
        or string_find(body, 'class="requiredItemsContainer"', 1, true)

    if startPos then
        local block = string_sub(body, startPos, startPos + 5000)
        local stop = string_find(block, '<div class="detailBox', 20, true)
            or string_find(block, '<div class="rightDetailsBlock', 20, true)
            or string_find(block, "<script", 20, true)
        if stop then block = string_sub(block, 1, stop) end

        for id, inner in string.gmatch(block, '<a[^>]-href="[^"]-filedetails/%?id=(%d+)"[^>]*>(.-)</a>') do
            local rtitle = string_match(inner, '<div[^>]-class="[^"]*requiredItem[^"]*"[^>]*>%s*(.-)%s*</div>')
                or string_match(inner, '>%s*([^<]+)%s*<')
            Add(id, rtitle)
        end

        for id in string.gmatch(block, "filedetails/%?id=(%d+)") do
            Add(id, nil)
        end
    end

    return (#out > 0) and out or nil
end

local function CollectPresentAddonsMap(profileAddons)
    local present = {}
    for i = 1, #(profileAddons or {}) do
        local a = profileAddons[i]
        local id = istable(a) and TBH.ExtractWSID(a.wsid) or TBH.ExtractWSID(a)
        if id then present[id] = true end
    end

    for wsid, m in pairs(TBH.Client.Mounted or {}) do
        if istable(m) and not m.unloaded then present[wsid] = true end
    end

    for _, a in ipairs((engine and engine.GetAddons and engine.GetAddons()) or {}) do
        if a.mounted and a.wsid and a.wsid ~= "" then
            present[tostring(a.wsid)] = true
        end
    end

    return present
end

local function InspectProfileDependencies(addons, callback)
    local remaining = #addons
    if remaining == 0 then return callback({}) end

    local done = false
    local missingMap = {}

    local function RecordDeps(parentTitle, deps)
        if not istable(deps) then return end
        local present = CollectPresentAddonsMap(addons)
        for i = 1, #deps do
            local dep = deps[i]
            local depId = istable(dep) and dep.wsid or tostring(dep or "")
            if TBH.IsValidWSID(depId) and not present[depId] then
                if not missingMap[depId] then
                    local meta = TBH.Client.Meta and TBH.Client.Meta[depId]
                    local known = TBH.Client.Known and TBH.Client.Known[depId]
                    local depTitle = (istable(dep) and isstring(dep.title) and dep.title ~= "" and dep.title)
                        or (meta and meta.title)
                        or (known and known.title)
                        or depId
                    missingMap[depId] = {
                        wsid = depId,
                        title = depTitle,
                        neededBy = {},
                        _seenBy = {},
                    }
                end
                local rec = missingMap[depId]
                if parentTitle and not rec._seenBy[parentTitle] then
                    rec._seenBy[parentTitle] = true
                    rec.neededBy[#rec.neededBy + 1] = parentTitle
                end
            end
        end
    end

    local function Finish()
        if done then return end
        done = true
        timer.Remove("TBH.ProfileDepCheck")
        local out = {}
        for _, rec in pairs(missingMap) do
            rec._seenBy = nil
            out[#out + 1] = rec
        end
        table.sort(out, function(a, b) return string_lower(a.title) < string_lower(b.title) end)
        callback(out)
    end

    timer.Create("TBH.ProfileDepCheck", 4.0, 1, Finish)

    local toFetch = {}
    for i = 1, #addons do
        local item = addons[i]
        local wsid = istable(item) and item.wsid or TBH.ExtractWSID(item)
        local pmeta = wsid and TBH.Client.Meta and TBH.Client.Meta[wsid]
        local ptitle = (istable(item) and isstring(item.title) and item.title ~= "" and item.title)
            or (pmeta and pmeta.title) or wsid

        if wsid then
            if KNOWN_REQUIRED[wsid] then
                RecordDeps(ptitle, KNOWN_REQUIRED[wsid])
            end
            if istable(pmeta) and istable(pmeta.required) then
                RecordDeps(ptitle, pmeta.required)
            else
                toFetch[#toFetch + 1] = { wsid = wsid, title = ptitle }
            end
        end
    end

    if #toFetch == 0 then
        return Finish()
    end

    local pendingFetch = #toFetch
    for i = 1, #toFetch do
        local entry = toFetch[i]
        http.Fetch(TBH.WorkshopURL(entry.wsid), function(body, _, _, code)
            if not done and isstring(body) and body ~= "" and (not code or (code >= 200 and code < 400)) then
                local reqs = ExtractRequiredFromHTML(body, entry.wsid)
                local m = TBH.Client.Meta[entry.wsid] or {}
                m.required = reqs or {}
                TBH.Client.Meta[entry.wsid] = m
                SaveMetaCache()
                if reqs then
                    RecordDeps(entry.title, reqs)
                end
            end
            pendingFetch = pendingFetch - 1
            if pendingFetch <= 0 then Finish() end
        end, function()
            pendingFetch = pendingFetch - 1
            if pendingFetch <= 0 then Finish() end
        end)
    end
end

function TBH.LoadProfile(name, skipDepCheck)
    local prof = TBH.Client.Profiles and TBH.Client.Profiles[name]
    if not prof or not istable(prof.addons) or #prof.addons == 0 then
        TBH.NotifyLocally("Profile \"" .. tostring(name) .. "\" not found or empty.", 2)
        return 0
    end

    if skipDepCheck then
        return TBH.RequestBatchHotload(prof.addons, "profile: " .. name)
    end

    InspectProfileDependencies(prof.addons, function(missing)
        if not istable(missing) or #missing == 0 then
            TBH.RequestBatchHotload(prof.addons, "profile: " .. name)
            return
        end

        local lines = {}
        for i = 1, math.min(#missing, 6) do
            local m = missing[i]
            local neededBy = (#m.neededBy > 0) and table.concat(m.neededBy, ", ") or "an addon in this profile"
            lines[#lines + 1] = string.format("- %s (%s) — required by %s", tostring(m.title), tostring(m.wsid), neededBy)
        end
        if #missing > 6 then
            lines[#lines + 1] = "...and " .. (#missing - 6) .. " more missing dependency(ies)"
        end

        local msg = "This profile may have Lua errors because you forgot to include/hotload required addon(s):\n\n"
            .. table.concat(lines, "\n")
            .. "\n\nHotload anyway?"

        Derma_Query(
            msg,
            "Missing Required Addons - " .. tostring(name),
            "Include Missing & Hotload", function()
                local combined = {}
                for i = 1, #missing do
                    combined[#combined + 1] = { wsid = missing[i].wsid, title = missing[i].title }
                end
                for i = 1, #prof.addons do
                    combined[#combined + 1] = prof.addons[i]
                end
                TBH.RequestBatchHotload(combined, "profile: " .. name .. " + deps")
            end,
            "Hotload Anyway", function()
                TBH.RequestBatchHotload(prof.addons, "profile: " .. name)
            end,
            "Cancel", function() end
        )
    end)

    return #prof.addons
end

function TBH.DeleteProfile(name)
    if not (TBH.Client.Profiles and TBH.Client.Profiles[name]) then return false end
    TBH.Client.Profiles[name] = nil
    SaveProfiles()
    TBH.NotifyLocally("Deleted profile \"" .. tostring(name) .. "\".", 0)
    return true
end

--------------------------------------------------------------------------------
-- Batch URL / ID Importer & Session Exporter
--------------------------------------------------------------------------------

function TBH.ImportBatchWSIDs(text, pinOnly)
    local wsids = TBH.ExtractWSIDs(text)
    if #wsids == 0 then
        TBH.NotifyLocally("No valid Steam Workshop IDs or URLs found in input.", 3)
        return 0
    end

    if pinOnly then
        local added = 0
        for i = 1, #wsids do
            local wsid = wsids[i]
            if not TBH.IsFavorite(wsid) then
                if TBH.PinAddon(wsid, nil, false, true) then
                    added = added + 1
                end
            end
        end
        TBH.NotifyLocally("Pinned " .. added .. " new addon(s) (" .. #wsids .. " total in batch).", 1)
        return #wsids
    end

    return TBH.RequestBatchHotload(wsids, "batch import")
end

function TBH.ExportSessionIDs(includeURLs)
    local lines = {}
    local seen = {}

    local function collect(tbl, checkUnloaded)
        for wsid, data in pairs(tbl or {}) do
            if istable(data) and TBH.IsValidWSID(wsid) and not seen[wsid] and (not checkUnloaded or not data.unloaded) then
                seen[wsid] = true
                local meta = TBH.Client.Meta and TBH.Client.Meta[wsid]
                local title = (meta and meta.title) or data.title or wsid
                if includeURLs ~= false then
                    lines[#lines + 1] = TBH.WorkshopURL(wsid) .. "  # " .. title
                else
                    lines[#lines + 1] = wsid
                end
            end
        end
    end

    collect(TBH.Client.Mounted, true)
    if #lines == 0 then
        collect(TBH.Client.Known, true)
    end

    return table.concat(lines, "\n"), #lines
end

--------------------------------------------------------------------------------
-- Conflict Radar
--------------------------------------------------------------------------------

TBH.Client.Conflicts   = TBH.Client.Conflicts or {}
TBH.Client.LastClasses = TBH.Client.LastClasses or {}

local function ClassSetOf(bundle)
    local set = {}
    if istable(bundle) and istable(bundle.RegisteredClasses) then
        for _, list in pairs(bundle.RegisteredClasses) do
            for _, c in ipairs(list) do set[c] = true end
        end
    end
    return set
end
TBH.ClassSetOf = ClassSetOf

function TBH.ScanConflicts(wsid, title, files)
    TBH.Client.Conflicts[wsid] = nil
    if not istable(files) then return end

    local own = TBH.Client.Mounted[wsid]
    local ownClasses = ClassSetOf(istable(own) and own.bundle or nil)

    for c in pairs(TBH.Client.LastClasses[wsid] or {}) do
        ownClasses[c] = true
    end

    local classOwner, fileOwner = {}, {}
    for id, m in pairs(TBH.Client.Mounted) do
        if id ~= wsid and istable(m) and not m.unloaded and istable(m.bundle) then
            local label = m.title or id

            for c in pairs(ClassSetOf(m.bundle)) do
                classOwner[c] = label
            end

            for _, f in ipairs(m.bundle.FlatFiles or {}) do
                local low = string_lower(f)
                if string_sub(low, 1, 4) == "lua/" then
                    fileOwner[low] = label
                end
            end
        end
    end

    local report = { files = {}, classes = {}, fileTotal = 0, classTotal = 0 }
    local seenClass = {}

    for _, f in ipairs(files) do
        local low = string_lower(f)

        if string_sub(low, 1, 4) == "lua/" then
            local other = fileOwner[low]
            if other then
                local entry = report.files[other]
                if not entry then
                    entry = { count = 0, samples = {} }
                    report.files[other] = entry
                end
                entry.count = entry.count + 1
                report.fileTotal = report.fileTotal + 1
                if #entry.samples < 3 then entry.samples[#entry.samples + 1] = f end
            end

            local kind, name = string_match(low, "^lua/(entities)/([^/]+)")
            if not kind then kind, name = string_match(low, "^lua/(weapons)/([^/]+)") end

            if kind and name then
                name = string_gsub(name, "%.lua$", "")

                if name ~= "gmod_tool" and not ownClasses[name] and not seenClass[name] then
                    seenClass[name] = true

                    local exists
                    if kind == "entities" then
                        exists = scripted_ents and scripted_ents.GetStored and scripted_ents.GetStored(name)
                    else
                        exists = weapons and weapons.GetStored and weapons.GetStored(name)
                    end

                    if exists then
                        report.classes[#report.classes + 1] = {
                            name  = name,
                            kind  = (kind == "entities") and "entity" or "weapon",
                            owner = classOwner[name] or "an addon that was already loaded at boot",
                        }
                        report.classTotal = report.classTotal + 1
                    end
                end
            end
        end
    end

    if report.fileTotal == 0 and report.classTotal == 0 then return end

    report.title = title
    TBH.Client.Conflicts[wsid] = report

    local bootOnly = report.classTotal > 0
    for _, c in ipairs(report.classes) do
        if classOwner[c.name] then
            bootOnly = false
            break
        end
    end

    local msg
    if bootOnly and report.fileTotal == 0 then
        msg = "Conflict Radar: \"" .. tostring(title) .. "\" re-registers " .. report.classTotal ..
            " class(es) that already exist (e.g. " .. report.classes[1].name .. "). You probably have this addon enabled normally already."
    else
        msg = "Conflict Radar: \"" .. tostring(title) .. "\" overlaps other addons - " .. report.classTotal ..
            " existing class(es), " .. report.fileTotal .. " shared lua file(s). The newer copy wins, which can break either one."
    end

    TBH.NotifyLocally(msg .. " (right-click it > Conflict report)", 3, 12)
    hook.Run("TBH.ClientListChanged")
end

function TBH.ConflictReportText(wsid)
    local r = TBH.Client.Conflicts[wsid]
    if not r then return "No conflicts found for this addon." end

    local out = { "Conflict report for \"" .. tostring(r.title) .. "\"", "" }

    if r.classTotal > 0 then
        out[#out + 1] = "Classes that already existed (" .. r.classTotal .. "):"
        for i = 1, math.min(#r.classes, 12) do
            local c = r.classes[i]
            out[#out + 1] = "  " .. c.kind .. " " .. c.name .. "  (was from " .. c.owner .. ")"
        end
        if #r.classes > 12 then out[#out + 1] = "  ...and " .. (#r.classes - 12) .. " more" end
        out[#out + 1] = ""
    end

    if r.fileTotal > 0 then
        out[#out + 1] = "Lua files shared with other hotloaded addons (" .. r.fileTotal .. "):"
        for other, entry in pairs(r.files) do
            out[#out + 1] = "  " .. other .. ": " .. entry.count .. " file(s), e.g. " .. table.concat(entry.samples, ", ")
        end
        out[#out + 1] = ""
    end

    out[#out + 1] = "What it means: both copies cannot exist, the one loaded last wins."
    out[#out + 1] = "If you enabled this addon normally too, you do not need to hotload it."
    return table.concat(out, "\n")
end

concommand.Add("hotloader_conflicts", function()
    local any = false
    for wsid in pairs(TBH.Client.Conflicts) do
        any = true
        MsgC(TBH.Colors.warn, "\n" .. TBH.ConflictReportText(wsid) .. "\n")
    end
    if not any then
        MsgC(TBH.Colors.tag, "[Hotloader] ", TBH.Colors.text, "Conflict Radar: nothing found this session.\n")
    end
end)

concommand.Add("hotloader_pins", function()
    local pins = TBH.GetFavorites()

    MsgC(TBH.Colors.tag, "\n[Hotloader] pinned addons (" .. #pins .. "):\n")

    for i = 1, #pins do
        local p = pins[i]
        local mounted = TBH.Client.Mounted and TBH.Client.Mounted[p.wsid]
        MsgC(TBH.Colors.textdim, "  ", TBH.Colors.text, p.wsid, TBH.Colors.textdim,
            " - " .. (p.title or "?") .. (istable(mounted) and not mounted.unloaded and " (mounted this session)" or "") .. "\n")
    end

    if #pins == 0 then
        MsgC(TBH.Colors.textdim, "  nothing pinned yet - use the star button on an addon row\n")
    end

    MsgC(TBH.Colors.tag, "\n")
end)

--------------------------------------------------------------------------------
-- Client-side Steam Web API & preview image fetcher
--------------------------------------------------------------------------------

local API_FILE_DETAILS_CLIENT = "https://api.steampowered.com/ISteamRemoteStorage/GetPublishedFileDetails/v1/"

local function ClientSteamAPIRequest(endpoint, params, callback)
    local fired = false
    apiReqId = apiReqId + 1
    local watchName = "TBH.ClientAPIWatchdog." .. apiReqId

    local function Dispatch(result)
        if fired then return end
        fired = true
        timer.Remove(watchName)
        callback(result)
    end

    timer.Create(watchName, 18, 1, function()
        if not fired then Dispatch(nil) end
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
            if code ~= 200 or body == "" then return Dispatch(nil) end

            local okJson, tbl = pcall(util.JSONToTable, body)
            if not okJson or not istable(tbl) then return Dispatch(nil) end

            Dispatch(tbl)
        end,
        failed = function() Dispatch(nil) end,
    }

    local ok = pcall(function() HTTP(req) end)
    if not ok then Dispatch(nil) end
end

local function FetchMetaViaAPI(wsid, callback)
    ClientSteamAPIRequest(
        API_FILE_DETAILS_CLIENT,
        { itemcount = "1", ["publishedfileids[0]"] = tostring(wsid) },
        function(tbl)
            if not (istable(tbl) and istable(tbl.response) and istable(tbl.response.publishedfiledetails)) then
                return callback(nil)
            end

            local det = tbl.response.publishedfiledetails[1]
            if not istable(det) or det.result ~= 1 then return callback(nil) end

            local out = {}
            if isstring(det.title) and det.title ~= "" then out.title = det.title end
            if istable(det.creators) and istable(det.creators[1]) then
                local creator = det.creators[1].creator
                if isstring(creator) and creator ~= "" then out.author = creator end
            end
            if isstring(det.preview_url) and det.preview_url ~= "" then out.preview_url = det.preview_url end

            callback(next(out) and out or nil)
        end
    )
end

local function CleanImgURL(raw)
    if not isstring(raw) or raw == "" then return nil end
    local s = string.Trim(raw)
    s = string_gsub(s, "&amp;", "&")
    s = string_gsub(s, "\\/", "/")
    if string_sub(s, 1, 2) == "//" then
        s = "https:" .. s
    end
    return s
end

local function DownloadPreviewImage(wsid, imgURL, callback)
    imgURL = CleanImgURL(imgURL)
    if not isstring(imgURL) or not string_match(imgURL, "^https?://") then
        return callback(nil)
    end

    local base = wsid .. "_" .. util.CRC(imgURL)

    local candidates = {
        base .. ".jpg",
        base .. ".png",
        base .. "_gif.dat",
        base .. "_webp.dat",
        base .. ".gif",
        base .. ".webp",
    }

    for _, fname in ipairs(candidates) do
        local fpath = "hotloader_icons/" .. fname
        if file.Exists(fpath, "DATA") then
            local data = file.Read(fpath, "DATA")
            local realKind = DetectImageBytesKind(data)
            if realKind then
                local wantName = (realKind == "gif" or realKind == "webp")
                    and (base .. "_" .. realKind .. ".dat")
                    or (base .. "." .. realKind)
                if fname ~= wantName then
                    file.Write("hotloader_icons/" .. wantName, data)
                    if file.Exists("hotloader_icons/" .. wantName, "DATA") then
                        pcall(file.Delete, fpath)
                        return callback(wantName, realKind)
                    end
                end
                return callback(fname, realKind)
            else
                pcall(file.Delete, fpath)
            end
        end
    end

    http.Fetch(imgURL, function(imgBody, imgSize, _, imgCode)
        if not isstring(imgBody) or (imgSize or #imgBody) == 0 or #imgBody < 128 then
            return callback(nil)
        end
        if imgCode and (imgCode < 200 or imgCode > 299) then
            return callback(nil)
        end

        local realExt = DetectImageBytesKind(imgBody)
        if not realExt then
            local ext = string_lower(string_match(imgURL, "%.(%w+)%s*$") or "")
            if ext == "png" or ext == "gif" or ext == "webp" or ext == "jpg" or ext == "jpeg" then
                realExt = (ext == "jpeg") and "jpg" or ext
            else
                return callback(nil)
            end
        end

        -- GMod file.Write blocks .gif / .webp extensions; store animated formats as .dat
        local outFile = (realExt == "gif" or realExt == "webp")
            and (base .. "_" .. realExt .. ".dat")
            or (base .. "." .. realExt)
        file.CreateDir("hotloader_icons")
        file.Write("hotloader_icons/" .. outFile, imgBody)

        if file.Exists("hotloader_icons/" .. outFile, "DATA") then
            callback(outFile, realExt)
        elseif realExt == "gif" or realExt == "webp" then
            -- Still report real image kind so DHTML can render previewURL directly
            callback(nil, realExt)
        else
            callback(nil)
        end
    end, function()
        callback(nil)
    end)
end

function TBH.GetAddonPreviewInfo(wsid)
    if not wsid then return nil end

    local meta = TBH.Client.Meta[wsid]
    if not meta then return nil end

    local kind = meta.imageKind
    if not kind and meta.imageFile then
        if string_match(meta.imageFile, "_gif%.dat$") then
            kind = "gif"
        elseif string_match(meta.imageFile, "_webp%.dat$") then
            kind = "webp"
        else
            kind = string_lower(string_match(meta.imageFile, "%.([^%.]+)$") or "jpg")
        end
        meta.imageKind = kind
    end

    if kind == "gif" or kind == "webp" then
        if meta.imageFile and file.Exists("hotloader_icons/" .. meta.imageFile, "DATA") then
            return {
                isHTML     = true,
                imageFile  = meta.imageFile,
                imageKind  = kind,
                isAnimated = (kind == "gif"),
                previewURL = meta.preview_url,
            }
        elseif isstring(meta.preview_url) and meta.preview_url ~= "" then
            return {
                isHTML     = true,
                imageKind  = kind,
                isAnimated = (kind == "gif"),
                previewURL = meta.preview_url,
            }
        end
    end

    if meta.imageMaterial ~= nil then
        return { material = meta.imageMaterial, imageKind = kind or "jpg" }
    end
    if meta.imageFailed then return nil end
    if not meta.imageFile then return nil end

    local mat = TryMaterial("../data/hotloader_icons/" .. meta.imageFile)
    if mat then
        meta.imageMaterial = mat
        meta._matRetries = nil
        return { material = mat, imageKind = kind or "jpg" }
    end

    meta._matRetries = (meta._matRetries or 0) + 1
    if meta._matRetries > 120 then
        -- Double-check if the cached file was actually GIF/WebP mislabeled as JPG
        local raw = file.Read("hotloader_icons/" .. meta.imageFile, "DATA")
        local realKind = DetectImageBytesKind(raw)
        if realKind == "gif" or realKind == "webp" then
            meta.imageKind = realKind
            meta.isAnimated = (realKind == "gif")
            meta._matRetries = nil
            return {
                isHTML     = true,
                imageFile  = meta.imageFile,
                imageKind  = realKind,
                isAnimated = (realKind == "gif"),
                previewURL = meta.preview_url,
            }
        end
        meta.imageFailed = true
        meta._matRetries = nil
    end

    return nil
end

function TBH.GetAddonImage(wsid)
    local info = TBH.GetAddonPreviewInfo(wsid)
    return info and info.material or nil
end

local function MetaFail(wsid, reason)
    local meta = TBH.Client.Meta[wsid]
    if not meta then return end

    metaAttempts[wsid] = (metaAttempts[wsid] or 0) + 1

    if metaAttempts[wsid] <= 3 and not meta.imageFile then
        local wait = 10 * metaAttempts[wsid]
        TBH.Diag("[client] meta failed (" .. tostring(reason) .. ") for wsid " .. tostring(wsid) .. " - retry " .. metaAttempts[wsid] .. "/3 in " .. wait .. "s")

        meta.fetched = nil
        meta.imageFailed = nil
        metaFetching[wsid] = nil

        timer.Simple(wait, function()
            TBH.FetchAddonMeta(wsid)
        end)
        return
    end

    meta.imageFailed = true
    meta.fetched = true
    TBH.Diag("[client] meta FAILED (" .. tostring(reason) .. ") for wsid " .. tostring(wsid))
    hook.Run("TBH.ClientListChanged")
    SaveMetaCache()
end

local function MetaPump()
    if metaPumpActive then return end

    local wsid = table.remove(metaQueue, 1)
    if not wsid then return end

    metaPumpActive = true

    local finished = false
    local function Done()
        if finished then return end
        finished = true

        metaPumpActive = false
        metaFetching[wsid] = nil
        timer.Remove("TBH.MetaPumpWatch")
        timer.Simple(0.35, MetaPump)
    end

    timer.Create("TBH.MetaPumpWatch", 25, 1, function()
        if finished then return end
        TBH.Diag("[client] thumbnail fetch for " .. tostring(wsid) .. " hung for 25s - moving on")
        MetaFail(wsid, "timed out")
        Done()
    end)

    local isRefresh = metaRefresh[wsid] == true
    metaRefresh[wsid] = nil
    metaRefreshed[wsid] = true

    local meta = TBH.Client.Meta[wsid]
    if not meta then
        TBH.Client.Meta[wsid] = {}
        meta = TBH.Client.Meta[wsid]
    end

    if meta.imageFile and not meta.imageMaterial then
        if meta.imageKind == "gif" or meta.imageKind == "webp" then
            meta.fetched = true
            hook.Run("TBH.ClientListChanged")
            if not isRefresh then return Done() end
        else
            local mat = TryMaterial("../data/hotloader_icons/" .. meta.imageFile)
            if mat then
                meta.imageMaterial = mat
                meta.fetched = true
                hook.Run("TBH.ClientListChanged")
                if not isRefresh then return Done() end
            end
        end
    end

    FetchMetaViaAPI(wsid, function(apiMeta)
        local oldURL = meta.preview_url
        meta.fetched = true

        if istable(apiMeta) then
            if isstring(apiMeta.title) and apiMeta.title ~= "" then meta.title = apiMeta.title end
            if isstring(apiMeta.author) and apiMeta.author ~= "" then meta.author = apiMeta.author end
            if isstring(apiMeta.preview_url) and apiMeta.preview_url ~= "" then
                meta.preview_url = CleanImgURL(apiMeta.preview_url)
            end
        end

        if isRefresh and meta.imageFile and oldURL and meta.preview_url == oldURL
            and file.Exists("hotloader_icons/" .. meta.imageFile, "DATA") then
            SaveMetaCache()
            return Done()
        end

        local function AcceptImage(outFile, realKind)
            local isHTMLKind = (realKind == "gif" or realKind == "webp")
            if (isstring(outFile) and outFile ~= "") or (isHTMLKind and isstring(meta.preview_url) and meta.preview_url ~= "") then
                local oldFile = meta.imageFile

                meta.imageFile = (isstring(outFile) and outFile ~= "") and outFile or nil
                meta.imageKind = realKind or (meta.imageFile and string_lower(string_match(meta.imageFile, "%.([^%.]+)$") or "jpg")) or "jpg"
                meta.isAnimated = (meta.imageKind == "gif")
                meta.imageMaterial = nil
                meta.imageFailed = nil
                meta._matRetries = nil

                if oldFile and meta.imageFile and oldFile ~= meta.imageFile then
                    pcall(file.Delete, "hotloader_icons/" .. oldFile)
                end

                TBH.Diag("[client] meta icon downloaded OK: " .. tostring(wsid) .. " -> " .. tostring(meta.imageFile or meta.preview_url) .. " (" .. tostring(meta.imageKind) .. ")")
                hook.Run("TBH.ClientListChanged")
                SaveMetaCache()
                return true
            end
            return false
        end

        local ScrapeForURL

        local function DownloadImage(imgURL, allowScrapeFallback)
            DownloadPreviewImage(wsid, imgURL, function(outFile, realKind)
                if AcceptImage(outFile, realKind) then return Done() end

                if allowScrapeFallback then
                    return ScrapeForURL()
                end

                if not metaRetried[wsid] then
                    metaRetried[wsid] = true
                    TBH.Diag("[client] meta icon download failed for " .. tostring(wsid) .. " - retrying in 5s")

                    timer.Simple(5, function()
                        DownloadPreviewImage(wsid, imgURL, function(outFile2, realKind2)
                            if not AcceptImage(outFile2, realKind2) then
                                MetaFail(wsid, "image download failed (after retry)")
                            end
                        end)
                    end)
                    return Done()
                end

                MetaFail(wsid, "image download failed")
                return Done()
            end)
        end

        ScrapeForURL = function()
            http.Fetch(TBH.WorkshopURL(wsid), function(body, _, _, code)
                if not isstring(body) or body == "" or (code and (code < 200 or code > 299)) then
                    MetaFail(wsid, "page fetch failed (HTTP " .. tostring(code) .. ")")
                    return Done()
                end

                local pageTitle = string_match(body, '<div class="workshopItemTitle">([^<]-)</div>')
                if isstring(pageTitle) and pageTitle ~= "" then
                    meta.title = string.Trim(pageTitle)
                end

                local author = string_match(body, '<div class="friendBlockContent">%s*([^<\n]+)')
                if isstring(author) and author ~= "" then
                    meta.author = string.Trim(author)
                end

                local reqs = ExtractRequiredFromHTML(body, wsid)
                if reqs then
                    meta.required = reqs
                end

                local scraped = string_match(body, 'property="og:image"[^>]-content="([^"]+)"')
                    or string_match(body, 'content="([^"]+)"[^>]-property="og:image"')
                    or string_match(body, 'name="twitter:image"[^>]-content="([^"]+)"')
                    or string_match(body, 'content="([^"]+)"[^>]-name="twitter:image"')
                    or string_match(body, 'og:image"%s+content="([^"]+)"')
                    or string_match(body, 'rel="image_src"[^>]-href="([^"]+)"')
                    or string_match(body, 'id="previewImageMain"[^>]-src="([^"]+)"')
                    or string_match(body, 'src="([^"]+)"[^>]-id="previewImageMain"')
                    or string_match(body, 'class="workshopItemPreviewImageMain"[^>]-src="([^"]+)"')
                    or string_match(body, 'id="previewImage"[^>]-src="([^"]+)"')
                    or string_match(body, 'src="([^"]+)"[^>]-id="previewImage"')
                    or string_match(body, "ShowEnlargedImagePreview%s*%(%s*'([^']+)'")
                    or string_match(body, '\\"preview_url\\":\\"([^"\\]+)\\"')
                    or string_match(body, '"preview_url":"([^"]+)"')
                    or string_match(body, 'https://images%.steamusercontent%.com/ugc/[^"\'\\%s<>]+')
                    or string_match(body, 'https://steamuserimages%-a%.akamaihd%.net/ugc/[^"\'\\%s<>]+')
                    or string_match(body, 'https://shared%.fastly%.steamusercontent%.com/[^"\'\\%s<>]+')
                    or string_match(body, 'https://shared%.fastly%.steamstatic%.com/ugc/[^"\'\\%s<>]+')
                    or string_match(body, 'https://shared%.akamai%.steamstatic%.com/[^"\'\\%s<>]+')
                    or string_match(body, 'https://shared%.akamaiusercontent%.net/ugc/[^"\'\\%s<>]+')
                    or string_match(body, 'https://cdn%.cloudflare%.steam%.com/ugc/[^"\'\\%s<>]+')

                scraped = CleanImgURL(scraped)

                if not isstring(scraped) or not string_match(scraped, "^https?://") then
                    MetaFail(wsid, "no preview URL on page")
                    return Done()
                end

                meta.preview_url = scraped
                return DownloadImage(scraped, false)
            end, function()
                MetaFail(wsid, "page fetch onFailed")
                return Done()
            end)
        end

        if isstring(meta.preview_url) and meta.preview_url ~= "" then
            return DownloadImage(meta.preview_url, true)
        end

        return ScrapeForURL()
    end)
end

function TBH.FetchAddonMeta(wsid)
    if not TBH.IsValidWSID(wsid) then return end

    local meta = TBH.Client.Meta[wsid]
    local recheck = meta and meta.fetched and meta.imageFile and not metaRefreshed[wsid]

    if meta and (meta.fetched or meta.imageFailed or meta.failed) and not recheck then return end
    if metaFetching[wsid] then return end

    metaFetching[wsid] = true
    if recheck then metaRefresh[wsid] = true end
    TBH.Client.Meta[wsid] = meta or {}

    metaQueue[#metaQueue + 1] = wsid
    MetaPump()
end

--------------------------------------------------------------------------------
-- Auto-hotload on Steam subscribe / addon enable
--------------------------------------------------------------------------------

TBH.SubWatch = TBH.SubWatch or { All = {}, Unmounted = {}, Downloading = {} }

do
    local addons = (engine and engine.GetAddons and engine.GetAddons()) or {}
    for i = 1, #addons do
        local addon = addons[i]
        local id = addon.wsid
        if id and id ~= "" then
            TBH.SubWatch.All[id] = true
            if not addon.mounted then
                TBH.SubWatch.Unmounted[id] = true
            end
        end
    end
end

function TBH.MarkWatched(wsid)
    TBH.SubWatch.All[wsid] = true
    TBH.SubWatch.Unmounted[wsid] = nil
end

hook.Add("GameContentChanged", "TBH.AutoSubscribe", function()
    local wantSubs   = TBH.CVarAutoSubscribe and TBH.CVarAutoSubscribe:GetBool()
    local wantEnable = TBH.CVarEnableAddons and TBH.CVarEnableAddons:GetBool()

    if not wantSubs and not wantEnable then return end

    timer.Simple(1, function()
        local wantSubsNow   = TBH.CVarAutoSubscribe and TBH.CVarAutoSubscribe:GetBool()
        local wantEnableNow = TBH.CVarEnableAddons and TBH.CVarEnableAddons:GetBool()

        if not wantSubsNow and not wantEnableNow then return end

        local addons = (engine and engine.GetAddons and engine.GetAddons()) or {}
        local fresh = {}

        for i = 1, #addons do
            local addon = addons[i]
            local id = addon.wsid

            if id and id ~= "" and TBH.IsValidWSID(id) then
                local mounted        = addon.mounted and true or false
                local known          = TBH.SubWatch.All[id]
                local knownUnmounted = TBH.SubWatch.Unmounted[id]
                local wasDownloading = TBH.SubWatch.Downloading[id]

                if wasDownloading and mounted then
                    TBH.SubWatch.Downloading[id] = nil
                    if wantSubsNow then fresh[#fresh + 1] = id end
                elseif not known then
                    if mounted then
                        if knownUnmounted then
                            if wantEnableNow then fresh[#fresh + 1] = id end
                        else
                            if wantSubsNow then fresh[#fresh + 1] = id end
                        end
                    else
                        TBH.SubWatch.Downloading[id] = true
                    end
                elseif knownUnmounted and mounted then
                    if wantEnableNow then fresh[#fresh + 1] = id end
                end

                TBH.SubWatch.All[id] = true
                if mounted then
                    TBH.SubWatch.Unmounted[id] = nil
                else
                    TBH.SubWatch.Unmounted[id] = true
                end
            end
        end

        local count = math.min(#fresh, 5)
        for i = 1, count do
            local wsid = fresh[i]
            TBH.NotifyLocally("New addon detected (subscribe/enable) - requesting hotload...", 0)
            TBH.RequestHotload(wsid, "")
        end
    end)
end)
