-- Client UI theme engine, fonts, cached icons, background picker, Dupes/Saves tab repair,
-- welcome hint toasts, client commands, and TBH.ClientStartup().

if not CLIENT then return end

local string_find  = string.find
local string_match = string.match
local string_gsub  = string.gsub
local string_lower = string.lower

--------------------------------------------------------------------------------
-- Fonts & Cached UI Icons
--------------------------------------------------------------------------------

surface.CreateFont("TBH.Hero",   { font = "Roboto Bk", size = 34, weight = 900, extended = true })
surface.CreateFont("TBH.Header", { font = "Roboto Bk", size = 20, weight = 900, extended = true })
surface.CreateFont("TBH.Body",   { font = "Roboto",    size = 15, weight = 500, extended = true })
surface.CreateFont("TBH.Small",  { font = "Roboto",    size = 13, weight = 400, extended = true })
surface.CreateFont("TBH.Mono",   { font = "Roboto",    size = 13, weight = 500, extended = true })
surface.CreateFont("TBH.Status", { font = "Roboto",    size = 14, weight = 400, extended = true })

TBH.IconCache = TBH.IconCache or {}

function TBH.GetIcon(path)
    if not isstring(path) or path == "" then return nil end
    local cached = TBH.IconCache[path]
    if cached ~= nil then
        return cached ~= false and cached or nil
    end

    local ok, mat = pcall(Material, path)
    if ok and mat and not mat:IsError() then
        TBH.IconCache[path] = mat
        return mat
    end

    TBH.IconCache[path] = false
    return nil
end

--------------------------------------------------------------------------------
-- Theme accent & background loader
--------------------------------------------------------------------------------

TBH.Theme = TBH.Theme or {
    bgMaterial = nil,
    bgPath     = "",
}

local function BgImageCandidates(raw)
    local out = {}
    local function add(p)
        if isstring(p) and p ~= "" then out[#out + 1] = p end
    end

    local norm = string_gsub(raw, "\\", "/")
    add(norm)

    if not string_match(norm, "^%.%./") then
        local stripped = string_gsub(norm, "^/", "")
        stripped = string_gsub(stripped, "^data/", "")
        if file.Exists(stripped, "DATA") then
            add("../data/" .. stripped)
        end
        local matrel = string_gsub(stripped, "^materials/", "")
        if matrel ~= stripped then
            add(matrel)
        end
        local low = string_lower(stripped)
        if string_match(low, "%.png$") or string_match(low, "%.jpg$") or string_match(low, "%.jpeg$") then
            add("../data/" .. stripped)
        end
    end

    local seen, uniq = {}, {}
    for i = 1, #out do
        if not seen[out[i]] then
            seen[out[i]] = true
            uniq[#uniq + 1] = out[i]
        end
    end
    return uniq
end

function TBH.LoadThemeBackground(force)
    local raw = ""
    if TBH.CVarThemeBgImage then raw = TBH.CVarThemeBgImage:GetString() or "" end
    raw = string.Trim(raw)

    if not force and raw == TBH.Theme.bgPath then return end

    TBH.Theme.bgPath = raw
    TBH.Theme.bgMaterial = nil

    if raw == "" then return end

    local candidates = BgImageCandidates(raw)

    for i = 1, #candidates do
        local ok, mat = pcall(Material, candidates[i], "ignorez")
        if ok and mat and not mat:IsError() then
            TBH.Theme.bgMaterial = mat
            TBH.Verbose("Background image loaded via '" .. candidates[i] .. "'")
            return true
        end
    end

    TBH.LogError("Theme background image FAILED to load: '" .. raw .. "' - tried: " .. table.concat(candidates, ", "))
    if TBH.NotifyLocally then
        TBH.NotifyLocally("Background image failed to load (see console for the paths tried)", 2, 8)
    end
    return false
end

function TBH.LoadTheme()
    TBH.Verbose("LoadTheme() called")

    if TBH.CVarThemeAccentR and TBH.CVarThemeAccentG and TBH.CVarThemeAccentB then
        local r = math.Clamp(tonumber(TBH.CVarThemeAccentR:GetString()) or 94, 0, 255)
        local g = math.Clamp(tonumber(TBH.CVarThemeAccentG:GetString()) or 168, 0, 255)
        local b = math.Clamp(tonumber(TBH.CVarThemeAccentB:GetString()) or 62, 0, 255)

        TBH.Colors.accent = Color(r, g, b)
        TBH.Colors.dim    = Color(math.floor(r * 0.35), math.floor(g * 0.35), math.floor(b * 0.35))

        local function lighten(c) return math.min(255, math.floor(c * 1.4)) end
        TBH.Colors.tag = Color(lighten(r), lighten(g), lighten(b))
        TBH.Colors.ok  = TBH.Colors.tag

        TBH.Verbose(string.format("LoadTheme accent = (%d, %d, %d)", r, g, b))
    end

    TBH.LoadThemeBackground(false)
end

function TBH.QueueThemeReload()
    timer.Create("TBH.ThemeReload", 0.08, 1, function()
        pcall(function()
            TBH.LoadTheme()
            hook.Run("TBH.ClientListChanged")
            if TBH.ApplyBrowserTheme then TBH.ApplyBrowserTheme() end
        end)
    end)
end

local function HookThemeConvar(name)
    local ok, err = pcall(cvars.AddChangeCallback, name, function()
        TBH.QueueThemeReload()
    end, "TBH.ThemeWatch." .. name)

    if not ok and TBH and TBH.LogError then
        TBH.LogError("Theme convar hook failed for " .. tostring(name) .. ": " .. tostring(err))
    end
end

timer.Simple(0.1, function()
    HookThemeConvar("hotloader_theme_accent_r")
    HookThemeConvar("hotloader_theme_accent_g")
    HookThemeConvar("hotloader_theme_accent_b")
    HookThemeConvar("hotloader_theme_bg")
    HookThemeConvar("hotloader_theme_alpha")
    HookThemeConvar("hotloader_verbose_log")
end)

concommand.Add("hotloader_reload_theme", function()
    TBH.LoadTheme()
    hook.Run("TBH.ClientListChanged")
    if TBH.ApplyBrowserTheme then TBH.ApplyBrowserTheme() end
    TBH.Msg("Theme reloaded.")
end)

--------------------------------------------------------------------------------
-- Background image picker (garrysmod/data)
--------------------------------------------------------------------------------

function TBH.OpenBgImagePicker(onPick)
    if IsValid(TBH.BgPickerFrame) then
        TBH.BgPickerFrame:Remove()
    end

    local frame = vgui.Create("DFrame")
    TBH.BgPickerFrame = frame
    frame:SetTitle("Pick a background image (garrysmod/data)")
    frame:SetSize(700, 480)
    frame:Center()
    frame:MakePopup()
    frame:SetDeleteOnClose(true)

    local ok, err = pcall(function()
        local currentFolder = ""
        local selectedPath = nil
        local previewMat = nil

        local pathLabel = vgui.Create("DLabel", frame)
        pathLabel:Dock(TOP)
        pathLabel:SetTall(20)
        pathLabel:DockMargin(0, 0, 0, 4)

        local bottom = vgui.Create("DPanel", frame)
        bottom:Dock(BOTTOM)
        bottom:SetTall(32)
        bottom:DockMargin(0, 6, 0, 0)
        bottom.Paint = nil

        local preview = vgui.Create("DPanel", frame)
        preview:Dock(RIGHT)
        preview:SetWide(240)
        preview:DockMargin(6, 0, 0, 0)
        preview.Paint = function(_, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel)
            if previewMat then
                surface.SetDrawColor(255, 255, 255, 255)
                surface.SetMaterial(previewMat)
                surface.DrawTexturedRect(4, 4, w - 8, h - 8)
            else
                draw.SimpleText("select an image", "TBH.Small", w / 2, h / 2, TBH.Colors.textdim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
        end

        local list = vgui.Create("DListView", frame)
        list:Dock(FILL)
        list:SetMultiSelect(false)
        list:AddColumn("Name")
        local typeCol = list:AddColumn("Type")
        typeCol:SetFixedWidth(70)

        local function IsImageName(name)
            local low = string_lower(name or "")
            return string_match(low, "%.png$") ~= nil
                or string_match(low, "%.jpg$") ~= nil
                or string_match(low, "%.jpeg$") ~= nil
        end

        local function SetPreview(path)
            previewMat = nil
            if not path then return end
            local okM, mat = pcall(Material, "../data/" .. path)
            if okM and mat and not mat:IsError() then
                previewMat = mat
            end
        end

        local Populate

        local function OpenFolder(folder)
            currentFolder = folder or ""
            selectedPath = nil
            previewMat = nil
            Populate()
        end

        function Populate()
            list:Clear()
            pathLabel:SetText("  garrysmod/data/" .. currentFolder)

            local base = (currentFolder == "") and "" or (currentFolder .. "/")

            if currentFolder ~= "" then
                local up = list:AddLine("[ .. up ]", "")
                up.TBHUp = true
            end

            local files, dirs = file.Find(base .. "*", "DATA", "nameasc")

            for _, d in ipairs(dirs or {}) do
                local line = list:AddLine("[ " .. d .. " ]", "folder")
                line.TBHDir = base .. d
            end

            local count = 0
            for _, f in ipairs(files or {}) do
                if IsImageName(f) then
                    local line = list:AddLine(f, string.upper(string_match(f, "%.(%w+)$") or ""))
                    line.TBHFile = base .. f
                    count = count + 1
                end
            end

            if count == 0 and #(dirs or {}) == 0 and currentFolder == "" then
                list:AddLine("(no .png / .jpg files in garrysmod/data yet)", "")
            end
        end

        local function Activate(line)
            if not IsValid(line) then return end

            if line.TBHUp then
                local parent = string_match(currentFolder, "^(.*)/[^/]+$") or ""
                OpenFolder(parent)
            elseif line.TBHDir then
                OpenFolder(line.TBHDir)
            elseif line.TBHFile then
                if isfunction(onPick) then onPick(line.TBHFile) end
                if IsValid(frame) then frame:Close() end
            end
        end

        list.OnRowSelected = function(_, _, line)
            if line.TBHFile then
                selectedPath = line.TBHFile
                SetPreview(selectedPath)
            else
                selectedPath = nil
                previewMat = nil
            end
        end

        list.DoDoubleClick = function(_, _, line)
            Activate(line)
        end

        local selectBtn = vgui.Create("DButton", bottom)
        selectBtn:Dock(RIGHT)
        selectBtn:SetWide(120)
        selectBtn:DockMargin(6, 0, 0, 0)
        selectBtn:SetText("Select image")
        selectBtn.DoClick = function()
            if selectedPath then
                if isfunction(onPick) then onPick(selectedPath) end
                if IsValid(frame) then frame:Close() end
            else
                TBH.NotifyLocally("Click an image in the list first (double-click opens folders).", 3, 5)
            end
        end

        local cancelBtn = vgui.Create("DButton", bottom)
        cancelBtn:Dock(RIGHT)
        cancelBtn:SetWide(90)
        cancelBtn:SetText("Cancel")
        cancelBtn.DoClick = function()
            if IsValid(frame) then frame:Close() end
        end

        Populate()
    end)

    if not ok then
        TBH.LogError("Image file browser failed to open: " .. tostring(err))
        if IsValid(frame) then frame:Remove() end
        TBH.NotifyLocally("File browser unavailable on this client - type the image path manually (e.g. mybg.png).", 3, 8)
    end
end

--------------------------------------------------------------------------------
-- Dupes / Saves tab repair after spawnmenu_reload
--------------------------------------------------------------------------------

local function FindHTMLPanels(panel, out, depth)
    if not IsValid(panel) or depth > 12 then return end

    if panel.GetClassName and panel:GetClassName() == "DHTML" then
        out[#out + 1] = panel
    end

    for _, child in ipairs(panel:GetChildren()) do
        FindHTMLPanels(child, out, depth + 1)
    end
end

function TBH.RepairSpawnTabs()
    local sm = TBH.GetSpawnMenuPanel and TBH.GetSpawnMenuPanel()
    if not (IsValid(sm) and IsValid(sm.CreateMenu)) then return 0 end

    local fixed = 0
    local okItems, items = pcall(sm.CreateMenu.GetItems, sm.CreateMenu)
    if not okItems or not istable(items) then return 0 end

    for _, item in ipairs(items) do
        local name = ""
        if IsValid(item.Tab) and item.Tab.GetText then
            name = string_lower(tostring(item.Tab:GetText() or ""))
        end

        if string_find(name, "dupe", 1, true) or string_find(name, "save", 1, true) then
            local htmls = {}
            FindHTMLPanels(item.Panel, htmls, 0)
            for _, html in ipairs(htmls) do
                if pcall(function() html:Refresh() end) then fixed = fixed + 1 end
            end
        end
    end

    return fixed
end

hook.Add("SpawnMenuCreated", "TBH.RepairTabs", function()
    if not TBH.RepairTabsAfterReload then return end
    TBH.RepairTabsAfterReload = false

    timer.Simple(2, function()
        local n = TBH.RepairSpawnTabs()
        TBH.Diag("repaired " .. n .. " dupes/saves page(s) after the spawnmenu reload")
    end)
end)

concommand.Add("hotloader_fix_tabs", function()
    local n = TBH.RepairSpawnTabs()
    TBH.Msg("Reloaded " .. n .. " Dupes/Saves page(s). Open the spawnmenu and check the Save buttons.")
end)

--------------------------------------------------------------------------------
-- Server handshake
--------------------------------------------------------------------------------

TBH.ServerInfo = TBH.ServerInfo or nil

TBH.Net:Receive("info", function()
    TBH.ServerInfo = {
        permission   = net.ReadUInt(8),
        requirements = net.ReadBool(),
        module       = net.ReadBool(),
        mounted      = net.ReadUInt(16),
        version      = net.ReadString(),
        batchDelay   = net.ReadUInt(8),
        unmount      = net.ReadBool(),
    }
    hook.Run("TBH.ClientListChanged")
end)

--------------------------------------------------------------------------------
-- Client console commands
--------------------------------------------------------------------------------

concommand.Add("hotloader_list", function()
    local known = TBH.Client.Known or {}
    local count = 0

    MsgC(TBH.Colors.tag, "\n[Hotloader] session addons:\n")

    for wsid, data in pairs(known) do
        count = count + 1
        local mounted = TBH.Client.Mounted and TBH.Client.Mounted[wsid]
        local state = "not synced"
        if istable(mounted) then
            state = mounted.unloaded and "unloaded" or ("mounted, " .. tostring(mounted.files or 0) .. " files")
        end
        MsgC(TBH.Colors.textdim, "  ", TBH.Colors.text, wsid, TBH.Colors.textdim, " - " .. (data.title or "?") .. " (" .. state .. ")\n")
    end

    if count == 0 then
        MsgC(TBH.Colors.textdim, "  nothing yet\n")
    end

    MsgC(TBH.Colors.tag, "\n")
end)

concommand.Add("hotloader_resync", function()
    TBH.Net:Start("resync")
    net.SendToServer()
    TBH.NotifyLocally("Requesting the addon list from the server...", 0)
end)

concommand.Add("hotloader_hotload", function(_, _, args)
    local input = args and args[1]
    if not input or input == "" then
        TBH.NotifyLocally("Usage: hotloader_hotload <workshop id or url>", 3)
        return
    end
    TBH.RequestHotload(input, "")
end)

--------------------------------------------------------------------------------
-- Welcome hints (accent-colored toast stack)
--------------------------------------------------------------------------------

local HINTS = {
    "Welcome to Hotloader V." .. TBH.Version .. "! Press Q - the 'Hotloader' and 'Installed Addons' tabs are in the top tab row (next to Saves).",
    "ULib / ULX support is built in: hotloading ULib and ULX preserves existing hook priorities and executes ulib/modules, ulx/modules, and XGUI modules safely.",
    "SERVER OWNERS: on a DEDICATED server gmsv_workshop must be installed for hotloading. Listen servers and singleplayer do NOT need it.",
    "NEW: Use BATCH IMPORT next to + PIN to paste multiple Workshop URLs or IDs at once, or save/load named Session Profiles.",
    "Right-click any session addon and pick 'Inspect Bundle...' to inspect registered entities, weapons, hooks, timers, and init errors.",
    "Subscribe to a Workshop addon in the Steam overlay and it hotloads automatically (hotloader_autosubscribe).",
    "PIN your favorite addons with the star button on their row - pins are saved to data/hotloader_favorites.json and survive restarts.",
    "Utilities > Hotloader > Settings & Info lets you customize the accent color, background image, and inspect live ULib/ULX hook status.",
}

TBH.HintToasts = TBH.HintToasts or {}

function TBH.LayoutHintToasts()
    for i = #TBH.HintToasts, 1, -1 do
        if not IsValid(TBH.HintToasts[i]) then
            table.remove(TBH.HintToasts, i)
        end
    end

    while #TBH.HintToasts > 6 do
        local old = table.remove(TBH.HintToasts, 1)
        if IsValid(old) then old:Remove() end
    end

    local x = math.max(8, ScrW() - 368)
    local y = ScrH() - 20

    for i = #TBH.HintToasts, 1, -1 do
        local t = TBH.HintToasts[i]
        y = y - t:GetTall() - 6
        t:SetPos(x, y)
    end
end

function TBH.ShowHint(text)
    if not isstring(text) or text == "" then return end

    local ok, err = pcall(function()
        local esc = string_gsub(text, "&", "&amp;")
        esc = string_gsub(esc, "<", "&lt;")
        esc = string_gsub(esc, ">", "&gt;")

        local mp = markup.Parse("<font=TBH.Body>" .. esc .. "</font>", 328)

        local toast = vgui.Create("DPanel")
        toast:SetSize(360, mp:GetHeight() + 40)
        toast:SetAlpha(0)
        toast.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
            draw.RoundedBoxEx(6, 0, 0, 5, h, TBH.Colors.accent, true, false, true, false)
            draw.SimpleText("HOTLOADER", "TBH.Small", 16, 9, TBH.Colors.tag)
            mp:Draw(16, 27)
        end

        local life = 8
        toast:AlphaTo(255, 0.25, 0, nil)
        toast:AlphaTo(0, 0.5, life - 0.5, function()
            if IsValid(toast) then toast:Remove() end
        end)

        function toast:OnRemove()
            TBH.LayoutHintToasts()
        end

        TBH.HintToasts[#TBH.HintToasts + 1] = toast
        TBH.LayoutHintToasts()
    end)

    if not ok then
        TBH.LogError("Hint toast failed: " .. tostring(err))
        notification.AddLegacy("[Hotloader] " .. text, NOTIFY_GENERIC, 8)
    end
end

concommand.Add("hotloader_give_hints", function()
    for i = 1, #HINTS do
        timer.Simple((i - 1) * 0.25, function()
            TBH.ShowHint(HINTS[i])
        end)
    end
end)

--------------------------------------------------------------------------------
-- Client startup entrypoint (called by lua/autorun/hotloader_init.lua)
--------------------------------------------------------------------------------

function TBH.ClientStartup()
    if TBH.ClientStarted then return end
    TBH.ClientStarted = true

    timer.Simple(0.2, TBH.LoadTheme)

    timer.Simple(5, function()
        TBH.Net:Start("hello")
        net.SendToServer()
    end)

    if TBH.CVarHints and TBH.CVarHints:GetBool() then
        local schedule = { 8, 16, 24, 32, 40, 50, 60, 70 }
        for i = 1, #HINTS do
            local delay = schedule[i] or (8 + i * 9)
            timer.Simple(delay, function()
                if TBH.CVarHints and TBH.CVarHints:GetBool() then
                    surface.PlaySound("buttons/button15.wav")
                    TBH.ShowHint(HINTS[i])
                end
            end)
        end
    end

    timer.Simple(6, function()
        MsgC(TBH.Colors.tag, "\n[Hotloader] v" .. TBH.Version .. " loaded (CLIENT)\n")
        MsgC(TBH.Colors.text, "[Hotloader] Q -> 'Hotloader' + 'Installed Addons' tabs | hotloader_browser | hotloader_hotload <id> | hotloader_menu | hotloader_ulib_status | hotloader_stats\n\n")
    end)
end
