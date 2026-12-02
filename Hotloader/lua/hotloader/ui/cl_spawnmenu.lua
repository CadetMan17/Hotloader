-- Spawnmenu UI: Hotloader tab, Batch URL/ID Importer, Session Profiles & Exporter,
-- Bundle Inspector modal, Installed Addons card grid, Utilities settings (with live
-- ULib/ULX compatibility controls), and hotloader_menu / hotloader_pin_debug commands.

if not CLIENT then return end

local string_find  = string.find
local string_sub   = string.sub
local string_lower = string.lower
local string_gsub  = string.gsub
local string_upper = string.upper

--------------------------------------------------------------------------------
-- Animated GIF / WebP thumbnail helper (strictly viewport + cap limited)
--------------------------------------------------------------------------------

TBH.ActiveHTMLThumbs = TBH.ActiveHTMLThumbs or {}
local MAX_ACTIVE_HTML_THUMBS = 12
local HTML_THUMB_MAX_INLINE_BYTES = 160 * 1024
local HTML_THUMB_FALLBACK_MAX_BYTES = 1536 * 1024

local function EscapeHTMLAttr(str)
    str = tostring(str or "")
    str = string_gsub(str, "&", "&amp;")
    str = string_gsub(str, '"', "&quot;")
    str = string_gsub(str, "<", "&lt;")
    str = string_gsub(str, ">", "&gt;")
    return str
end

local function CountActiveHTMLThumbs()
    local n = 0
    for pnl in pairs(TBH.ActiveHTMLThumbs) do
        if IsValid(pnl) then
            n = n + 1
        else
            TBH.ActiveHTMLThumbs[pnl] = nil
        end
    end
    return n
end

local function IsThumbVisibleInViewport(thumb, scrollPanel)
    if not IsValid(thumb) then return false end

    local cur = thumb
    while IsValid(cur) do
        if not cur:IsVisible() then return false end
        cur = cur:GetParent()
    end

    local tw, th = thumb:GetSize()
    if tw <= 2 or th <= 2 then return false end

    local tx, ty = thumb:LocalToScreen(0, 0)
    if tx + tw < -16 or tx > ScrW() + 16 or ty + th < -16 or ty > ScrH() + 16 then
        return false
    end

    if IsValid(scrollPanel) then
        local sx, sy = scrollPanel:LocalToScreen(0, 0)
        local sw, sh = scrollPanel:GetSize()
        if sw > 2 and sh > 2 then
            if ty + th < sy - 16 or ty > sy + sh + 16 or tx + tw < sx - 16 or tx > sx + sw + 16 then
                return false
            end
        end
    end

    return true
end

function TBH.AttachAnimatedThumb(thumb, wsid, opts)
    if not IsValid(thumb) or not TBH.IsValidWSID(wsid) then return end
    opts = opts or {}

    local leftInset = tonumber(opts.leftInset) or 0
    local scrollPanel = opts.scroll
    local nextCheck = 0
    local loadedKey = nil

    local function ReleaseHTML()
        if IsValid(thumb._tbhHTML) then
            TBH.ActiveHTMLThumbs[thumb._tbhHTML] = nil
            thumb._tbhHTML:Remove()
        end
        thumb._tbhHTML = nil
        loadedKey = nil
    end

    local oldThink = thumb.Think
    thumb.Think = function(selfThumb)
        if oldThink then oldThink(selfThumb) end

        local now = CurTime()
        if now < nextCheck then return end
        nextCheck = now + 0.2

        local info = TBH.GetAddonPreviewInfo and TBH.GetAddonPreviewInfo(wsid) or nil
        if not (info and info.isHTML) then
            if IsValid(selfThumb._tbhHTML) then ReleaseHTML() end
            return
        end

        local visible = IsThumbVisibleInViewport(selfThumb, scrollPanel)
        if not visible then
            if IsValid(selfThumb._tbhHTML) then ReleaseHTML() end
            return
        end

        local w, h = selfThumb:GetSize()
        if w <= leftInset + 2 or h <= 2 then return end

        local sourceKey = tostring(info.imageKind or "gif") .. "|" .. tostring(info.imageFile or "") .. "|" .. tostring(info.previewURL or "")
        if IsValid(selfThumb._tbhHTML) then
            selfThumb._tbhHTML:SetPos(leftInset, 0)
            selfThumb._tbhHTML:SetSize(w - leftInset, h)
            if loadedKey == sourceKey then return end
        else
            if CountActiveHTMLThumbs() >= MAX_ACTIVE_HTML_THUMBS then return end

            local dhtml = vgui.Create("DHTML", selfThumb)
            dhtml:SetPos(leftInset, 0)
            dhtml:SetSize(w - leftInset, h)
            dhtml:SetMouseInputEnabled(false)
            dhtml:SetKeyboardInputEnabled(false)
            dhtml:SetAllowLua(false)
            dhtml:SetPaintBackgroundEnabled(false)
            dhtml:SetScrollbars(false)
            selfThumb._tbhHTML = dhtml
            TBH.ActiveHTMLThumbs[dhtml] = true
        end

        local hasURL = isstring(info.previewURL) and info.previewURL ~= ""
        local src = nil

        if isstring(info.imageFile) and info.imageFile ~= "" then
            local raw = file.Read("hotloader_icons/" .. info.imageFile, "DATA")
            local limit = hasURL and HTML_THUMB_MAX_INLINE_BYTES or HTML_THUMB_FALLBACK_MAX_BYTES
            if isstring(raw) and #raw > 16 and #raw <= limit and util.Base64Encode then
                local b64 = string_gsub(util.Base64Encode(raw, true) or "", "[%r%n%s]", "")
                if b64 ~= "" then
                    local mime = (info.imageKind == "webp") and "image/webp" or "image/gif"
                    src = "data:" .. mime .. ";base64," .. b64
                end
            end
        end

        if not src and hasURL then
            src = EscapeHTMLAttr(info.previewURL)
        end

        if src and IsValid(selfThumb._tbhHTML) then
            loadedKey = sourceKey
            selfThumb._tbhHTML:SetHTML(
                '<!DOCTYPE html><html><head><style>' ..
                'html,body{margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#101411;}' ..
                'img{width:100%;height:100%;object-fit:cover;display:block;}' ..
                '</style></head><body><img src="' .. src .. '"></body></html>'
            )
        else
            ReleaseHTML()
        end
    end

    local oldRemove = thumb.OnRemove
    thumb.OnRemove = function(selfThumb)
        ReleaseHTML()
        if oldRemove then oldRemove(selfThumb) end
    end
end

--------------------------------------------------------------------------------
-- Batch URL / ID Importer Modal
--------------------------------------------------------------------------------

function TBH.OpenBatchImporterModal()
    if IsValid(TBH.BatchImportFrame) then
        TBH.BatchImportFrame:MakePopup()
        TBH.BatchImportFrame:RequestFocus()
        return
    end

    local frame = vgui.Create("DFrame")
    TBH.BatchImportFrame = frame
    frame:SetTitle("  Batch URL / Workshop ID Importer")
    frame:SetSize(math.min(ScrW() - 60, 560), math.min(ScrH() - 60, 420))
    frame:Center()
    frame:MakePopup()
    frame:SetSizable(true)
    frame:SetDeleteOnClose(true)
    frame.Paint = function(_, w, h)
        draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bg)
        draw.RoundedBoxEx(6, 0, 0, w, 24, TBH.Colors.bgPanel, true, true, false, false)
    end

    local hdr = vgui.Create("DPanel", frame)
    hdr:Dock(TOP)
    hdr:SetTall(44)
    hdr:DockMargin(4, 4, 4, 6)
    hdr.Paint = function(_, w, h)
        draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
        draw.RoundedBoxEx(6, 0, 0, 5, h, TBH.Colors.accent, true, false, true, false)
        draw.SimpleText("Paste Workshop URLs, Collection links, or numeric IDs (one per line or space/comma separated).",
            "TBH.Small", 14, 14, TBH.Colors.text, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
        draw.SimpleText("Large batches are automatically chunked into 25-addon waves.",
            "TBH.Small", 14, 31, TBH.Colors.textdim, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
    end

    local countBar = vgui.Create("DPanel", frame)
    countBar:Dock(BOTTOM)
    countBar:SetTall(36)
    countBar:DockMargin(4, 6, 4, 4)
    countBar.Paint = nil

    local entry = vgui.Create("DTextEntry", frame)
    entry:Dock(FILL)
    entry:DockMargin(4, 0, 4, 0)
    entry:SetMultiline(true)
    entry:SetEnterAllowed(true)
    entry:SetFont("TBH.Mono")
    entry:SetPlaceholderText("https://steamcommunity.com/sharedfiles/filedetails/?id=123456789\n987654321, 192837465")
    entry.Paint = function(e, w, h)
        draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
        e:DrawTextEntryText(TBH.Colors.text, TBH.Colors.accent, TBH.Colors.tag)
    end

    local detectedCount = 0
    entry.OnChange = function(s)
        detectedCount = #TBH.ExtractWSIDs(s:GetText() or "")
    end

    local statusLbl = vgui.Create("DPanel", countBar)
    statusLbl:Dock(FILL)
    statusLbl.Paint = function(_, w, h)
        local txt = detectedCount > 0
            and (detectedCount .. " unique Workshop ID(s) detected")
            or "Waiting for valid IDs or URLs..."
        local col = detectedCount > 0 and TBH.Colors.tag or TBH.Colors.textdim
        draw.SimpleText(txt, "TBH.Small", 4, h / 2, col, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
    end

    local cancelBtn = vgui.Create("DButton", countBar)
    cancelBtn:Dock(RIGHT)
    cancelBtn:SetWide(80)
    cancelBtn:DockMargin(6, 2, 0, 2)
    cancelBtn:SetText("Cancel")
    cancelBtn:SetFont("TBH.Small")
    cancelBtn:SetColor(TBH.Colors.text)
    cancelBtn.Paint = function(b, w, h)
        draw.RoundedBox(4, 0, 0, w, h, b:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bgPanel)
    end
    cancelBtn.DoClick = function()
        if IsValid(frame) then frame:Close() end
    end

    local pinBtn = vgui.Create("DButton", countBar)
    pinBtn:Dock(RIGHT)
    pinBtn:SetWide(104)
    pinBtn:DockMargin(6, 2, 0, 2)
    pinBtn:SetText("PIN ALL")
    pinBtn:SetFont("TBH.Small")
    pinBtn:SetColor(TBH.Colors.text)
    pinBtn.Paint = function(b, w, h)
        draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
        if b:IsHovered() then draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline) end
    end
    pinBtn.DoClick = function()
        local n = TBH.ImportBatchWSIDs(entry:GetText() or "", true)
        if n > 0 and IsValid(frame) then frame:Close() end
    end

    local hotBtn = vgui.Create("DButton", countBar)
    hotBtn:Dock(RIGHT)
    hotBtn:SetWide(138)
    hotBtn:DockMargin(6, 2, 0, 2)
    hotBtn:SetText("HOTLOAD BATCH")
    hotBtn:SetFont("TBH.Small")
    hotBtn:SetColor(Color(14, 26, 12))
    hotBtn.Paint = function(b, w, h)
        draw.RoundedBox(4, 0, 0, w, h, b:IsHovered() and TBH.Colors.tag or TBH.Colors.accent)
    end
    hotBtn.DoClick = function()
        local n = TBH.ImportBatchWSIDs(entry:GetText() or "", false)
        if n > 0 and IsValid(frame) then frame:Close() end
    end
end

--------------------------------------------------------------------------------
-- Bundle Inspector Modal
--------------------------------------------------------------------------------

function TBH.OpenBundleInspector(wsid, title)
    local mounted = TBH.Client.Mounted and TBH.Client.Mounted[wsid]
    local bundle = istable(mounted) and mounted.bundle or nil
    if not istable(bundle) or not isfunction(bundle.GetStats) then
        TBH.NotifyLocally("No live client bundle found for " .. tostring(title or wsid) .. ".", 3)
        return
    end

    local st = bundle:GetStats()
    local frame = vgui.Create("DFrame")
    frame:SetTitle("  Bundle Inspector - " .. tostring(st.name or title or wsid))
    frame:SetSize(math.min(ScrW() - 60, 620), math.min(ScrH() - 60, 520))
    frame:Center()
    frame:MakePopup()
    frame:SetSizable(true)
    frame:SetDeleteOnClose(true)
    frame.Paint = function(_, w, h)
        draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bg)
        draw.RoundedBoxEx(6, 0, 0, w, 24, TBH.Colors.bgPanel, true, true, false, false)
    end

    local tags = {}
    if st.isULib then tags[#tags + 1] = "ULib" end
    if st.isULX then tags[#tags + 1] = "ULX" end
    if st.unloaded then tags[#tags + 1] = "UNLOADED" end
    local tagStr = #tags > 0 and ("  [" .. table.concat(tags, ", ") .. "]") or ""

    local lines = {
        "Addon:          " .. tostring(st.name) .. tagStr,
        "Workshop ID:    " .. tostring(st.wsid or wsid),
        "Bundle ID:      #" .. tostring(st.id),
        "Init Duration:  " .. string.format("%.3fs (%d steps, %d pump resumes)", st.initDuration or 0, st.steps or 0, st.resumes or 0),
        "",
        "Files Mounted:  lua=" .. tostring(st.info.lua or 0)
            .. ", models=" .. tostring(st.info.models or 0)
            .. ", materials=" .. tostring(st.info.materials or 0)
            .. ", sound=" .. tostring(st.info.sound or 0),
        "",
        "Runtime Registrations:",
        "  Hooks:        " .. tostring(st.hooks or 0),
        "  Timers:       " .. tostring(st.timers or 0),
        "  ConCommands:  " .. tostring(st.concommands or 0),
        "  Net Hooks:    " .. tostring(st.nets or 0),
        "  Entities:     " .. tostring(st.entities or 0),
        "  Weapons:      " .. tostring(st.weapons or 0),
        "  Effects:      " .. tostring(st.effects or 0),
        "  VGUI Panels:  " .. tostring(st.vgui or 0),
        "  STOOLs:       " .. tostring(st.tools or 0),
        "",
        "Lua Errors (" .. tostring(st.errors or 0) .. "):",
    }

    if istable(st.errorList) and #st.errorList > 0 then
        for i = 1, #st.errorList do
            lines[#lines + 1] = "  " .. i .. ") " .. tostring(st.errorList[i])
        end
    else
        lines[#lines + 1] = "  (none)"
    end

    local reportText = table.concat(lines, "\n")

    local footer = vgui.Create("DPanel", frame)
    footer:Dock(BOTTOM)
    footer:SetTall(34)
    footer:DockMargin(4, 6, 4, 4)
    footer.Paint = nil

    local closeBtn = vgui.Create("DButton", footer)
    closeBtn:Dock(RIGHT)
    closeBtn:SetWide(84)
    closeBtn:DockMargin(6, 2, 0, 2)
    closeBtn:SetText("Close")
    closeBtn:SetFont("TBH.Small")
    closeBtn:SetColor(TBH.Colors.text)
    closeBtn.Paint = function(b, w, h)
        draw.RoundedBox(4, 0, 0, w, h, b:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bgPanel)
    end
    closeBtn.DoClick = function()
        if IsValid(frame) then frame:Close() end
    end

    local copyBtn = vgui.Create("DButton", footer)
    copyBtn:Dock(RIGHT)
    copyBtn:SetWide(130)
    copyBtn:DockMargin(6, 2, 0, 2)
    copyBtn:SetText("COPY REPORT")
    copyBtn:SetFont("TBH.Small")
    copyBtn:SetColor(Color(14, 26, 12))
    copyBtn.Paint = function(b, w, h)
        draw.RoundedBox(4, 0, 0, w, h, b:IsHovered() and TBH.Colors.tag or TBH.Colors.accent)
    end
    copyBtn.DoClick = function()
        SetClipboardText(reportText)
        TBH.NotifyLocally("Bundle Inspector report copied to clipboard.", 1)
    end

    local box = vgui.Create("DTextEntry", frame)
    box:Dock(FILL)
    box:DockMargin(4, 4, 4, 0)
    box:SetMultiline(true)
    box:SetEditable(false)
    box:SetFont("TBH.Mono")
    box:SetText(reportText)
    box.Paint = function(e, w, h)
        draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
        e:DrawTextEntryText(TBH.Colors.text, TBH.Colors.accent, TBH.Colors.tag)
    end
end

--------------------------------------------------------------------------------
-- Main Hotloader Menu Page (Spawnmenu tab & hotloader_menu window)
--------------------------------------------------------------------------------

do
    local PageCount = 0
    local PANEL = {}

    function PANEL:Init()
        PageCount = PageCount + 1
        self.PageID = PageCount
        self.SessionQuery = ""
        self.ShowAllSession = false
        self.RefreshHook = "TBH.MenuPage" .. self.PageID

        self.Paint = function(_, w, h)
            draw.RoundedBox(0, 0, 0, w, h, TBH.Colors.bg)

            if TBH.Theme and TBH.Theme.bgMaterial then
                local alpha = 255
                if TBH.CVarThemeAlpha then
                    alpha = math.Clamp(TBH.CVarThemeAlpha:GetInt() or 100, 0, 255)
                end

                surface.SetMaterial(TBH.Theme.bgMaterial)
                surface.SetDrawColor(255, 255, 255, alpha)
                surface.DrawTexturedRect(0, 0, w, h)
            end
        end

        hook.Add("TBH.ClientListChanged", self.RefreshHook, function()
            if not IsValid(self) then return end

            timer.Create(self.RefreshHook .. ".Refresh", 0.25, 1, function()
                if IsValid(self) then self:RefreshList() end
            end)
        end)

        hook.Add("TBH.StatusLogged", self.RefreshHook, function()
            if IsValid(self) then self:RefreshStatus() end
        end)

        ----------------------------------------------------------------
        -- Hero header
        ----------------------------------------------------------------
        local hero = vgui.Create("DPanel", self)
        hero:Dock(TOP)
        hero:SetTall(84)
        hero:DockMargin(0, 0, 0, 8)
        hero.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
            draw.RoundedBoxEx(6, 0, 0, 6, h, TBH.Colors.accent, true, false, true, false)

            draw.SimpleText("HOTLOADER", "TBH.Hero", 22, 16, TBH.Colors.tag, TEXT_ALIGN_LEFT, TEXT_ALIGN_TOP)
            draw.SimpleText("Hotload any Workshop addon mid-game. No restart. No reboot.", "TBH.Body", 22, 50, TBH.Colors.textdim)
            draw.SimpleText("v" .. TBH.Version, "TBH.Small", w - 14, 12, TBH.Colors.dim, TEXT_ALIGN_RIGHT)
        end

        ----------------------------------------------------------------
        -- Hotload input row
        ----------------------------------------------------------------
        local row = vgui.Create("DPanel", self)
        row:Dock(TOP)
        row:SetTall(42)
        row:DockMargin(0, 0, 0, 8)
        row.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
        end

        self.Input = vgui.Create("DTextEntry", row)
        self.Input:Dock(FILL)
        self.Input:DockMargin(8, 8, 8, 8)
        self.Input:SetPlaceholderText("Paste a Workshop URL or addon ID - HOTLOAD loads it now, + PIN saves it, BATCH imports lists")
        self.Input:SetFont("TBH.Body")
        self.Input.OnEnter = function()
            self:SubmitHotload()
        end

        local go = vgui.Create("DButton", row)
        go:Dock(RIGHT)
        go:SetWide(132)
        go:DockMargin(0, 8, 8, 8)
        go:SetText("HOTLOAD")
        go:SetFont("TBH.Header")
        go:SetColor(Color(14, 26, 12))
        go.DoClick = function() self:SubmitHotload() end
        go.Paint = function(b, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.accent)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.tag)
            end
        end

        local browserBtn = vgui.Create("DButton", row)
        browserBtn:Dock(RIGHT)
        browserBtn:SetWide(124)
        browserBtn:DockMargin(0, 8, 0, 8)
        browserBtn:SetText("  WEB BROWSER")
        browserBtn:SetImage("icon16/world.png")
        browserBtn:SetFont("TBH.Body")
        browserBtn:SetColor(TBH.Colors.text)
        browserBtn:SetTooltip("Open the built-in browser - visit any addon page for a HOTLOAD button")
        browserBtn.DoClick = function() TBH.OpenBrowserFromMenu() end
        browserBtn.Paint = function(b, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline)
            end
        end

        local batchBtn = vgui.Create("DButton", row)
        batchBtn:Dock(RIGHT)
        batchBtn:SetWide(72)
        batchBtn:DockMargin(0, 8, 6, 8)
        batchBtn:SetText("BATCH")
        batchBtn:SetFont("TBH.Body")
        batchBtn:SetColor(TBH.Colors.text)
        batchBtn:SetTooltip("Paste multiple Workshop URLs or IDs at once to hotload or pin in one batch")
        batchBtn.DoClick = function() TBH.OpenBatchImporterModal() end
        batchBtn.Paint = function(b, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline)
            end
        end

        local pinBtn = vgui.Create("DButton", row)
        pinBtn:Dock(RIGHT)
        pinBtn:SetWide(74)
        pinBtn:DockMargin(0, 8, 6, 8)
        pinBtn:SetText("+ PIN")
        pinBtn:SetFont("TBH.Body")
        pinBtn:SetColor(TBH.Colors.text)
        pinBtn:SetTooltip("Save this addon to your pinned list WITHOUT hotloading it. The list survives restarts, hotload it from there any time.")
        pinBtn.DoClick = function() self:SubmitPin() end
        pinBtn.Paint = function(b, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline)
            end
        end

        ----------------------------------------------------------------
        -- Auto-hotload checkboxes
        ----------------------------------------------------------------
        local checks = vgui.Create("DPanel", self)
        checks:Dock(TOP)
        checks:SetTall(58)
        checks:DockMargin(0, 0, 0, 8)
        checks.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
        end

        local function StyleCheckbox(cb, text, convar, tooltip)
            cb:Dock(TOP)
            cb:SetTall(22)
            cb:DockMargin(12, 6, 12, 0)
            cb:SetText(text)
            cb:SetConVar(convar)
            cb:SetTooltip(tooltip)

            pcall(function() cb:SetFont("TBH.Small") end)
            pcall(function() cb:SetTextColor(TBH.Colors.text) end)

            if cb.Label then
                pcall(function() cb.Label:SetFont("TBH.Small") end)
                pcall(function() cb.Label:SetTextColor(TBH.Colors.text) end)
            end
        end

        local sub = vgui.Create("DCheckBoxLabel", checks)
        StyleCheckbox(sub, "Auto-Hotload on Subscribe", "hotloader_autosubscribe",
            "When ON: subscribing to a NEW Workshop addon while in-game (Steam overlay or the browser) automatically requests a hotload. The addon downloads first, then the request fires. The server's cooldown and limits still apply.")

        local ena = vgui.Create("DCheckBoxLabel", checks)
        StyleCheckbox(ena, "Enable Addons", "hotloader_enableaddons",
            "When ON: ticking an addon back ON in the main menu 'Addons' list (or the in-game Addons menu) automatically hotloads it. The addon is already downloaded on your PC, so this is nearly instant.")

        ----------------------------------------------------------------
        -- Layout helpers
        ----------------------------------------------------------------
        local function TopPanel(parent, tall)
            local p = vgui.Create("DPanel", parent)
            p:Dock(TOP)
            p:SetTall(tall)
            p.Paint = function() end
            return p
        end

        local function SectionHeader(title, hint)
            local hdr = TopPanel(self, 28)
            hdr:DockMargin(0, 8, 0, 2)
            hdr.Paint = function(_, w, h)
                draw.RoundedBox(2, 0, 6, 3, h - 10, TBH.Colors.accent)
                draw.SimpleText(title, "TBH.Body", 12, h / 2 - 1, TBH.Colors.tag, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
                if hint then
                    draw.SimpleText(hint, "TBH.Small", w - 8, h / 2, TBH.Colors.dim, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
                end
            end
            return hdr
        end

        ----------------------------------------------------------------
        -- PINNED ADDONS + PROFILES
        ----------------------------------------------------------------
        SectionHeader("PINNED ADDONS", "saved addons & profiles - survive restarts")

        local pinHeaderBtns = TopPanel(self, 26)

        self.PinScroll = vgui.Create("DScrollPanel", self)
        self.PinScroll:Dock(TOP)
        self.PinScroll:SetTall(0)

        self.PinPanel = TopPanel(self.PinScroll, 0)
        self.PinPanel.Paint = function() end

        local profBtn = vgui.Create("DButton", pinHeaderBtns)
        profBtn:Dock(RIGHT)
        profBtn:SetWide(112)
        profBtn:DockMargin(6, 0, 0, 2)
        profBtn:SetText("PROFILES")
        profBtn:SetFont("TBH.Small")
        profBtn:SetColor(TBH.Colors.text)
        profBtn:SetTooltip("Save, load, or export named session profiles (data/hotloader_profiles.json)")
        profBtn.Paint = function(b, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline)
            end
        end
        profBtn.DoClick = function()
            local menu = DermaMenu()

            menu:AddOption("Save Current Session as Profile...", function()
                Derma_StringRequest(
                    "Save Session Profile",
                    "Enter a name for this session profile (saves currently active session addons):",
                    "Session " .. os.date("%Y-%m-%d %H-%M"),
                    function(name) TBH.SaveProfile(name) end
                )
            end):SetIcon("icon16/disk.png")

            local profiles = TBH.GetProfiles()
            if #profiles > 0 then
                local loadSub = menu:AddSubMenu("Load Profile")
                for i = 1, #profiles do
                    local p = profiles[i]
                    loadSub:AddOption(p.name .. " (" .. p.count .. " addons)", function()
                        TBH.LoadProfile(p.name)
                    end):SetIcon("icon16/lightning.png")
                end

                local delSub = menu:AddSubMenu("Delete Profile")
                for i = 1, #profiles do
                    local p = profiles[i]
                    delSub:AddOption(p.name .. " (" .. p.count .. " addons)", function()
                        TBH.DeleteProfile(p.name)
                    end):SetIcon("icon16/delete.png")
                end
            else
                local emptyOpt = menu:AddOption("(no saved profiles yet)", function() end)
                emptyOpt:SetIcon("icon16/information.png")
            end

            menu:AddSpacer()

            menu:AddOption("Export Session URLs + Titles to Clipboard", function()
                local txt, n = TBH.ExportSessionIDs(true)
                if n == 0 then
                    TBH.NotifyLocally("No active session addons to export.", 3)
                else
                    SetClipboardText(txt)
                    TBH.NotifyLocally("Copied " .. n .. " Workshop URL(s) + title(s) to clipboard.", 1)
                end
            end):SetIcon("icon16/page_copy.png")

            menu:AddOption("Export Raw Session IDs to Clipboard", function()
                local txt, n = TBH.ExportSessionIDs(false)
                if n == 0 then
                    TBH.NotifyLocally("No active session addons to export.", 3)
                else
                    SetClipboardText(txt)
                    TBH.NotifyLocally("Copied " .. n .. " Workshop ID(s) to clipboard.", 1)
                end
            end):SetIcon("icon16/page_white_text.png")

            menu:Open()
        end

        local pinAll = vgui.Create("DButton", pinHeaderBtns)
        pinAll:Dock(FILL)
        pinAll:DockMargin(0, 0, 0, 2)
        pinAll:SetText("")
        pinAll:SetTooltip("Hotload EVERY pinned addon at once (automatically chunked by 25). Survives restarts in data/hotloader_favorites.json.")
        pinAll.Paint = function(b, w, h)
            if w < 10 then return end

            local pins = TBH.Client.Favorites or {}
            local n = 0
            for _ in pairs(pins) do n = n + 1 end

            if n == 0 then
                draw.SimpleText("Nothing pinned yet. Paste a link above and press + PIN, or use the star on a row below.", "TBH.Small", 10, 4, TBH.Colors.textdim)
                return
            end

            local label = "HOTLOAD ALL PINNED (" .. n .. ")"
            local btnW = math.min(w, 210)
            draw.RoundedBox(4, 0, 0, btnW, h - 2, TBH.Colors.accent)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, btnW, h - 2, TBH.Colors.tag)
            end

            draw.SimpleText(label, "TBH.Small", btnW / 2, (h - 2) / 2, Color(14, 26, 12), TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)

            local hint = (n > 25)
                and "auto-chunked in 25-addon waves - saved to data/hotloader_favorites.json"
                or "saved to data/hotloader_favorites.json (hotloader_pins lists them)"
            draw.SimpleText(hint, "TBH.Small", 222, (h - 2) / 2, TBH.Colors.dim, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
        end
        pinAll.DoClick = function() TBH.HotloadAllFavorites() end

        ----------------------------------------------------------------
        -- Status feed
        ----------------------------------------------------------------
        SectionHeader("ACTIVITY", "what the hotloader is doing right now")

        self.StatusPanel = TopPanel(self, 124)
        self.StatusPanel:DockMargin(0, 0, 0, 8)
        self.StatusPanel.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)

            if #(TBH.StatusLog or {}) == 0 then
                draw.SimpleText("Nothing yet - paste an addon URL above, or open the Hotloader Browser and go hunting.", "TBH.Status", 12, 14, TBH.Colors.textdim)
            end
        end

        local copyAll = vgui.Create("DButton", self.StatusPanel)
        copyAll:Dock(BOTTOM)
        copyAll:SetTall(20)
        copyAll:DockMargin(6, 0, 6, 4)
        copyAll:SetText("")
        copyAll.Paint = function(s, w, h)
            local hov = s:IsHovered()
            draw.SimpleText(hov and "COPY ALL LINES TO CLIPBOARD" or "scroll for older lines  |  click a line to select + Ctrl+C  |  or copy everything",
                "TBH.Small", w / 2, h / 2, hov and TBH.Colors.tag or TBH.Colors.dim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
        end
        copyAll.DoClick = function()
            local out = {}
            for _, e in ipairs(TBH.StatusLog or {}) do out[#out + 1] = e.msg or "" end
            SetClipboardText(table.concat(out, "\n"))
            if TBH.NotifyLocally then TBH.NotifyLocally("Activity log copied (" .. #out .. " lines)", 1) end
        end

        self.StatusScroll = vgui.Create("DScrollPanel", self.StatusPanel)
        self.StatusScroll:Dock(FILL)
        self.StatusScroll:DockMargin(4, 4, 2, 2)
        self.StatusRows = {}

        local vbar = self.StatusScroll:GetVBar()
        vbar:SetWide(8)
        if vbar.SetHideButtons then vbar:SetHideButtons(true) end
        vbar.Paint = function(_, w, h) draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bg) end
        vbar.btnGrip.Paint = function(_, w, h) draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.accent) end

        ----------------------------------------------------------------
        -- Session list + filter bar
        ----------------------------------------------------------------
        SectionHeader("YOUR ADDONS THIS SESSION", "everything you hotload, enable or request shows up here")

        local filterBar = TopPanel(self, 30)
        filterBar:DockMargin(0, 2, 0, 6)

        self.SessionSearch = vgui.Create("DTextEntry", filterBar)
        self.SessionSearch:Dock(LEFT)
        self.SessionSearch:SetWide(260)
        self.SessionSearch:DockMargin(0, 2, 8, 2)
        self.SessionSearch:SetFont("TBH.Small")
        self.SessionSearch:SetPlaceholderText("filter session addons by name or ID...")
        self.SessionSearch.OnChange = function(s)
            self.SessionQuery = string.Trim(string_lower(s:GetText() or ""))
            timer.Create(self.RefreshHook .. ".Search", 0.18, 1, function()
                if IsValid(self) then self:RefreshList() end
            end)
        end

        self.ShowAllBtn = vgui.Create("DButton", filterBar)
        self.ShowAllBtn:Dock(LEFT)
        self.ShowAllBtn:SetWide(108)
        self.ShowAllBtn:DockMargin(0, 2, 8, 2)
        self.ShowAllBtn:SetText("")
        self.ShowAllBtn.Paint = function(b, w, h)
            draw.RoundedBox(4, 0, 0, w, h, self.ShowAllSession and TBH.Colors.accent or TBH.Colors.bgPanel2)
            if b:IsHovered() and not self.ShowAllSession then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline)
            end
            local lbl = self.ShowAllSession and "Showing All" or "Show All"
            draw.SimpleText(lbl, "TBH.Small", w / 2, h / 2,
                self.ShowAllSession and Color(14, 26, 12) or TBH.Colors.text,
                TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
        end
        self.ShowAllBtn.DoClick = function()
            self.ShowAllSession = not self.ShowAllSession
            self:RefreshList()
        end

        local countLbl = vgui.Create("DPanel", filterBar)
        countLbl:Dock(FILL)
        countLbl.Paint = function(_, w, h)
            draw.SimpleText(self.SessionCountText or "", "TBH.Small", w - 4, h / 2, TBH.Colors.textdim, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
        end

        self.ListScroll = vgui.Create("DScrollPanel", self)
        self.ListScroll:Dock(FILL)

        self.ListPanel = TopPanel(self.ListScroll, 10)
        self.ListPanel.Paint = function() end

        ----------------------------------------------------------------
        -- Footer
        ----------------------------------------------------------------
        local footer = TopPanel(self.ListScroll, 52)
        footer:DockMargin(0, 8, 0, 0)
        footer.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)

            local n = 0
            for _, m in pairs(TBH.Client.Mounted or {}) do
                if istable(m) and not m.unloaded then n = n + 1 end
            end
            draw.SimpleText(n .. " addon(s) hotloaded this session", "TBH.Small", 12, 8, TBH.Colors.textdim)
            draw.SimpleText("Arch. inspired by Midgame Workshop Hotloader (Xalalau) - modular edition", "TBH.Small", 12, h - 20, TBH.Colors.dim)
            draw.SimpleText("hotloader_browser | hotloader_hotload <id> | hotloader_ulib_status | hotloader_stats", "TBH.Small", w - 12, 8, TBH.Colors.dim, TEXT_ALIGN_RIGHT)
        end

        self:RefreshStatus()
        self:RefreshList()
    end

    function PANEL:OnRemove()
        hook.Remove("TBH.ClientListChanged", self.RefreshHook)
        hook.Remove("TBH.StatusLogged", self.RefreshHook)
        timer.Remove(self.RefreshHook .. ".Refresh")
        timer.Remove(self.RefreshHook .. ".Status")
        timer.Remove(self.RefreshHook .. ".Search")
    end

    function PANEL:SubmitPin()
        if TBH.PinAddon(self.Input:GetText()) then
            self.Input:SetText("")
        end
    end

    function PANEL:SubmitHotload()
        local text = self.Input:GetText()
        TBH.RequestHotload(text, "")

        if TBH.ExtractWSID(text) then
            self.Input:SetText("")
        end
    end

    ------------------------------------------------------------------
    -- Status feed
    ------------------------------------------------------------------

    local function CountWrappedLines(text, maxW)
        surface.SetFont("TBH.Status")
        local spaceW = surface.GetTextSize(" ")
        local total = 0

        for line in string.gmatch(text .. "\n", "(.-)\n") do
            local lines, lineW = 1, 0

            for word in string.gmatch(line, "%S+") do
                local ww = surface.GetTextSize(word)

                if lineW == 0 then
                    lineW = ww
                elseif lineW + spaceW + ww <= maxW then
                    lineW = lineW + spaceW + ww
                else
                    lines = lines + 1
                    lineW = ww
                end

                while maxW > 30 and lineW > maxW do
                    lines = lines + 1
                    lineW = lineW - maxW
                end
            end

            total = total + lines
        end

        return math.max(1, total)
    end

    function PANEL:RefreshStatus()
        if not IsValid(self.StatusScroll) then return end

        timer.Create(self.RefreshHook .. ".Status", 0.1, 1, function()
            if IsValid(self) then self:RebuildStatus() end
        end)
    end

    function PANEL:RebuildStatus()
        local scroll = self.StatusScroll
        if not IsValid(scroll) then return end

        local log = TBH.StatusLog or {}
        local vbar = scroll:GetVBar()
        local wasAtBottom = vbar:GetScroll() >= (vbar.CanvasSize or 0) - 6

        local alive = {}
        for _, entry in ipairs(log) do alive[entry] = true end

        for entry, row in pairs(self.StatusRows) do
            if not alive[entry] then
                if IsValid(row) then row:Remove() end
                self.StatusRows[entry] = nil
            end
        end

        for _, entry in ipairs(log) do
            if not self.StatusRows[entry] then
                local msg = tostring(entry.msg or "")
                local color = TBH.Colors.text
                if entry.level == 1 then color = TBH.Colors.ok end
                if entry.level == 2 then color = TBH.Colors.error end
                if entry.level == 3 then color = TBH.Colors.warn end

                local row = vgui.Create("DTextEntry")
                row:SetMultiline(true)
                row:SetEditable(false)
                row:SetPaintBackground(false)
                row:SetFont("TBH.Status")
                row:SetText(msg)
                row:SetTall(20)

                row.AllowInput = function() return true end
                row.OnChange = function(s)
                    if s.TBHLock then return end
                    if s:GetText() ~= msg then
                        s.TBHLock = true
                        local caret = s:GetCaretPos()
                        s:SetText(msg)
                        s:SetCaretPos(math.min(caret, #msg))
                        s.TBHLock = false
                    end
                end

                scroll:AddItem(row)
                row:Dock(TOP)
                row:DockMargin(0, 0, 4, 2)

                local highlight = Color(TBH.Colors.accent.r, TBH.Colors.accent.g, TBH.Colors.accent.b, 110)
                row.Paint = function(s)
                    s:DrawTextEntryText(color, highlight, color)
                end

                local oldLayout = row.PerformLayout
                row.PerformLayout = function(s, w, h)
                    if oldLayout then oldLayout(s, w, h) end
                    if w > 40 then
                        local need = CountWrappedLines(msg, w - 12) * 16 + 6
                        if need ~= h then
                            s:SetTall(need)
                            if IsValid(scroll) then scroll:InvalidateLayout() end
                        end
                    end
                end

                row.OnMouseWheeled = function(_, delta)
                    if IsValid(scroll) then return scroll:OnMouseWheeled(delta) end
                end

                self.StatusRows[entry] = row
            end
        end

        if wasAtBottom then
            local function ToBottom()
                if IsValid(scroll) then
                    scroll:InvalidateLayout(true)
                    local vb = scroll:GetVBar()
                    vb:SetScroll(vb.CanvasSize or 0)
                end
            end

            timer.Simple(0, ToBottom)
            timer.Simple(0.15, ToBottom)
        end
    end

    ------------------------------------------------------------------
    -- Session list
    ------------------------------------------------------------------

    function PANEL:RefreshList()
        if not IsValid(self.ListPanel) then return end

        self:RefreshPins()
        self.ListPanel:Clear()

        local allEntries = {}
        local entries = {}
        local q = self.SessionQuery or ""

        for wsid, data in pairs(TBH.Client.Known or {}) do
            local meta = TBH.Client.Meta and TBH.Client.Meta[wsid]
            local title = (meta and meta.title) or data.title or wsid
            local item = {
                wsid  = wsid,
                title = title,
                time  = data.time or 0,
                maps  = data.maps,
            }
            allEntries[#allEntries + 1] = item
            if q == "" or string_find(string_lower(title), q, 1, true) or string_find(wsid, q, 1, true) then
                entries[#entries + 1] = item
            end
        end

        table.sort(entries, function(a, b) return (a.time or 0) > (b.time or 0) end)

        if #allEntries == 0 then
            self.SessionCountText = "0 addons"
            local empty = vgui.Create("DPanel", self.ListPanel)
            empty:Dock(TOP)
            empty:SetTall(72)
            empty.Paint = function(_, w)
                draw.RoundedBox(6, 0, 0, w, 72, TBH.Colors.bgPanel)
                draw.SimpleText("No addons hotloaded yet.", "TBH.Body", w / 2, 14, TBH.Colors.textdim, TEXT_ALIGN_CENTER)
                draw.SimpleText("Paste a URL above, use BATCH, or raid the Workshop with the browser.", "TBH.Small", w / 2, 36, TBH.Colors.dim, TEXT_ALIGN_CENTER)
            end
            self.ListPanel:SetTall(74)
            return
        end

        if #entries == 0 then
            self.SessionCountText = "Showing 0 of " .. #allEntries
            local empty = vgui.Create("DPanel", self.ListPanel)
            empty:Dock(TOP)
            empty:SetTall(56)
            empty.Paint = function(_, w)
                draw.RoundedBox(6, 0, 0, w, 56, TBH.Colors.bgPanel)
                draw.SimpleText("No session addons match \"" .. tostring(self.SessionQuery) .. "\".", "TBH.Body", w / 2, 18, TBH.Colors.textdim, TEXT_ALIGN_CENTER)
            end
            self.ListPanel:SetTall(58)
            return
        end

        local height = 0
        local maxRows = self.ShowAllSession and #entries or 12
        local shownCount = math.min(#entries, maxRows)

        self.SessionCountText = "Showing " .. shownCount .. " of " .. #entries .. (#entries ~= #allEntries and (" (" .. #allEntries .. " total)") or "")

        for i = 1, shownCount do
            local entry = entries[i]
            local row = self:CreateAddonRow(entry, self.ListPanel)
            row:Dock(TOP)
            row:DockMargin(0, 0, 0, 4)
            height = height + row:GetTall() + 4
        end

        if #entries > maxRows then
            height = height + 24
            local more = vgui.Create("DPanel", self.ListPanel)
            more:Dock(TOP)
            more:SetTall(20)
            more.Paint = function()
                draw.SimpleText("...and " .. (#entries - maxRows) .. " more (click Show All or type hotloader_list)", "TBH.Small", 10, 2, TBH.Colors.dim)
            end
        end

        self.ListPanel:SetTall(math.max(height, 10))
    end

    ------------------------------------------------------------------
    -- Pinned rows
    ------------------------------------------------------------------

    function PANEL:CreatePinRow(pin, parent)
        local row = vgui.Create("DPanel", parent)
        row:SetTall(68)
        row.wsid = pin.wsid
        row.title = pin.title or pin.wsid

        local mounted = TBH.Client.Mounted and TBH.Client.Mounted[pin.wsid]
        local isMounted = istable(mounted) and not mounted.unloaded

        row.Paint = function(selfRow, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
            if selfRow:IsHovered() then
                draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel2)
            end

            local title = selfRow.title or selfRow.wsid
            if #title > 50 then title = string_sub(title, 1, 50) .. "..." end

            draw.SimpleText(title, "TBH.Body", 116, 12, TBH.Colors.text)

            if pin.map or (istable(pin.maps) and #pin.maps > 0) then
                surface.SetFont("TBH.Body")
                local tw = surface.GetTextSize(title)
                draw.RoundedBox(8, 116 + tw + 8, 13, 34, 16, TBH.Colors.accent)
                draw.SimpleText("MAP", "TBH.Small", 116 + tw + 25, 21, Color(14, 26, 12), TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end

            local sub = "wsid " .. selfRow.wsid
            if isstring(pin.author) and pin.author ~= "" then
                sub = "By " .. pin.author .. "  -  " .. sub
            end
            draw.SimpleText(sub, "TBH.Small", 116, 36, TBH.Colors.textdim)

            local stateText, stateColor = "saved - not mounted yet", TBH.Colors.textdim
            if isMounted then
                stateText = "mounted this session"
                stateColor = TBH.Colors.ok
            elseif istable(mounted) and mounted.unloaded then
                stateText = "unloaded"
                stateColor = TBH.Colors.warn
            end

            draw.SimpleText(stateText, "TBH.Small", w - 184, h / 2, stateColor, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
        end

        TBH.FetchAddonMeta(pin.wsid)

        local thumb = vgui.Create("DPanel", row)
        thumb:Dock(LEFT)
        thumb:SetWide(96)
        thumb:DockMargin(8, 8, 0, 8)
        thumb:SetMouseInputEnabled(false)
        thumb.Paint = function(_, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)

            local info = TBH.GetAddonPreviewInfo and TBH.GetAddonPreviewInfo(pin.wsid) or nil
            if info and info.material then
                surface.SetMaterial(info.material)
                surface.SetDrawColor(255, 255, 255, 255)
                surface.DrawTexturedRect(0, 0, w, h)
            elseif info and info.isHTML then
                draw.SimpleText(string_upper(info.imageKind or "gif"), "TBH.Small", w / 2, h / 2, TBH.Colors.accent, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            else
                draw.SimpleText("no preview", "TBH.Small", w / 2, h / 2, TBH.Colors.dim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
        end
        thumb.PaintOver = function(_, w, h)
            local info = TBH.GetAddonPreviewInfo and TBH.GetAddonPreviewInfo(pin.wsid) or nil
            if info and info.isAnimated then
                draw.RoundedBox(3, w - 28, h - 15, 24, 12, Color(0, 0, 0, 175))
                draw.SimpleText("GIF", "TBH.Small", w - 16, h - 9, TBH.Colors.accent, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
        end
        TBH.AttachAnimatedThumb(thumb, pin.wsid, { scroll = self.PinScroll })

        local hot = vgui.Create("DButton", row)
        hot:Dock(RIGHT)
        hot:SetWide(96)
        hot:DockMargin(0, 8, 8, 8)
        local isMapPin = pin.map or (istable(pin.maps) and #pin.maps > 0)
        hot:SetText(isMapPin and "LOAD MAP" or (isMounted and "AGAIN" or "HOTLOAD"))
        hot:SetFont("TBH.Small")
        hot:SetColor(Color(14, 26, 12))
        hot:SetTooltip(isMapPin and "Hotload this map addon (if needed) and switch the server to the map" or "Hotload this pinned addon right now")
        hot.Paint = function(b, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.accent)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.tag)
            end
        end
        hot.DoClick = function()
            if isMapPin then
                TBH.LoadMapForAddon(row.wsid, row.title)
            else
                TBH.RequestHotload(row.wsid, row.title)
            end
        end

        local unpin = vgui.Create("DButton", row)
        unpin:Dock(RIGHT)
        unpin:SetWide(64)
        unpin:DockMargin(0, 8, 0, 8)
        unpin:SetText("UNPIN")
        unpin:SetFont("TBH.Small")
        unpin:SetColor(TBH.Colors.textdim)
        unpin:SetTooltip("Remove this addon from your pinned favorites (the addon itself is untouched)")
        unpin.Paint = function(b, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline)
            end
        end
        unpin.DoClick = function()
            TBH.ToggleFavorite(row.wsid)
        end

        row.OnMousePressed = function(selfRow, code)
            if code == MOUSE_RIGHT then
                local menu = DermaMenu()

                menu:AddOption("Show Content In Addon", function()
                    TBH.FS.ShowContentByWSID(selfRow.wsid, selfRow.title)
                end):SetIcon("icon16/folder_explore.png")

                menu:AddOption("Copy Workshop ID", function()
                    SetClipboardText(selfRow.wsid)
                    TBH.NotifyLocally("Workshop ID copied", 0)
                end):SetIcon("icon16/page_copy.png")

                menu:AddOption("Open page in Hotloader Browser", function()
                    TBH.OpenBrowserFromMenu(TBH.WorkshopURL(selfRow.wsid))
                end):SetIcon("icon16/world.png")

                menu:AddOption(isMapPin and "Hotload only (don't switch map)" or "Hotload now", function()
                    TBH.RequestHotload(selfRow.wsid, selfRow.title)
                end):SetIcon("icon16/lightning.png")

                menu:AddSpacer()

                menu:AddOption("Unpin", function()
                    TBH.ToggleFavorite(selfRow.wsid)
                end):SetIcon("icon16/delete.png")

                menu:Open()
            end
        end

        row:SetTooltip("Your saved favorite - right click for options")
        return row
    end

    function PANEL:RefreshPins()
        if not IsValid(self.PinPanel) or not IsValid(self.PinScroll) then return end

        self.PinPanel:Clear()

        local pins = TBH.GetFavorites and TBH.GetFavorites() or {}
        local shown = math.min(#pins, 20)

        if shown == 0 then
            self.PinPanel:SetTall(2)
            self.PinScroll:SetTall(2)
            self.PinPanel:SetVisible(false)
            self.PinScroll:SetVisible(false)
            return
        end

        self.PinPanel:SetVisible(true)
        self.PinScroll:SetVisible(true)

        local height = 2

        for i = 1, shown do
            local pinRow = self:CreatePinRow(pins[i], self.PinPanel)
            pinRow:Dock(TOP)
            pinRow:DockMargin(0, 0, 0, 4)
            height = height + pinRow:GetTall() + 4
        end

        if #pins > shown then
            height = height + 20

            local more = vgui.Create("DPanel", self.PinPanel)
            more:Dock(TOP)
            more:SetTall(18)
            more.Paint = function()
                draw.SimpleText("...and " .. (#pins - shown) .. " more pinned (hotloader_pins prints everything)", "TBH.Small", 10, 0, TBH.Colors.dim)
            end
        end

        self.PinPanel:SetTall(height)
        self.PinScroll:SetTall(math.Clamp(height, 10, 3 * 72 + 12))
    end

    ------------------------------------------------------------------
    -- Session addon row
    ------------------------------------------------------------------

    function PANEL:CreateAddonRow(entry, parent)
        local row = vgui.Create("DPanel", parent)
        row:SetTall(86)
        row.wsid = entry.wsid
        row.title = entry.title
        row.RightPad = 12

        local meta = TBH.Client.Meta and TBH.Client.Meta[entry.wsid]
        local displayTitle = (meta and meta.title) or entry.title or entry.wsid
        row.title = displayTitle

        local mounted = TBH.Client.Mounted and TBH.Client.Mounted[entry.wsid]
        local maps = (istable(mounted) and istable(mounted.maps) and #mounted.maps > 0 and mounted.maps)
            or (istable(entry.maps) and #entry.maps > 0 and entry.maps)
            or nil

        local function OpenUnloadDialogFromRow(selfRow)
            Derma_Query(
                "Unload \"" .. selfRow.title .. "\"?\n\n" ..
                "Unload: removes its hooks, timers, tools and spawnmenu entries (NPCs, weapons, entities...). Its files stay mounted.\n\n" ..
                "FULL Unload: the same, and its files are unmounted too (needs the gmaunmount module).",
                "Hotloader",
                "Unload", function()
                    TBH.RequestUnload(selfRow.wsid, false)
                end,
                "Unload + remove its entities", function()
                    TBH.RequestUnload(selfRow.wsid, true)
                end,
                "FULL Unload", function()
                    TBH.RequestFullUnload(selfRow.wsid, false)
                end,
                "Cancel", function() end
            )
        end

        local thumb = vgui.Create("DPanel", row)
        thumb:Dock(LEFT)
        thumb:SetWide(124)
        thumb:DockMargin(8, 8, 0, 8)
        thumb:SetMouseInputEnabled(false)
        thumb.Paint = function(_, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
            draw.RoundedBoxEx(4, 0, 0, 4, h, TBH.Colors.dim, true, false, true, false)

            local info = TBH.GetAddonPreviewInfo and TBH.GetAddonPreviewInfo(entry.wsid) or nil
            if info and info.material then
                surface.SetMaterial(info.material)
                surface.SetDrawColor(255, 255, 255, 255)
                surface.DrawTexturedRect(0, 0, w, h)
            elseif info and info.isHTML then
                draw.SimpleText(string_upper(info.imageKind or "gif") .. " preview", "TBH.Small", w / 2, h / 2, TBH.Colors.accent, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            else
                local m = TBH.Client.Meta and TBH.Client.Meta[entry.wsid]
                local sub = "preview loading..."

                if m and (m.imageFailed or m.failed) then
                    sub = "no preview available"
                elseif m and m.fetched and not m.imageFile and not m.preview_url then
                    sub = "no preview available"
                end

                draw.SimpleText(string_sub(displayTitle, 1, 14), "TBH.Small", w / 2, h / 2 - 8, TBH.Colors.textdim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
                draw.SimpleText(sub, "TBH.Small", w / 2, h / 2 + 10, TBH.Colors.dim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
        end
        thumb.PaintOver = function(_, w, h)
            local info = TBH.GetAddonPreviewInfo and TBH.GetAddonPreviewInfo(entry.wsid) or nil
            if info and info.isAnimated then
                draw.RoundedBox(4, w - 32, h - 18, 28, 14, Color(0, 0, 0, 175))
                draw.SimpleText("GIF", "TBH.Small", w - 18, h - 11, TBH.Colors.accent, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
        end
        TBH.AttachAnimatedThumb(thumb, entry.wsid, { leftInset = 4, scroll = self.Scroll })

        if maps and not (istable(mounted) and mounted.unloaded) then
            local mapBtn = vgui.Create("DButton", row)
            mapBtn:Dock(RIGHT)
            mapBtn:SetWide(100)
            mapBtn:DockMargin(0, 8, 8, 8)
            mapBtn:SetText(#maps == 1 and "LOAD MAP" or "MAPS (" .. #maps .. ")")
            mapBtn:SetFont("TBH.Small")
            mapBtn:SetColor(Color(14, 26, 12))
            mapBtn:SetTooltip(#maps == 1
                and ("Switch the server to the map \"" .. maps[1] .. "\" - everyone has it!")
                or "Pick a map to switch the server to")
            mapBtn.Paint = function(b, w, h)
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.accent)
                if b:IsHovered() then
                    draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.tag)
                end
            end
            mapBtn.DoClick = function()
                if #maps == 1 then
                    TBH.RequestLoadMap(maps[1])
                else
                    local menu = DermaMenu()
                    menu:AddSpacer()
                    for i = 1, math.min(#maps, 20) do
                        menu:AddOption(maps[i], function()
                            TBH.RequestLoadMap(maps[i])
                        end):SetIcon("icon16/map.png")
                    end
                    menu:Open()
                end
            end

            row.RightPad = row.RightPad + 108
        end

        do
            local pinBtn = vgui.Create("DButton", row)
            pinBtn:Dock(RIGHT)
            pinBtn:SetWide(38)
            pinBtn:DockMargin(0, 8, 6, 8)
            pinBtn:SetText("")
            pinBtn:SetTooltip("Pin this addon to your favorites (survives restarts - the PINNED section above gives one-click hotload)")
            pinBtn.Paint = function(b, w, h)
                local pinned = TBH.IsFavorite(entry.wsid)

                draw.RoundedBox(4, 0, 0, w, h, pinned and TBH.Colors.accent or TBH.Colors.bgPanel2)
                if b:IsHovered() then
                    draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline)
                end

                draw.SimpleText("*", "TBH.Header", w / 2, h / 2 + 1,
                    pinned and Color(14, 26, 12) or TBH.Colors.textdim,
                    TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
            pinBtn.DoClick = function()
                local nowPinned = TBH.ToggleFavorite(entry.wsid)
                TBH.NotifyLocally(nowPinned
                    and ("Pinned \"" .. (row.title or entry.wsid) .. "\" - it survives restarts now (PINNED section / hotloader_pins)")
                    or ("Unpinned \"" .. (row.title or entry.wsid) .. "\""), 0, 4)
            end

            row.RightPad = row.RightPad + 44
        end

        row.Paint = function(selfRow, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
            if selfRow:IsHovered() then
                draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel2)
            end

            local rowMounted = TBH.Client.Mounted and TBH.Client.Mounted[selfRow.wsid]
            local queued = false
            if TBH.Client.Queue then
                for i = 1, #TBH.Client.Queue do
                    if TBH.Client.Queue[i].wsid == selfRow.wsid then
                        queued = true
                        break
                    end
                end
            end

            local dotColor, stateText
            local knownEntry = TBH.Client.Known and TBH.Client.Known[selfRow.wsid]

            if istable(rowMounted) and rowMounted.unloaded then
                dotColor = TBH.Colors.textdim
                stateText = "Unloaded"
            elseif rowMounted then
                dotColor = TBH.Colors.ok
                stateText = tostring(rowMounted.files or 0) .. " files"

                if istable(rowMounted.maps) and #rowMounted.maps > 0 then
                    stateText = #rowMounted.maps .. " map(s)"
                end

                if (rowMounted.errors or 0) > 0 then
                    dotColor = TBH.Colors.warn
                    stateText = stateText .. " - " .. rowMounted.errors .. " errors"
                end
            elseif queued or TBH.Client.HostLoading == selfRow.wsid then
                dotColor = TBH.Colors.info
                stateText = "downloading..."
            elseif istable(knownEntry) and knownEntry.requiredFor then
                dotColor = TBH.Colors.info
                stateText = "required by " .. tostring(knownEntry.requiredFor) .. " - waiting its turn"
            elseif istable(knownEntry) and knownEntry.requested then
                dotColor = TBH.Colors.info
                stateText = "requested - waiting for server..."
            else
                dotColor = TBH.Colors.warn
                stateText = "not synced yet"
            end

            local left = 142
            local rightX = w - (selfRow.RightPad or 12)

            draw.RoundedBox(4, left, 10, 8, 8, dotColor)
            draw.SimpleText(displayTitle, "TBH.Body", left + 16, 8, TBH.Colors.text)

            local m = TBH.Client.Meta and TBH.Client.Meta[selfRow.wsid]
            local authorText = "wsid " .. selfRow.wsid
            if m and m.author then
                authorText = "By " .. m.author .. "  -  " .. authorText
            end
            draw.SimpleText(authorText, "TBH.Small", left, 30, TBH.Colors.textdim)
            draw.SimpleText(stateText, "TBH.Small", rightX, 12, dotColor, TEXT_ALIGN_RIGHT)

            local conflict = TBH.Client.Conflicts and TBH.Client.Conflicts[selfRow.wsid]
            if conflict then
                local n = conflict.classTotal + conflict.fileTotal
                draw.SimpleText("radar: " .. n .. " conflict(s)", "TBH.Small", rightX, 48, TBH.Colors.warn, TEXT_ALIGN_RIGHT)
            end

            if rowMounted and not rowMounted.unloaded then
                local t = os.date("%H:%M", rowMounted.time or os.time())
                draw.SimpleText(t, "TBH.Small", rightX, 30, TBH.Colors.dim, TEXT_ALIGN_RIGHT)
            end
        end

        row.OnMousePressed = function(selfRow, code)
            if code == MOUSE_LEFT then
                SetClipboardText(selfRow.wsid)
                TBH.NotifyLocally("Workshop ID " .. selfRow.wsid .. " copied to clipboard", 0)
            elseif code == MOUSE_RIGHT then
                local menu = DermaMenu()

                menu:AddOption("Show Content In Addon", function()
                    TBH.FS.ShowContentByWSID(selfRow.wsid, selfRow.title)
                end):SetIcon("icon16/folder_explore.png")

                local rowMounted = TBH.Client.Mounted and TBH.Client.Mounted[selfRow.wsid]
                if istable(rowMounted) and istable(rowMounted.bundle) then
                    menu:AddOption("Inspect Bundle...", function()
                        TBH.OpenBundleInspector(selfRow.wsid, selfRow.title)
                    end):SetIcon("icon16/magnifier.png")
                end

                menu:AddOption("Copy Workshop ID", function()
                    SetClipboardText(selfRow.wsid)
                    TBH.NotifyLocally("Workshop ID copied", 0)
                end):SetIcon("icon16/page_copy.png")

                menu:AddOption("Copy Workshop URL", function()
                    SetClipboardText(TBH.WorkshopURL(selfRow.wsid))
                    TBH.NotifyLocally("Workshop URL copied", 0)
                end):SetIcon("icon16/link.png")

                menu:AddOption("Open page in Hotloader Browser", function()
                    TBH.OpenBrowserFromMenu(TBH.WorkshopURL(selfRow.wsid))
                end):SetIcon("icon16/world.png")

                menu:AddOption("Force addon reload", function()
                    TBH.RequestForceReload(selfRow.wsid, selfRow.title)
                end):SetIcon("icon16/arrow_refresh.png")

                if TBH.IsFavorite(selfRow.wsid) then
                    menu:AddOption("Unpin from favorites", function()
                        TBH.ToggleFavorite(selfRow.wsid)
                    end):SetIcon("icon16/delete.png")
                else
                    menu:AddOption("Pin to favorites (survives restarts)", function()
                        TBH.ToggleFavorite(selfRow.wsid)
                    end):SetIcon("icon16/star.png")
                end

                local rowMaps = (istable(rowMounted) and istable(rowMounted.maps) and #rowMounted.maps > 0 and rowMounted.maps)
                    or (istable(entry.maps) and #entry.maps > 0 and entry.maps)
                    or nil

                if rowMaps then
                    menu:AddSpacer()
                    for i = 1, math.min(#rowMaps, 20) do
                        menu:AddOption("Load map: " .. rowMaps[i], function()
                            TBH.RequestLoadMap(rowMaps[i])
                        end):SetIcon("icon16/map.png")
                    end
                end

                if TBH.Client.Conflicts and TBH.Client.Conflicts[selfRow.wsid] then
                    menu:AddSpacer()
                    menu:AddOption("Conflict report...", function()
                        Derma_Message(TBH.ConflictReportText(selfRow.wsid), "Conflict Radar", "OK")
                    end):SetIcon("icon16/error.png")
                end

                if not (istable(rowMounted) and rowMounted.unloaded) then
                    menu:AddSpacer()

                    menu:AddOption("Unload...", function()
                        OpenUnloadDialogFromRow(selfRow)
                    end):SetIcon("icon16/cross.png")

                    menu:AddOption("FULL Unload", function()
                        TBH.RequestFullUnload(selfRow.wsid, false)
                    end):SetIcon("icon16/bin_closed.png")
                end

                menu:Open()
            end
        end

        row:SetTooltip("Left click: copy ID - Right click: options")
        return row
    end

    vgui.Register("TBH.MenuPage", PANEL, "EditablePanel")
end

--------------------------------------------------------------------------------
-- Spawnmenu tracking hooks
--------------------------------------------------------------------------------

TBH.BrowserTabPage = TBH.BrowserTabPage or nil

hook.Add("SpawnMenuCreated", "TBH.FindSpawnMenu", function(smenu)
    if IsValid(smenu) then
        TBH.SpawnMenu = smenu
    end
end)

function TBH.GetSpawnMenuPanel(from)
    if IsValid(TBH.SpawnMenu) then return TBH.SpawnMenu end

    local node = from
    while IsValid(node) do
        if node.GetClassName and node:GetClassName() == "SpawnMenu" then
            TBH.SpawnMenu = node
            return node
        end
        node = node:GetParent()
    end

    return nil
end

hook.Remove("OnSpawnMenuClose", "TBH.PinBrowserTab")

hook.Add("SpawnMenuClosed", "TBH.BrowserTabUnpin", function()
    local sm = TBH.GetSpawnMenuPanel()
    if IsValid(sm) then
        pcall(function() sm:SetHangOpen(false) end)
    end
end)

--------------------------------------------------------------------------------
-- INSTALLED ADDONS card grid
--------------------------------------------------------------------------------

do
    local PANEL = {}
    local CARD_W, CARD_H, GAP, PAGE = 196, 214, 8, 60

    local function Hotloaded(wsid)
        local m = TBH.Client.Mounted and TBH.Client.Mounted[wsid]
        return istable(m) and not m.unloaded
    end

    local function HasMapTag(tags)
        if not isstring(tags) then return false end
        local padded = "," .. string_gsub(string_lower(tags), "%s", "") .. ","
        return string_find(padded, ",map,", 1, true) ~= nil
    end

    local function Wrap2(text, maxChars)
        if #text <= maxChars then return text, "" end

        local cut = maxChars
        local space = string_find(string_sub(text, 1, maxChars), " [^ ]*$")
        if space and space > maxChars * 0.5 then cut = space end

        local first = string.Trim(string_sub(text, 1, cut))
        local second = string.Trim(string_sub(text, cut + 1))
        if #second > maxChars then second = string_sub(second, 1, maxChars - 3) .. "..." end

        return first, second
    end

    function PANEL:Init()
        self.Filter = "all"
        self.Search = ""
        self.Limit = PAGE
        self.Cards = {}
        self.RefreshHook = "TBH.InstalledPage" .. tostring(self)

        self.Paint = function(_, w, h)
            draw.RoundedBox(0, 0, 0, w, h, TBH.Colors.bg)

            if TBH.Theme and TBH.Theme.bgMaterial then
                local alpha = TBH.CVarThemeAlpha and math.Clamp(TBH.CVarThemeAlpha:GetInt() or 100, 0, 255) or 255
                surface.SetMaterial(TBH.Theme.bgMaterial)
                surface.SetDrawColor(255, 255, 255, alpha)
                surface.DrawTexturedRect(0, 0, w, h)
            end
        end

        local bar = vgui.Create("DPanel", self)
        bar:Dock(TOP)
        bar:SetTall(48)
        bar:DockMargin(0, 0, 0, 8)
        bar.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
            draw.RoundedBoxEx(6, 0, 0, 5, h, TBH.Colors.accent, true, false, true, false)
            draw.SimpleText("INSTALLED ADDONS", "TBH.Header", 18, 5, TBH.Colors.tag)
            draw.SimpleText(self.CountText or "", "TBH.Small", 18, 29, TBH.Colors.textdim)
        end

        local search = vgui.Create("DTextEntry", bar)
        search:Dock(RIGHT)
        search:SetWide(220)
        search:DockMargin(0, 11, 12, 11)
        search:SetFont("TBH.Small")
        search:SetPlaceholderText("search by name or id...")
        search.OnChange = function(entry)
            self.Search = string_lower(entry:GetText())
            self.Limit = PAGE
            timer.Create(self.RefreshHook .. ".search", 0.25, 1, function()
                if IsValid(self) then self:Refresh() end
            end)
        end

        surface.SetFont("TBH.Header")
        local titleW = surface.GetTextSize("INSTALLED ADDONS")
        surface.SetFont("TBH.Small")

        local chipBox = vgui.Create("DPanel", bar)
        chipBox:Dock(FILL)
        chipBox:DockMargin(18 + titleW + 30, 11, 10, 11)
        chipBox.Paint = function() end

        local chips = {
            { "all", "All" },
            { "off", "Not loaded" },
            { "on",  "Enabled" },
            { "hot", "Hotloaded" },
            { "map", "Maps" },
        }

        for _, c in ipairs(chips) do
            local chip = vgui.Create("DButton", chipBox)
            chip:Dock(LEFT)
            chip:DockMargin(0, 0, 6, 0)
            chip:SetText(c[2])
            chip:SetFont("TBH.Small")
            surface.SetFont("TBH.Small")
            chip:SetWide(surface.GetTextSize(c[2]) + 26)
            chip.Paint = function(btn, w, h)
                local active = self.Filter == c[1]
                draw.RoundedBox(h / 2, 0, 0, w, h, active and TBH.Colors.accent or (btn:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bg))
                btn:SetColor(active and Color(14, 26, 12) or TBH.Colors.textdim)
            end
            chip.DoClick = function()
                self.Filter = c[1]
                self.Limit = PAGE
                self:Refresh()
            end
        end

        self.Scroll = vgui.Create("DScrollPanel", self)
        self.Scroll:Dock(FILL)

        self.Grid = vgui.Create("DPanel", self.Scroll)
        self.Grid:Dock(TOP)
        self.Grid:SetTall(10)
        self.Grid.Paint = function() end
        self.Grid.PerformLayout = function(grid, w)
            local cols = math.max(1, math.floor((w + GAP) / (CARD_W + GAP)))

            for i, card in ipairs(self.Cards) do
                if IsValid(card) then
                    card:SetPos(((i - 1) % cols) * (CARD_W + GAP), math.floor((i - 1) / cols) * (CARD_H + GAP))
                end
            end

            local rows = math.ceil(#self.Cards / cols)
            local want = math.max(10, rows * (CARD_H + GAP))
            if grid:GetTall() ~= want then grid:SetTall(want) end
        end

        self.Footer = vgui.Create("DPanel", self.Scroll)
        self.Footer:Dock(TOP)
        self.Footer:SetTall(0)
        self.Footer.Paint = function() end

        hook.Add("TBH.ClientListChanged", self.RefreshHook, function()
            if not IsValid(self) then return end
            timer.Create(self.RefreshHook, 0.4, 1, function()
                if IsValid(self) then self:Refresh() end
            end)
        end)

        self:Refresh()
    end

    function PANEL:OnRemove()
        hook.Remove("TBH.ClientListChanged", self.RefreshHook)
        timer.Remove(self.RefreshHook)
        timer.Remove(self.RefreshHook .. ".search")
    end

    function PANEL:Collect()
        local out = {}
        for _, a in ipairs((engine and engine.GetAddons and engine.GetAddons()) or {}) do
            local id = tostring(a.wsid or "")
            if TBH.IsValidWSID(id) then
                out[#out + 1] = {
                    wsid    = id,
                    title   = tostring(a.title or id),
                    enabled = a.mounted == true,
                    isMap   = HasMapTag(a.tags),
                    file    = a.file,
                }
            end
        end
        return out
    end

    function PANEL:Refresh()
        if not (IsValid(self.Grid) and IsValid(self.Footer)) then return end
        local ok, err = pcall(function() self:DoRefresh() end)
        if not ok then
            TBH.LogError("Installed Addons refresh failed: " .. tostring(err))
        end
    end

    function PANEL:DoRefresh()
        for _, card in ipairs(self.Cards) do
            if IsValid(card) then card:Remove() end
        end
        self.Cards = {}
        self.Footer:Clear()
        self.Footer:SetTall(0)

        local all = self:Collect()
        local list = {}
        local q = self.Search or ""

        for _, a in ipairs(all) do
            local hot = Hotloaded(a.wsid)
            local pass = (self.Filter == "all")
                or (self.Filter == "off" and not a.enabled and not hot)
                or (self.Filter == "on" and a.enabled)
                or (self.Filter == "hot" and hot)
                or (self.Filter == "map" and a.isMap)

            if pass and (q == "" or string_find(string_lower(a.title), q, 1, true) or string_find(a.wsid, q, 1, true)) then
                list[#list + 1] = a
            end
        end

        for _, a in ipairs(list) do
            a._open = (not a.enabled and not Hotloaded(a.wsid)) and 0 or 1
            a._name = string_lower(a.title)
        end

        table.sort(list, function(x, y)
            if x._open ~= y._open then return x._open < y._open end
            if x._name ~= y._name then return x._name < y._name end
            return x.wsid < y.wsid
        end)

        self.CountText = #list .. " of " .. #all .. " addons shown"

        local shown = math.min(#list, self.Limit)
        for i = 1, shown do
            self.Cards[#self.Cards + 1] = self:MakeCard(list[i])
        end

        if #list == 0 then
            self.Footer:SetTall(44)
            self.Footer.Paint = function(_, _, h)
                draw.SimpleText("No addons match this filter.", "TBH.Body", 6, h / 2, TBH.Colors.textdim, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
            end
        elseif #list > shown then
            self.Footer:SetTall(46)
            self.Footer.Paint = function() end

            local more = vgui.Create("DButton", self.Footer)
            more:SetPos(0, 6)
            more:SetSize(260, 34)
            more:SetText("")
            more.Paint = function(btn, w, h)
                draw.RoundedBox(6, 0, 0, w, h, btn:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bgPanel)
                draw.SimpleText("show " .. math.min(PAGE, #list - shown) .. " more (" .. (#list - shown) .. " left)", "TBH.Small", w / 2, h / 2, TBH.Colors.text, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
            more.DoClick = function()
                self.Limit = self.Limit + PAGE
                self:Refresh()
            end
        end

        self.Grid:InvalidateLayout(true)
        self.Scroll:InvalidateLayout(true)
    end

    function PANEL:MakeCard(a)
        local card = vgui.Create("DPanel", self.Grid)
        card:SetSize(CARD_W, CARD_H)

        TBH.FetchAddonMeta(a.wsid)

        local line1, line2 = Wrap2(a.title, 25)
        local iw, ih = CARD_W - 12, math.floor((CARD_W - 12) * 9 / 16)

        local thumb = vgui.Create("DPanel", card)
        thumb:SetPos(6, 6)
        thumb:SetSize(iw, ih)
        thumb:SetMouseInputEnabled(false)
        thumb:SetKeyboardInputEnabled(false)
        thumb.Paint = function(_, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bg)

            local info = TBH.GetAddonPreviewInfo and TBH.GetAddonPreviewInfo(a.wsid) or nil
            if info and info.material then
                surface.SetMaterial(info.material)
                surface.SetDrawColor(255, 255, 255, 255)
                surface.DrawTexturedRect(0, 0, w, h)
            elseif info and info.isHTML then
                draw.SimpleText(string_upper(info.imageKind or "gif") .. " preview...", "TBH.Small", w / 2, h / 2, TBH.Colors.accent, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            else
                local m = TBH.Client.Meta and TBH.Client.Meta[a.wsid]
                local txt = (m and (m.imageFailed or (m.fetched and not m.imageFile and not m.preview_url)))
                    and "no preview" or "loading preview..."
                draw.SimpleText(txt, "TBH.Small", w / 2, h / 2, TBH.Colors.dim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
        end
        thumb.PaintOver = function(_, w, h)
            if a.isMap then
                draw.RoundedBox(8, 6, 6, 36, 18, TBH.Colors.accent)
                draw.SimpleText("MAP", "TBH.Small", 24, 15, Color(14, 26, 12), TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
            local info = TBH.GetAddonPreviewInfo and TBH.GetAddonPreviewInfo(a.wsid) or nil
            if info and info.isAnimated then
                draw.RoundedBox(4, w - 32, h - 18, 28, 14, Color(0, 0, 0, 175))
                draw.SimpleText("GIF", "TBH.Small", w - 18, h - 11, TBH.Colors.accent, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            end
        end
        TBH.AttachAnimatedThumb(thumb, a.wsid, { scroll = self.Scroll })

        card.Paint = function(c, w, h)
            draw.RoundedBox(8, 0, 0, w, h, c:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bgPanel)

            local ty = 6 + ih + 6
            draw.SimpleText(line1, "TBH.Body", 8, ty, TBH.Colors.text)
            if line2 ~= "" then draw.SimpleText(line2, "TBH.Body", 8, ty + 16, TBH.Colors.text) end

            local status, color = "not loaded", TBH.Colors.textdim
            if Hotloaded(a.wsid) then
                status, color = "hotloaded this session", TBH.Colors.ok
            elseif a.enabled then
                status, color = "enabled normally", TBH.Colors.info
            end

            draw.RoundedBox(4, 8, h - 55, 8, 8, color)
            draw.SimpleText(status, "TBH.Small", 22, h - 59, color)
        end

        local star = vgui.Create("DButton", card)
        star:SetPos(CARD_W - 34, 10)
        star:SetSize(24, 24)
        star:SetText("")
        star:SetTooltip("Pin to your Hotloader list")
        star.Paint = function(btn, w, h)
            local pinned = TBH.Client.Favorites and TBH.Client.Favorites[a.wsid]
            draw.RoundedBox(12, 0, 0, w, h, Color(0, 0, 0, btn:IsHovered() and 200 or 140))
            draw.SimpleText("*", "TBH.Header", w / 2, h / 2 + 3, pinned and TBH.Colors.warn or TBH.Colors.textdim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
        end
        star.DoClick = function()
            if TBH.Client.Favorites and TBH.Client.Favorites[a.wsid] then
                TBH.ToggleFavorite(a.wsid)
            else
                TBH.PinAddon(a.wsid, a.title, a.isMap)
            end
        end

        local live = Hotloaded(a.wsid)
        local buttons = {}

        if a.isMap and not a.enabled then
            buttons[#buttons + 1] = { "LOAD MAP", function() TBH.LoadMapForAddon(a.wsid, a.title) end, true }
        end
        if not a.enabled and not live then
            buttons[#buttons + 1] = { "HOTLOAD", function() TBH.RequestHotload(a.wsid, a.title) end, not a.isMap }
        end

        local count = #buttons
        if count > 0 then
            local bw = math.floor((CARD_W - 16 - (count - 1) * 6) / count)
            for i, def in ipairs(buttons) do
                local btn = vgui.Create("DButton", card)
                btn:SetPos(8 + (i - 1) * (bw + 6), CARD_H - 34)
                btn:SetSize(bw, 26)
                btn:SetText(def[1])
                btn:SetFont("TBH.Small")
                btn:SetColor(def[3] and Color(14, 26, 12) or TBH.Colors.text)
                btn.Paint = function(b, w, h)
                    if def[3] then
                        draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.accent)
                        if b:IsHovered() then draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.tag) end
                    else
                        draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
                        if b:IsHovered() then draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline) end
                    end
                end
                btn.DoClick = def[2]
            end
        end

        card.OnMousePressed = function(_, code)
            if code ~= MOUSE_RIGHT then return end

            local menu = DermaMenu()
            menu:AddOption("Show Content In Addon", function()
                TBH.FS.ShowAddonContent(a.title, a.wsid, a.file or TBH.FS.FindGMA(a.wsid), true)
            end):SetIcon("icon16/folder_explore.png")
            menu:AddOption("Copy Workshop ID", function() SetClipboardText(a.wsid) end):SetIcon("icon16/page_copy.png")
            menu:AddOption("Open page in the Workshop browser", function()
                TBH.OpenBrowserFromMenu(TBH.WorkshopURL(a.wsid))
            end):SetIcon("icon16/world.png")
            menu:Open()
        end

        return card
    end

    vgui.Register("TBH.InstalledPage", PANEL, "EditablePanel")
end

--------------------------------------------------------------------------------
-- HOTLOADER TAB WRAPPER: HOTLOADER | WORKSHOP BROWSER
--------------------------------------------------------------------------------

do
    local PANEL = {}

    function PANEL:Init()
        self.Mode = "home"

        local bar = vgui.Create("DPanel", self)
        bar:Dock(TOP)
        bar:SetTall(38)
        bar:DockMargin(0, 0, 0, 6)
        bar.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
        end

        local function Segment(mode, text, icon, wide)
            local btn = vgui.Create("DButton", bar)
            btn:Dock(LEFT)
            btn:SetWide(wide)
            btn:DockMargin(5, 5, 0, 5)
            btn:SetText("")
            local iconMat = TBH.GetIcon(icon)
            btn.Paint = function(b, w, h)
                local active = self.Mode == mode
                draw.RoundedBox(5, 0, 0, w, h, active and TBH.Colors.accent or (b:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bg))

                local col = active and Color(14, 26, 12) or TBH.Colors.textdim
                if iconMat then
                    surface.SetMaterial(iconMat)
                    surface.SetDrawColor(255, 255, 255, active and 255 or 170)
                    surface.DrawTexturedRect(12, h / 2 - 8, 16, 16)
                end
                draw.SimpleText(text, "TBH.Body", 36, h / 2, col, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
            end
            btn.DoClick = function() self:SetMode(mode) end
            return btn
        end

        Segment("home", "HOTLOADER", "icon16/lightning.png", 150)
        Segment("browser", "WORKSHOP BROWSER", "icon16/world.png", 200)

        bar.PaintOver = function(_, w, h)
            local hint = (self.Mode == "browser")
                and "browse the Workshop - every addon page has a HOTLOAD button"
                or "paste a link, batch import, pin addons, or save session profiles"
            draw.SimpleText(hint, "TBH.Small", w - 12, h / 2, TBH.Colors.dim, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
        end

        self.Home = vgui.Create("TBH.MenuPage", self)
        self.Home:Dock(FILL)
        self.Home:DockPadding(8, 8, 8, 8)

        TBH.HotloaderTab = self
    end

    function PANEL:EnsureBrowser()
        if IsValid(self.BrowserHolder) then return end

        self.BrowserHolder = vgui.Create("EditablePanel", self)
        self.BrowserHolder:Dock(FILL)
        self.BrowserHolder:DockPadding(4, 4, 4, 4)
        self.BrowserHolder:SetVisible(false)

        self.Browser = vgui.Create("TBH.BrowserPanel", self.BrowserHolder)
        self.Browser:Dock(FILL)

        TBH.BrowserTabPage = self.BrowserHolder
    end

    function PANEL:SetMode(mode)
        self.Mode = mode

        if mode == "browser" then
            self:EnsureBrowser()
            self.Home:SetVisible(false)
            self.BrowserHolder:SetVisible(true)
        else
            self.Home:SetVisible(true)
            if IsValid(self.BrowserHolder) then self.BrowserHolder:SetVisible(false) end
        end

        self:InvalidateLayout(true)
    end

    function PANEL:ShowBrowser(url)
        self:SetMode("browser")
        if url and IsValid(self.Browser) then
            self.Browser:Navigate(url)
        end
    end

    function PANEL:OnRemove()
        if TBH.HotloaderTab == self then TBH.HotloaderTab = nil end
        if TBH.BrowserTabPage == self.BrowserHolder then TBH.BrowserTabPage = nil end
    end

    vgui.Register("TBH.HotloaderTab", PANEL, "EditablePanel")
end

--------------------------------------------------------------------------------
-- Spawnmenu creation tab registration + pin debug
--------------------------------------------------------------------------------

local function RegisterSpawnTabs()
    spawnmenu.AddCreationTab("Hotloader", function()
        local page = vgui.Create("TBH.HotloaderTab")
        page:DockPadding(0, 0, 0, 0)
        return page
    end, "icon16/lightning.png", 300, "Hotloader - hotload any Workshop addon mid-game, browse the Workshop, pin addons and maps")

    spawnmenu.AddCreationTab("Installed Addons", function()
        return vgui.Create("TBH.InstalledTab")
    end, "icon16/package.png", 302, "Installed Addons - your Workshop addons (hotload any of them) and the folders in garrysmod/addons")
end

pcall(RegisterSpawnTabs)
hook.Add("AddToolMenuTabs", "TBH.SpawnMenuTab", RegisterSpawnTabs)

concommand.Add("hotloader_pin_debug", function()
    local page = TBH.BrowserTabPage
    local sm = TBH.GetSpawnMenuPanel()

    local pageVis = IsValid(page) and page:IsVisible() or false
    local smVis = IsValid(sm) and sm:IsVisible() or false

    local hangOpen = "?"
    if IsValid(sm) then
        local ok, v = pcall(sm.GetHangOpen, sm)
        if ok then hangOpen = tostring(v) end
    end

    local kbFocus = "none"
    local focused = vgui.GetKeyboardFocus()
    if IsValid(focused) then
        kbFocus = tostring(focused:GetClassName())
    end

    local activeTab = "?"
    if IsValid(sm) and IsValid(sm.CreateMenu) then
        local okT, tab = pcall(sm.CreateMenu.GetActiveTab, sm.CreateMenu)
        if okT and IsValid(tab) then
            local okN, name = pcall(tab.GetText, tab)
            if okN and isstring(name) then activeTab = name end
        end
    end

    TBH.Msg("pin debug: browserPageValid=" .. tostring(IsValid(page))
        .. " | pageVisible=" .. tostring(pageVis)
        .. " | spawnmenuValid=" .. tostring(IsValid(sm))
        .. " | menuVisible=" .. tostring(smVis)
        .. " | hangOpen=" .. hangOpen
        .. " | keyboardFocus=" .. kbFocus
        .. " | activeCreationTab=" .. activeTab)
end)

--------------------------------------------------------------------------------
-- Utilities > Hotloader > Settings & Info
--------------------------------------------------------------------------------

hook.Add("AddToolMenuCategories", "TBH.ToolCategories", function()
    spawnmenu.AddToolCategory("Utilities", "Hotloader", "Hotloader")
end)

hook.Add("PopulateToolMenu", "TBH.ToolMenuOptions", function()
    spawnmenu.AddToolMenuOption("Utilities", "Hotloader", "hotloader_settings", "Settings & Info", "", "", function(panel)
        panel:ClearControls()

        local function Section(title, open)
            local form = vgui.Create("DForm", panel)
            form:SetName(title)
            form:SetExpanded(open and true or false)
            panel:AddItem(form)
            return form
        end

        -- 1. Status
        local status = Section("Status", true)
        status:Help("Hotloader V." .. TBH.Version .. " - modular Workshop & ULib/ULX hotloader.")

        local hotloaded = 0
        for _, m in pairs(TBH.Client.Mounted or {}) do
            if istable(m) and not m.unloaded then hotloaded = hotloaded + 1 end
        end

        local info = TBH.ServerInfo
        if info then
            local permText = "everyone"
            if info.permission == 1 then permText = "admins" end
            if info.permission == 2 then permText = "superadmins" end

            status:Help("Server: hotloading allowed for " .. permText .. ", requirement chains "
                .. (info.requirements and "ON" or "OFF") .. ".")
        else
            status:Help("Waiting for server info...")
        end

        status:Help(hotloaded .. " addon(s) hotloaded this session.")
        status:ControlHelp("Server owners can change settings with: hotloader_requirements, hotloader_max_files, hotloader_timeout, hotloader_cooldown, hotloader_latesync, hotloader_announce")

        -- 2. ULib / ULX Compatibility
        local ulibSec = Section("ULib / ULX Compatibility", true)
        local st = (TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.GetStatus)
            and TBH.Compat.ULib.GetStatus()
            or nil

        if st then
            ulibSec:Help(string.format("Client: ULib=%s | ULX=%s | XGUI=%s",
                st.ulibLoaded and "ACTIVE" or "not loaded",
                st.ulxLoaded and "ACTIVE" or "not loaded",
                st.xguiLoaded and "ACTIVE" or "not loaded"))
            ulibSec:Help(string.format("Hook Lib: %s | Reinits: %d | Modules Executed: %d",
                st.hasULibHookLib and "ULib Priority Hooks" or "Standard GMod Hooks",
                st.reinitCount or 0,
                st.loadedModules or 0))
            ulibSec:Help(string.format("Active Hooks: %d total (MON_HI=%d, HI=%d, NORM=%d, LO=%d, MON_LO=%d)",
                st.hookCounts.total or 0,
                st.hookCounts[-2] or 0, st.hookCounts[-1] or 0,
                st.hookCounts[0] or 0, st.hookCounts[1] or 0, st.hookCounts[2] or 0))
        else
            ulibSec:Help("ULib compatibility layer initialized.")
        end

        local reinitBtn = ulibSec:Button("Re-initialize ULib Hooks Safely")
        reinitBtn.DoClick = function()
            if TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.ReinitHooks then
                local migrated = TBH.Compat.ULib.ReinitHooks()
                TBH.NotifyLocally("ULib hooks safely re-initialized (" .. tostring(migrated) .. " migrated/verified).", 1)
            end
        end

        ulibSec:Button("Print Full ULib Status", "hotloader_ulib_status")
        ulibSec:ControlHelp("Hotloading ULib/ULX automatically preserves hook priorities across all active bundles and executes ulib/modules, ulx/modules, and XGUI modules.")

        -- 3. Quick actions
        local actions = Section("Quick actions", true)
        actions:Button("Open Batch URL/ID Importer...", "hotloader_batch")
        actions:Button("Open the Workshop browser in a window", "hotloader_browser")
        actions:Button("Re-sync all hotloaded addons", "hotloader_resync")
        actions:Button("Show conflict report", "hotloader_conflicts")
        actions:Button("Show bundle profiler stats", "hotloader_stats")
        actions:Button("Fix Dupes / Saves tabs (reload their pages)", "hotloader_fix_tabs")
        actions:Button("Show welcome hints again", "hotloader_give_hints")

        -- 4. Automation
        local auto = Section("Automation", true)
        auto:CheckBox("Auto-Hotload on Subscribe", "hotloader_autosubscribe")
        auto:ControlHelp("Subscribing to a NEW addon in-game requests a hotload for it.")
        auto:CheckBox("Enable Addons", "hotloader_enableaddons")
        auto:ControlHelp("Turning an addon back ON in the Addons menu hotloads it.")
        auto:CheckBox("Keep Browser Logins Across Restarts", "hotloader_browser_persist")
        auto:ControlHelp("Saves Hotloader Browser logins/storage across game restarts.")
        auto:CheckBox("Welcome hints", "hotloader_hints")

        -- 5. Appearance - accent color
        local look = Section("Appearance - accent color", true)
        look:Help("Pick an accent color. The whole UI re-themes as you pick: tabs, Browser, and hints.")

        local mixer = vgui.Create("DColorMixer", look)
        mixer:SetPalette(false)
        mixer:SetAlphaBar(false)
        mixer:SetWangs(true)
        mixer:Dock(TOP)
        mixer:SetTall(180)
        look:AddItem(mixer)

        local cur = TBH.Colors.accent or Color(94, 168, 62)
        local seeding = true
        mixer:SetColor(Color(cur.r, cur.g, cur.b))
        seeding = false

        mixer.ValueChanged = function(_, col)
            if seeding or not istable(col) then return end
            local r = math.floor(math.Clamp(tonumber(col.r) or 0, 0, 255))
            local g = math.floor(math.Clamp(tonumber(col.g) or 0, 0, 255))
            local b = math.floor(math.Clamp(tonumber(col.b) or 0, 0, 255))
            RunConsoleCommand("hotloader_theme_accent_r", r)
            RunConsoleCommand("hotloader_theme_accent_g", g)
            RunConsoleCommand("hotloader_theme_accent_b", b)
            TBH.QueueThemeReload()
        end

        local resetAccent = look:Button("Reset to default neon-green")
        resetAccent.DoClick = function()
            RunConsoleCommand("hotloader_theme_accent_r", 94)
            RunConsoleCommand("hotloader_theme_accent_g", 168)
            RunConsoleCommand("hotloader_theme_accent_b", 62)
            seeding = true
            mixer:SetColor(Color(94, 168, 62))
            seeding = false
            TBH.QueueThemeReload()
        end

        -- 6. Appearance - background image
        local bg = Section("Appearance - background image", false)
        bg:Help("Recommended size: 1920x1080 (16:9). Stretched to fill the menu.")
        bg:ControlHelp("Put a .png or .jpg in garrysmod/data and press Browse, or type its path.")

        local bgEntry = bg:TextEntry("Image path")
        if TBH.CVarThemeBgImage and IsValid(bgEntry) then
            bgEntry:SetText(TBH.CVarThemeBgImage:GetString() or "")
        end

        local function ApplyBackground()
            local txt = string.Trim(bgEntry:GetText() or "")
            if TBH.CVarThemeBgImage then
                RunConsoleCommand("hotloader_theme_bg", txt)
            end

            TBH.LoadThemeBackground(true)
            hook.Run("TBH.ClientListChanged")

            if txt == "" then
                TBH.NotifyLocally("Background image removed.", 0, 5)
            elseif TBH.Theme.bgMaterial then
                TBH.NotifyLocally("Background image applied!", 1, 5)
            end
        end

        local browseBtn = bg:Button("Browse .png / .jpg in garrysmod/data...")
        browseBtn.DoClick = function()
            TBH.OpenBgImagePicker(function(picked)
                if IsValid(bgEntry) then bgEntry:SetText(picked) end
            end)
        end

        local applyBg = bg:Button("Apply background image")
        applyBg.DoClick = ApplyBackground

        bg:NumSlider("Transparency (0 = invisible, 255 = solid)", "hotloader_theme_alpha", 0, 255, 0)

        -- 7. Diagnostics
        local diag = Section("Diagnostics", false)
        diag:CheckBox("Verbose hotload logs in console", "hotloader_logs")
        diag:CheckBox("Verbose debug log to .txt file", "hotloader_verbose_log")
        diag:ControlHelp("Off by default. Writes detail to garrysmod/data/hotloader_crash_log_client.txt.")

        -- 8. Tips
        local tips = Section("Tips", false)
        tips:Help("Hotloaded tools appear in the tool menu after spawnmenu refresh (or run: gmod_tool <toolname>).")
        tips:Help("GModPatchTool gives GMod a modern web engine for the Hotloader Browser: github.com/solsticegamestudios/GModPatchTool")
    end)
end)

--------------------------------------------------------------------------------
-- Window & Batch Importer console commands
--------------------------------------------------------------------------------

concommand.Add("hotloader_batch", function()
    TBH.OpenBatchImporterModal()
end)

concommand.Add("hotloader_menu", function()
    if IsValid(TBH.MenuFrame) then
        if TBH.MenuFrame.SetVisible then TBH.MenuFrame:SetVisible(true) end
        TBH.MenuFrame:MakePopup()
        TBH.MenuFrame:RequestFocus()
        return
    end

    local frame = vgui.Create("DFrame")
    TBH.MenuFrame = frame
    frame:SetTitle("  Hotloader V." .. TBH.Version)
    frame:SetSize(math.min(ScrW() - 60, 800), math.min(ScrH() - 60, 680))
    frame:Center()
    frame:MakePopup()
    frame:SetSizable(true)
    frame:SetDeleteOnClose(true)

    local page = vgui.Create("TBH.MenuPage", frame)
    page:Dock(FILL)
    page:DockPadding(10, 10, 10, 10)
end)
