-- Filesystem addons browser, GMA inspector (using fast TBH.ReadGMACString),
-- code/VMT editor, audio player with FFT + Global Play, image viewer & RT painter
-- (with capped checkerboard grid), 3D model inspector, and Installed Addons tab wrapper.

if not CLIENT then return end

local string_find   = string.find
local string_match  = string.match
local string_gsub   = string.gsub
local string_sub    = string.sub
local string_gmatch = string.gmatch
local string_lower  = string.lower
local string_upper  = string.upper
local string_char   = string.char

TBH.FS = TBH.FS or {}
TBH.CVarFSAutoApply = GetConVar("hotloader_fs_autoapply")
    or CreateClientConVar("hotloader_fs_autoapply", "1", true, false,
        "Re-apply your saved painted materials (data/hotloader_fs/paint) when you join a server")

do
    local FS = TBH.FS

    FS.DataDir    = "hotloader_fs"
    FS.Applied    = FS.Applied or {}
    FS.PaintState = FS.PaintState or {}
    FS.Counter    = FS.Counter or 0

    surface.CreateFont("TBH.Code", { font = "Courier New", size = 15, weight = 500, extended = true })

    local TEXT_EXT = {
        lua = true, txt = true, json = true, vmt = true, cfg = true, properties = true, md = true,
        ini = true, vdf = true, qc = true, csv = true, xml = true, html = true, js = true, css = true,
        log = true, kv = true, res = true, lst = true, rad = true, vmf = true, scenes = true, yml = true,
    }
    local AUDIO_EXT = { wav = true, mp3 = true, ogg = true }
    local IMAGE_EXT = { vtf = true, png = true, jpg = true, jpeg = true }

    local ICONS = {
        lua  = "icon16/page_white_code.png",
        vmt  = "icon16/page_white_gear.png",
        vtf  = "icon16/picture.png",
        png  = "icon16/picture.png",
        jpg  = "icon16/picture.png",
        jpeg = "icon16/picture.png",
        wav  = "icon16/sound.png",
        mp3  = "icon16/sound.png",
        ogg  = "icon16/sound.png",
        mdl  = "icon16/box.png",
        gma  = "icon16/package.png",
    }

    function FS.Ext(name)
        return string_lower(string_match(name or "", "%.([%w_]+)$") or "")
    end

    function FS.Icon(ext, isDir)
        local path = isDir and "icon16/folder.png"
            or (ICONS[ext] or (TEXT_EXT[ext] and "icon16/page_white_text.png") or "icon16/page_white.png")
        return TBH.GetIcon(path)
    end

    function FS.FormatSize(n)
        n = tonumber(n) or 0
        if n < 1024 then return n .. " B" end
        if n < 1048576 then return string.format("%.1f KB", n / 1024) end
        return string.format("%.1f MB", n / 1048576)
    end

    local WRITABLE_EXT = {
        txt = true, dat = true, json = true, xml = true, csv = true,
        jpg = true, jpeg = true, png = true, vtf = true, vmt = true,
        mp3 = true, wav = true, ogg = true,
    }

    function FS.WritablePath(path)
        if WRITABLE_EXT[FS.Ext(path)] then return path end
        return path .. ".txt"
    end

    function FS.Fit(font, text, maxW)
        text = tostring(text or "")
        surface.SetFont(font)
        if surface.GetTextSize(text) <= maxW then return text end

        while #text > 4 and surface.GetTextSize(text .. "...") > maxW do
            text = string_sub(text, 1, #text - math.max(1, math.floor(#text * 0.06)))
        end

        return text .. "..."
    end

    function FS.SafeName(path)
        path = string_gsub(path, "%.%.+", "_")
        return (string_gsub(path, "[^%w_%-%./]", "_"))
    end

    function FS.EnsureDir(dirPath)
        local cur = ""
        for part in string_gmatch(dirPath, "[^/]+") do
            cur = (cur == "") and part or (cur .. "/" .. part)
            if not file.IsDir(cur, "DATA") then file.CreateDir(cur) end
        end
    end

    function FS.Notify(msg, level)
        TBH.NotifyLocally(msg, level or 0, 5)
    end

    function FS.Button(parent, text, wide, doClick, primary)
        local b = vgui.Create("DButton", parent)
        b:Dock(LEFT)
        b:SetWide(wide)
        b:DockMargin(0, 0, 6, 0)
        b:SetText(text)
        b:SetFont("TBH.Small")
        b:SetColor(primary and Color(14, 26, 12) or TBH.Colors.text)
        b.Paint = function(btn, w, h)
            local col = primary and TBH.Colors.accent or TBH.Colors.bgPanel2
            if not btn:IsEnabled() then col = TBH.Colors.bg end
            draw.RoundedBox(4, 0, 0, w, h, col)
            if btn.Active then draw.RoundedBox(4, 0, 0, w, h, Color(255, 255, 255, 40)) end
            if btn:IsHovered() and btn:IsEnabled() then draw.RoundedBox(4, 0, 0, w, h, Color(255, 255, 255, 20)) end
        end
        b.DoClick = doClick
        return b
    end

    function FS.Toolbar(parent, height)
        local bar = vgui.Create("DPanel", parent)
        bar:Dock(TOP)
        bar:SetTall(height or 36)
        bar:DockPadding(6, 5, 6, 5)
        bar.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
        end
        return bar
    end

    function FS.Toggle(parent, text, wide, default, onChange)
        local b
        b = FS.Button(parent, text, wide, function()
            b.On = not b.On
            b.Active = b.On
            if onChange then onChange(b.On) end
        end, false)
        b.On = default and true or false
        b.Active = b.On
        return b
    end

    ----------------------------------------------------------------------
    -- Fast GMA directory table reader (no char-by-char f:Read(1) allocs)
    ----------------------------------------------------------------------
    FS.GMA_IDS = { "GAME", "MOD", "WORKSHOP", "DOWNLOAD", "THIRDPARTY", "BASE_PATH" }

    function FS.OpenGMA(path)
        local variants = { path, "workshop/" .. path, "steamapps/workshop/" .. path }

        for _, p in ipairs(variants) do
            for _, id in ipairs(FS.GMA_IDS) do
                local ok, f = pcall(file.Open, p, "rb", id)
                if ok and f then return f, id, p end
            end
        end
    end

    function FS.ListGMA(path)
        local f = FS.OpenGMA(path)
        if not f then
            return nil, "Lua cannot open " .. tostring(path) .. " (tried GAME, MOD, WORKSHOP, DOWNLOAD, THIRDPARTY and BASE_PATH)"
        end

        local ok, res = pcall(function()
            if f:Read(4) ~= "GMAD" then error("not a gma file") end
            f:Skip(1 + 8 + 8) -- version, steamid, timestamp

            while not f:EndOfFile() do
                if TBH.ReadGMACString(f, 1024) == "" then break end
            end

            TBH.ReadGMACString(f, 1024) -- title
            TBH.ReadGMACString(f, 4096) -- description
            TBH.ReadGMACString(f, 1024) -- author
            f:Skip(4)                   -- addon version

            local list = {}
            while not f:EndOfFile() and #list < 200000 do
                local num = f:ReadULong()
                if not num or num == 0 then break end
                local name = TBH.ReadGMACString(f, 4096)
                local lo, hi = f:ReadULong() or 0, f:ReadULong() or 0
                f:Skip(4) -- crc
                list[#list + 1] = { path = string_lower(name), size = lo + hi * 4294967296 }
            end

            table.sort(list, function(a, b) return a.path < b.path end)
            return list
        end)

        f:Close()
        if not ok then return nil, tostring(res) end
        return res
    end

    ----------------------------------------------------------------------
    -- Saved paint index (data/hotloader_fs/edits.json)
    ----------------------------------------------------------------------
    function FS.LoadEdits()
        local raw = file.Read(FS.DataDir .. "/edits.json", "DATA")
        local tbl = isstring(raw) and util.JSONToTable(raw) or nil
        if not istable(tbl) then tbl = {} end
        tbl.paints = istable(tbl.paints) and tbl.paints or {}
        return tbl
    end

    function FS.SaveEdits(tbl)
        FS.EnsureDir(FS.DataDir)
        file.Write(FS.DataDir .. "/edits.json", util.TableToJSON(tbl, true))
    end

    function FS.PaintPath(matRel)
        return FS.DataDir .. "/paint/" .. string_gsub(matRel, "[^%w_%-]", "_") .. ".png"
    end

    function FS.ApplyTexture(matRel, tex)
        local m = Material(matRel)
        if not m or m:IsError() then return false, "material '" .. matRel .. "' is not loaded" end

        if not FS.Applied[matRel] then
            FS.Applied[matRel] = { orig = m:GetTexture("$basetexture") }
        end

        m:SetTexture("$basetexture", tex)
        return true
    end

    function FS.RestoreTexture(matRel)
        local a = FS.Applied[matRel]
        if not a then return false end

        local m = Material(matRel)
        if m and not m:IsError() and a.orig then
            m:SetTexture("$basetexture", a.orig)
        end

        FS.Applied[matRel] = nil
        return true
    end

    function FS.ApplySavedPaints()
        local edits = FS.LoadEdits()
        local n = 0

        for matRel, png in pairs(edits.paints) do
            if isstring(png) and file.Exists(png, "DATA") then
                local ok = pcall(function()
                    local src = Material("../data/" .. png, "smooth")
                    if not src or src:IsError() then return end
                    local tex = src:GetTexture("$basetexture")
                    if tex and FS.ApplyTexture(matRel, tex) then n = n + 1 end
                end)
                if not ok then TBH.Verbose("FS: saved paint failed for " .. tostring(matRel)) end
            end
        end

        return n
    end

    timer.Simple(5, function()
        if TBH.CVarFSAutoApply and TBH.CVarFSAutoApply:GetBool() then
            local n = FS.ApplySavedPaints()
            if n > 0 then TBH.Msg("Re-applied " .. n .. " saved painted material(s)") end
        end
    end)

    concommand.Add("hotloader_fs_applypaints", function()
        FS.Notify("Re-applied " .. FS.ApplySavedPaints() .. " saved painted material(s)", 1)
    end)

    ----------------------------------------------------------------------
    -- Live .vmt applicator
    ----------------------------------------------------------------------
    local TEXTURE_KEYS = {
        ["$basetexture"] = true, ["$basetexture2"] = true, ["$bumpmap"] = true, ["$bumpmap2"] = true,
        ["$normalmap"] = true, ["$detail"] = true, ["$envmap"] = true, ["$envmapmask"] = true,
        ["$lightwarptexture"] = true, ["$phongexponenttexture"] = true, ["$selfillummask"] = true,
        ["$blendmodulatetexture"] = true, ["$texture2"] = true, ["$iris"] = true, ["$lightmap"] = true,
    }

    function FS.ApplyVMT(matRel, text)
        local m = Material(matRel)
        if not m or m:IsError() then return false, "material '" .. matRel .. "' is not loaded in the game" end

        local kv = util.KeyValuesToTable(text, false, true)
        if not istable(kv) then return false, "vmt could not be parsed" end

        local params
        for _, v in pairs(kv) do
            if istable(v) then
                params = v
                break
            end
        end
        if not params then return false, "vmt has no shader block" end

        local count = 0
        for key, value in pairs(params) do
            key = string_lower(tostring(key))
            if string_sub(key, 1, 1) == "$" or string_sub(key, 1, 1) == "%" then
                local okSet = pcall(function()
                    if TEXTURE_KEYS[key] and isstring(value) then
                        m:SetTexture(key, value)
                    elseif istable(value) then
                        return
                    elseif isstring(value) and (string_match(value, "^%s*%[.+%]%s*$") or string_match(value, "^%s*{.+}%s*$")) then
                        local nums = {}
                        for n in string_gmatch(value, "[%-%.%d]+") do nums[#nums + 1] = tonumber(n) or 0 end
                        if #nums >= 3 then m:SetVector(key, Vector(nums[1], nums[2], nums[3])) end
                    elseif tonumber(value) then
                        local num = tonumber(value)
                        if num == math.floor(num) then m:SetInt(key, num) else m:SetFloat(key, num) end
                    elseif isstring(value) then
                        m:SetString(key, value)
                    end
                end)
                if okSet then count = count + 1 end
            end
        end

        pcall(m.Recompute, m)
        return true, "applied " .. count .. " parameter(s) to " .. matRel
    end

    ----------------------------------------------------------------------
    -- Slider widget (TBH.FSSlider)
    ----------------------------------------------------------------------
    do
        local SL = {}

        function SL:Init()
            self.Min, self.Max, self.Value = 0, 1, 0
            self:SetCursor("hand")
        end

        function SL:SetRange(a, b) self.Min, self.Max = a, b end
        function SL:SetValue(v) self.Value = math.Clamp(v, self.Min, self.Max) end
        function SL:GetValue() return self.Value end

        function SL:Update()
            local x = self:CursorPos()
            local frac = math.Clamp(x / math.max(1, self:GetWide()), 0, 1)
            local v = self.Min + (self.Max - self.Min) * frac
            if self.Step then v = math.Round(v / self.Step) * self.Step end
            self.Value = v
            if self.OnValue then self:OnValue(v) end
        end

        function SL:OnMousePressed()
            self.Drag = true
            self:MouseCapture(true)
            self:Update()
        end

        function SL:OnMouseReleased()
            self.Drag = false
            self:MouseCapture(false)
            if self.OnRelease then self:OnRelease(self.Value) end
        end

        function SL:OnCursorMoved()
            if self.Drag then self:Update() end
        end

        function SL:Paint(w, h)
            local frac = (self.Max > self.Min) and ((self.Value - self.Min) / (self.Max - self.Min)) or 0
            draw.RoundedBox(3, 0, h / 2 - 3, w, 6, TBH.Colors.bg)
            draw.RoundedBox(3, 0, h / 2 - 3, math.max(6, w * frac), 6, TBH.Colors.accent)
            draw.RoundedBox(6, w * frac - 6, h / 2 - 6, 12, 12, TBH.Colors.tag)
        end

        vgui.Register("TBH.FSSlider", SL, "DPanel")
    end

    ----------------------------------------------------------------------
    -- Code / VMT Editor (TBH.FSEditor)
    ----------------------------------------------------------------------
    do
        local ED = {}
        local MAX_EDIT = 200000

        function ED:Init()
            self.Dirty = false
            self.ReadOnly = false
            self.Status = ""
            self.StatusLevel = 0
            self.HookId = "TBH.FSEditor" .. tostring(self)

            self.Bar = FS.Toolbar(self, 36)
            self.Bar:DockMargin(0, 0, 0, 6)

            self.BtnSave = FS.Button(self.Bar, "SAVE  (Ctrl+S)", 110, function() self:Save() end, true)
            self.BtnRun  = FS.Button(self.Bar, "RUN CLIENT", 90, function() self:Run("client") end)
            self.BtnSrv  = FS.Button(self.Bar, "RUN SERVER", 90, function() self:Run("server") end)
            self.TglSave = FS.Toggle(self.Bar, "Run on save", 90, false)
            self.TglLive = FS.Toggle(self.Bar, "Live typing", 90, false, function(on)
                if on then self:ScheduleLive() end
            end)
            self.BtnFind = FS.Button(self.Bar, "Find", 50, function() self:ToggleFind() end)
            self.BtnOrig = FS.Button(self.Bar, "Original", 70, function() self:LoadOriginal() end)

            self.Foot = vgui.Create("DPanel", self)
            self.Foot:Dock(BOTTOM)
            self.Foot:SetTall(24)
            self.Foot:DockMargin(0, 6, 0, 0)
            self.Foot.Paint = function(_, w, h)
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel)
                local col = TBH.Colors.textdim
                if self.StatusLevel == 1 then col = TBH.Colors.ok
                elseif self.StatusLevel == 2 then col = TBH.Colors.error
                elseif self.StatusLevel == 3 then col = TBH.Colors.warn end

                local right = self.PosText or ""
                surface.SetFont("TBH.Small")
                local rw = surface.GetTextSize(right)

                draw.SimpleText(right, "TBH.Small", w - 10, h / 2, TBH.Colors.textdim, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
                draw.SimpleText(FS.Fit("TBH.Small", self.Status, w - rw - 40), "TBH.Small", 10, h / 2, col, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)

                if self.TipFor ~= self.Status then
                    self.TipFor = self.Status
                    self.Foot:SetTooltip(self.Status ~= "" and self.Status or nil)
                end
            end

            self.FindBar = vgui.Create("DPanel", self)
            self.FindBar:Dock(BOTTOM)
            self.FindBar:SetTall(30)
            self.FindBar:DockMargin(0, 6, 0, 0)
            self.FindBar:DockPadding(4, 4, 4, 4)
            self.FindBar:SetVisible(false)
            self.FindBar.Paint = function(_, w, h) draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel) end

            self.FindEntry = vgui.Create("DTextEntry", self.FindBar)
            self.FindEntry:Dock(LEFT)
            self.FindEntry:SetWide(260)
            self.FindEntry:SetFont("TBH.Small")
            self.FindEntry:SetPlaceholderText("find...")
            self.FindEntry.OnEnter = function() self:FindNext() end
            FS.Button(self.FindBar, "Next", 60, function() self:FindNext() end):DockMargin(6, 0, 6, 0)

            self.Entry = vgui.Create("DTextEntry", self)
            self.Entry:Dock(FILL)
            self.Entry:SetMultiline(true)
            self.Entry:SetFont("TBH.Code")
            self.Entry:SetUpdateOnType(true)
            self.Entry:SetEnterAllowed(true)
            if self.Entry.SetMaximumCharCount then self.Entry:SetMaximumCharCount(MAX_EDIT + 20000) end

            self.Entry.Paint = function(e, w, h)
                draw.RoundedBox(4, 0, 0, w, h, Color(12, 15, 13))
                e:DrawTextEntryText(TBH.Colors.text, TBH.Colors.accent, TBH.Colors.tag)
            end

            local oldKey = self.Entry.OnKeyCodeTyped
            self.Entry.OnKeyCodeTyped = function(e, code)
                if input.IsControlDown() then
                    if code == KEY_S then self:Save() return true end
                    if code == KEY_F then self:ToggleFind(true) return true end
                end

                if code == KEY_TAB and not self.ReadOnly then
                    local text = e:GetText()
                    local pos = e:GetCaretPos()
                    e:SetText(string_sub(text, 1, pos) .. "    " .. string_sub(text, pos + 1))
                    e:SetCaretPos(pos + 4)
                    self:OnEdited()
                    return true
                end

                if oldKey then return oldKey(e, code) end
            end

            self.Entry.OnChange = function() self:OnEdited() end
        end

        function ED:SetStatus(msg, level)
            self.Status = msg or ""
            self.StatusLevel = level or 0
        end

        function ED:IsDirty() return self.Dirty end

        function ED:Think()
            if not IsValid(self.Entry) then return end
            if (self.NextPos or 0) > CurTime() then return end
            self.NextPos = CurTime() + 0.2

            local text = self.Entry:GetText()
            local okC, caret = pcall(self.Entry.GetCaretPos, self.Entry)
            if okC and isnumber(caret) then
                local before = string_sub(text, 1, caret)
                local _, lines = string_gsub(before, "\n", "")
                local col = #before - (string_find(before, "\n[^\n]*$") or 0)
                self.PosText = "Ln " .. (lines + 1) .. ", Col " .. (col + 1) .. "   |   " .. #text .. " chars"
            else
                self.PosText = #text .. " chars"
            end
        end

        function ED:Load(info)
            self.Info = info
            self.IsLua = (info.ext == "lua") or (string_sub(string_lower(info.name or ""), -8) == ".lua.txt")
            self.IsVMT = info.ext == "vmt"

            local size = file.Size(info.path, info.id) or 0
            local raw = file.Read(info.path, info.id)

            if not isstring(raw) then
                self.Entry:SetText("")
                self.Entry:SetEditable(false)
                self.ReadOnly = true
                self:SetStatus("Could not read " .. info.path, 2)
                return
            end

            self.Original = raw
            self.EditPath = nil

            if not info.writable then
                local relName = (info.root == "addons") and (string_gsub(info.path, "^addons/", "")) or ((info.tag or "addon") .. "/" .. info.path)
                self.EditPath = FS.WritablePath(FS.DataDir .. "/edits/" .. FS.SafeName(relName))
            end

            self.OutPath = info.writable and FS.WritablePath(info.path) or self.EditPath

            local shown = raw
            local note = ""
            if self.EditPath and file.Exists(self.EditPath, "DATA") then
                local saved = file.Read(self.EditPath, "DATA")
                if isstring(saved) then
                    shown = saved
                    note = "  -  showing your saved edit (Original button = the addon's file)"
                end
            end

            self.SavedShown = (note ~= "")
            self.BtnOrig:SetVisible(self.SavedShown)

            self.ReadOnly = size > MAX_EDIT
            self.Entry:SetText(self.ReadOnly and string_sub(shown, 1, MAX_EDIT) or shown)
            self.Entry:SetEditable(not self.ReadOnly)

            if self.ReadOnly then
                self:SetStatus("File is " .. FS.FormatSize(size) .. " - too big for the editor, showing first " .. FS.FormatSize(MAX_EDIT) .. " read-only", 3)
            elseif #self.Entry:GetText() ~= #shown then
                self.ReadOnly = true
                self.Entry:SetEditable(false)
                self:SetStatus("The text box could not hold the whole file - opened read-only", 3)
            else
                local where = info.writable and ("saves to data/" .. self.OutPath)
                    or ("addon file - SAVE writes a copy to data/" .. self.EditPath)
                self:SetStatus(where .. note, 0)
            end

            self.Dirty = false
            self.BtnSave:SetEnabled(not self.ReadOnly)
            self.BtnRun:SetVisible(self.IsLua)
            self.BtnSrv:SetVisible(self.IsLua)
            self.TglLive:SetVisible(self.IsLua or self.IsVMT)
            self.TglSave:SetText(self.IsVMT and "Apply on save" or "Run on save")
            self.TglSave:SetVisible(self.IsLua or self.IsVMT)
            self.TglSave:SetWide(self.IsVMT and 100 or 90)

            if self.IsLua or self.IsVMT then self:Check() end
        end

        function ED:LoadOriginal()
            if not self.Original then return end
            self.Entry:SetText(self.Original)
            self.Dirty = true
            self:SetStatus("Original text loaded (not saved yet)", 3)
        end

        function ED:LuaRel()
            local inner = self.Info.inner
            return inner and string_match(inner, "^lua/(.+)$") or nil
        end

        function ED:MatRel()
            local inner = self.Info.inner
            return inner and string_match(inner, "^materials/(.+)%.vmt$") or nil
        end

        function ED:Check()
            if not self.IsLua then return true end
            local code = self.Entry:GetText()
            local fn = CompileString(code, "hotloader_fs", false)

            if isstring(fn) then
                self:SetStatus(fn, 2)
                return false, fn
            end

            self:SetStatus("syntax OK", 1)
            return true
        end

        function ED:OnEdited()
            self.Dirty = true
            if self.IsLua or self.IsVMT then
                timer.Create(self.HookId .. "c", 0.35, 1, function()
                    if IsValid(self) then
                        self:Check()
                        if self.TglLive.On then self:ApplyNow(true) end
                    end
                end)
            end
        end

        function ED:ScheduleLive()
            if IsValid(self) and self.TglLive.On then self:ApplyNow(true) end
        end

        function ED:Save()
            if self.ReadOnly then FS.Notify("This file is open read-only", 3) return end

            local info = self.Info
            local text = self.Entry:GetText()
            local out = self.OutPath

            local dir = string_match(out, "^(.*)/[^/]+$")
            if dir then FS.EnsureDir(dir) end

            file.Write(out, text)
            self.Dirty = false

            if file.Exists(out, "DATA") then
                local hint = ""
                if (self.IsLua or self.IsVMT) and not self.TglSave.On then
                    hint = self.IsLua and "  (saved only - RUN CLIENT / RUN SERVER to execute)" or "  (saved only)"
                end
                self:SetStatus("Saved -> data/" .. out .. hint, 1)
                self.BtnOrig:SetVisible(not info.writable)
            else
                self:SetStatus("Save FAILED: could not write data/" .. out, 2)
                return
            end

            if self.TglSave.On and (self.IsLua or self.IsVMT) then self:ApplyNow(false) end
        end

        function ED:ApplyNow(quiet)
            local text = self.Entry:GetText()

            if self.IsVMT then
                local matRel = self:MatRel()
                if not matRel then
                    if not quiet then self:SetStatus("Only .vmt files under addons/<name>/materials can be applied live", 3) end
                    return
                end

                local ok, msg = FS.ApplyVMT(matRel, text)
                self:SetStatus(msg, ok and 1 or 2)
                return
            end

            self:Run("client", quiet)
        end

        function ED:Run(realm)
            if not self.IsLua then return end

            local okSyntax = self:Check()
            if not okSyntax then return end

            local text = self.Entry:GetText()
            local rel = self:LuaRel()

            if realm == "server" then
                if not rel then
                    self:SetStatus("Only files under addons/<name>/lua/ can be sent to the server", 3)
                    return
                end

                local ok, msg = FS.SendToServer(rel, text)
                self:SetStatus(msg, ok and 0 or 2)
                return
            end

            local ok, msg = TBH.FS.RunLua(rel or ("data/" .. self.Info.path), text)
            self:SetStatus((ok and "CLIENT: " or "CLIENT ERROR: ") .. tostring(msg), ok and 1 or 2)
        end

        function ED:ToggleFind(show)
            local vis = (show ~= nil) and show or not self.FindBar:IsVisible()
            self.FindBar:SetVisible(vis)
            self:InvalidateLayout(true)
            if vis then
                self.FindEntry:RequestFocus()
            else
                self.Entry:RequestFocus()
            end
        end

        function ED:FindNext()
            local term = self.FindEntry:GetText()
            if term == "" then return end

            local text = self.Entry:GetText()
            local okC, caret = pcall(self.Entry.GetCaretPos, self.Entry)
            caret = (okC and caret) or 0

            local pos = string_find(text, term, caret + 1, true) or string_find(text, term, 1, true)
            if not pos then
                self:SetStatus("'" .. term .. "' not found", 3)
                return
            end

            local before = string_sub(text, 1, pos)
            local _, lines = string_gsub(before, "\n", "")
            self.Entry:RequestFocus()
            self.Entry:SetCaretPos(pos - 1 + #term)
            self:SetStatus("'" .. term .. "' found on line " .. (lines + 1), 1)
        end

        function ED:OnRemove()
            timer.Remove(self.HookId .. "c")
        end

        vgui.Register("TBH.FSEditor", ED, "EditablePanel")
    end

    ----------------------------------------------------------------------
    -- Audio Player (TBH.FSAudio)
    ----------------------------------------------------------------------
    do
        local AU = {}

        function AU:Init()
            self.Volume = 0.8
            self.Pitch = 1
            self.Loop = false
            self.Status = "loading..."
            self.FFTData = {}
            self.Bars = {}

            local bar = FS.Toolbar(self, 44)
            bar:DockMargin(0, 0, 0, 6)
            bar:DockPadding(8, 7, 8, 7)

            self.BtnPlay = FS.Button(bar, "PLAY", 70, function() self:TogglePlay() end, true)
            FS.Button(bar, "STOP", 60, function() self:StopPlayback(true) end)
            FS.Button(bar, "< Prev", 60, function() if self.OnStep then self.OnStep(-1) end end)
            FS.Button(bar, "Next >", 60, function() if self.OnStep then self.OnStep(1) end end)
            self.TglLoop = FS.Toggle(bar, "Loop", 55, false, function(on)
                self.Loop = on
                if IsValid(self.Channel) then pcall(self.Channel.EnableLooping, self.Channel, on) end
            end)

            local bar2 = FS.Toolbar(self, 36)
            self.BtnGlobal = FS.Button(bar2, "GLOBAL PLAY", 110, function() self:GlobalPlay() end, true)
            self.BtnGlobal:SetTooltip("Plays this sound for EVERYONE on the server (with your volume + pitch). Players need the same file.")
            FS.Button(bar2, "STOP GLOBAL", 100, function() FS.GlobalStop() end)

            self.Seek = vgui.Create("TBH.FSSlider", self)
            self.Seek:Dock(TOP)
            self.Seek:SetTall(22)
            self.Seek:DockMargin(8, 8, 8, 0)
            self.Seek.OnValue = function(_, v)
                if IsValid(self.Channel) then pcall(self.Channel.SetTime, self.Channel, v) end
            end

            local function SliderRow(label, min, max, value, fmt, onValue, step)
                local row = vgui.Create("DPanel", self)
                row:Dock(TOP)
                row:SetTall(26)
                row:DockMargin(8, 4, 8, 0)
                row.Paint = function(_, w, h)
                    draw.SimpleText(label, "TBH.Small", 0, h / 2, TBH.Colors.textdim, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
                    draw.SimpleText(fmt(row.Slider:GetValue()), "TBH.Small", w - 40, h / 2, TBH.Colors.textdim, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
                end

                local reset = vgui.Create("DButton", row)
                reset:Dock(RIGHT)
                reset:SetWide(34)
                reset:DockMargin(0, 2, 0, 2)
                reset:SetText("")
                reset:SetTooltip("reset")
                reset.Paint = function(btn, w, h)
                    draw.RoundedBox(4, 0, 0, w, h, btn:IsHovered() and TBH.Colors.outline or TBH.Colors.bgPanel2)
                    draw.SimpleText("R", "TBH.Small", w / 2, h / 2, TBH.Colors.text, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
                end

                local sl = vgui.Create("TBH.FSSlider", row)
                sl:Dock(FILL)
                sl:DockMargin(60, 2, 96, 2)
                sl:SetRange(min, max)
                sl.Step = step
                sl:SetValue(value)
                sl.OnValue = function(_, v) onValue(v) end
                row.Slider = sl

                reset.DoClick = function()
                    sl:SetValue(value)
                    onValue(value)
                end
                return row
            end

            SliderRow("Volume", 0, 1, self.Volume, function(v) return math.floor(v * 100 + 0.5) .. "%" end, function(v)
                self.Volume = v
                if IsValid(self.Channel) then pcall(self.Channel.SetVolume, self.Channel, v) end
            end)

            SliderRow("Pitch", 0.25, 2, 1, function(v) return string.format("%.2fx", v) end, function(v)
                self.Pitch = v
                if IsValid(self.Channel) then pcall(self.Channel.SetPlaybackRate, self.Channel, v) end
            end, 0.01)
        end

        function AU:Load(info)
            self.Info = info

            local candidates = {}
            if info.root == "data" then
                candidates[#candidates + 1] = "data/" .. info.path
            else
                candidates[#candidates + 1] = info.path
                if info.inner and info.inner ~= info.path then candidates[#candidates + 1] = info.inner end
            end

            self:TryPlay(candidates, 1)
        end

        function AU:TryPlay(list, i)
            local path = list[i]
            if not path then
                self.Status = "Could not stream this file (unsupported format, or it lives inside a mounted GMA)"
                self.CanFallback = true
                return
            end

            sound.PlayFile(path, "noplay", function(ch)
                if not IsValid(self) then
                    if IsValid(ch) then ch:Stop() end
                    return
                end

                if IsValid(ch) then
                    self.Channel = ch
                    pcall(ch.SetVolume, ch, self.Volume)
                    pcall(ch.SetPlaybackRate, ch, self.Pitch)
                    pcall(ch.EnableLooping, ch, self.Loop)
                    self.Length = ch:GetLength() or 0
                    self.Seek:SetRange(0, math.max(self.Length, 0.01))
                    self.Status = "ready  -  " .. path
                    ch:Play()
                else
                    self:TryPlay(list, i + 1)
                end
            end)
        end

        function AU:GlobalPlay()
            local inner = self.Info and self.Info.inner
            if not inner or string_sub(inner, 1, 6) ~= "sound/" then
                FS.Notify("Global play needs a file in a sound/ folder of an addon", 3)
                return
            end

            FS.GlobalPlay(inner, self.Volume, self.Pitch)
            self.Status = "sent to the server - playing for everyone"
        end

        function AU:TogglePlay()
            local ch = self.Channel
            if not IsValid(ch) then
                if self.CanFallback and self.Info and self.Info.inner then
                    surface.PlaySound(string_sub(self.Info.inner, 7))
                end
                return
            end

            if ch:GetState() == GMOD_CHANNEL_PLAYING then ch:Pause() else ch:Play() end
        end

        function AU:StopPlayback(rewind)
            if IsValid(self.Channel) then
                self.Channel:Pause()
                if rewind then pcall(self.Channel.SetTime, self.Channel, 0) end
            end
        end

        function AU:Think()
            local ch = self.Channel
            if not IsValid(ch) then return end

            self.BtnPlay:SetText(ch:GetState() == GMOD_CHANNEL_PLAYING and "PAUSE" or "PLAY")
            if not self.Seek.Drag then
                self.Seek:SetValue(ch:GetTime() or 0)
            end
        end

        function AU:Paint(w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)

            local y0 = 196
            local name = self.Info and self.Info.name or ""
            draw.SimpleText(name, "TBH.Header", 16, y0, TBH.Colors.tag)

            local ch = self.Channel
            local cur, len = 0, self.Length or 0
            if IsValid(ch) then cur = ch:GetTime() or 0 end

            local function fmt(t) return string.format("%d:%02d", math.floor(t / 60), math.floor(t % 60)) end
            draw.SimpleText(fmt(cur) .. " / " .. fmt(len), "TBH.Body", w - 16, y0 + 4, TBH.Colors.text, TEXT_ALIGN_RIGHT)
            draw.SimpleText(self.Status, "TBH.Small", 16, y0 + 28, TBH.Colors.textdim)

            local top = y0 + 58
            local areaH = h - top - 16
            if areaH < 20 then return end

            draw.RoundedBox(6, 12, top, w - 24, areaH, TBH.Colors.bg)

            if IsValid(ch) and ch:GetState() == GMOD_CHANNEL_PLAYING then
                local okF = pcall(ch.FFT, ch, self.FFTData, FFT_512)
                if okF then
                    for b = 1, 64 do
                        local sum = 0
                        for k = 0, 3 do sum = sum + (self.FFTData[(b - 1) * 2 + k + 1] or 0) end
                        local target = math.min(1, (sum / 4) * 6)
                        self.Bars[b] = Lerp(FrameTime() * 14, self.Bars[b] or 0, target)
                    end
                end
            else
                for b = 1, 64 do self.Bars[b] = Lerp(FrameTime() * 8, self.Bars[b] or 0, 0) end
            end

            local bw = (w - 40) / 64
            for b = 1, 64 do
                local bh = math.max(2, (self.Bars[b] or 0) * (areaH - 12))
                draw.RoundedBox(2, 20 + (b - 1) * bw, top + areaH - 6 - bh, bw - 2, bh, TBH.Colors.accent)
            end
        end

        function AU:OnRemove()
            if IsValid(self.Channel) then self.Channel:Stop() end
        end

        vgui.Register("TBH.FSAudio", AU, "EditablePanel")
    end

    ----------------------------------------------------------------------
    -- Image Viewer + Painter (TBH.FSImage)
    ----------------------------------------------------------------------
    do
        local IMG = {}
        local MAX_RT = 4096

        function IMG:Init()
            self.Zoom = 1
            self.OX, self.OY = 0, 0
            self.Mode = "view"
            self.Tool = "brush"
            self.Strokes = {}
            self.Queue = {}
            self.BrushSize = 12
            self.BrushColor = Color(255, 60, 60, 255)
            self.Status = ""
            self.StatusLevel = 0

            self.Bar = FS.Toolbar(self, 36)
            self.Bar:DockMargin(0, 0, 0, 6)

            self.BtnView = FS.Button(self.Bar, "VIEW", 60, function() self:SetMode("view") end)
            self.BtnPaint = FS.Button(self.Bar, "PAINT", 60, function() self:SetMode("paint") end)
            FS.Button(self.Bar, "Fit", 40, function() self:Fit() end)
            FS.Button(self.Bar, "1:1", 40, function() self:SetZoom(1) end)
            self.BtnView.Active = true

            self.Foot = vgui.Create("DPanel", self)
            self.Foot:Dock(BOTTOM)
            self.Foot:SetTall(24)
            self.Foot:DockMargin(0, 6, 0, 0)
            self.Foot.Paint = function(_, w, h)
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel)
                local col = TBH.Colors.textdim
                if self.StatusLevel == 1 then col = TBH.Colors.ok
                elseif self.StatusLevel == 2 then col = TBH.Colors.error
                elseif self.StatusLevel == 3 then col = TBH.Colors.warn end

                local right = self.InfoText or ""
                surface.SetFont("TBH.Small")
                local rw = surface.GetTextSize(right)

                draw.SimpleText(right, "TBH.Small", w - 10, h / 2, TBH.Colors.textdim, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
                draw.SimpleText(FS.Fit("TBH.Small", self.Status, w - rw - 40), "TBH.Small", 10, h / 2, col, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)

                if self.TipFor ~= self.Status then
                    self.TipFor = self.Status
                    self.Foot:SetTooltip(self.Status ~= "" and self.Status or nil)
                end
            end

            self.Side = vgui.Create("DScrollPanel", self)
            self.Side:Dock(RIGHT)
            self.Side:SetWide(196)
            self.Side:DockMargin(6, 0, 0, 0)
            self.Side:SetVisible(false)
            self.Side.Paint = function(_, w, h) draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel) end

            self:BuildSide()

            self.Canvas = vgui.Create("DPanel", self)
            self.Canvas:Dock(FILL)
            self.Canvas:SetCursor("crosshair")
            self.Canvas.Paint = function(c, w, h) self:PaintCanvas(c, w, h) end
            self.Canvas.OnMousePressed = function(_, code) self:CanvasPressed(code) end
            self.Canvas.OnMouseReleased = function(_, code) self:CanvasReleased(code) end
            self.Canvas.OnMouseWheeled = function(_, delta) self:CanvasWheel(delta) end
            self.Canvas.OnCursorMoved = function(_, x, y) self:CanvasMoved(x, y) end
            self.Canvas.OnCursorExited = function() self.Hover = nil end
        end

        function IMG:SetStatus(msg, level)
            self.Status = msg or ""
            self.StatusLevel = level or 0
        end

        function IMG:BuildSide()
            local side = self.Side

            local function Label(text)
                local l = vgui.Create("DLabel", side)
                l:Dock(TOP)
                l:SetTall(20)
                l:DockMargin(8, 8, 8, 0)
                l:SetFont("TBH.Small")
                l:SetTextColor(TBH.Colors.tag)
                l:SetText(text)
                return l
            end

            local function Row()
                local r = vgui.Create("DPanel", side)
                r:Dock(TOP)
                r:SetTall(28)
                r:DockMargin(8, 4, 2, 0)
                r.Paint = nil
                return r
            end

            Label("TOOL")
            self.ToolButtons = {}
            local tools = { { "brush", "Brush" }, { "line", "Line" }, { "rect", "Rect" }, { "restore", "Restore" }, { "pick", "Pick" } }
            local row
            for i, t in ipairs(tools) do
                if (i - 1) % 2 == 0 then row = Row() end
                local b = FS.Button(row, t[2], 80, function() self:SetTool(t[1]) end)
                self.ToolButtons[t[1]] = b
            end
            self:SetTool("brush")

            Label("COLOR")
            self.Mixer = vgui.Create("DColorMixer", side)
            self.Mixer:Dock(TOP)
            self.Mixer:SetTall(150)
            self.Mixer:DockMargin(8, 4, 8, 0)
            self.Mixer:SetPalette(false)
            self.Mixer:SetAlphaBar(true)
            self.Mixer:SetWangs(false)
            self.Mixer:SetColor(self.BrushColor)
            self.Mixer.ValueChanged = function(_, col) self.BrushColor = Color(col.r, col.g, col.b, col.a) end

            Label("SIZE")
            local sz = vgui.Create("TBH.FSSlider", side)
            sz:Dock(TOP)
            sz:SetTall(20)
            sz:DockMargin(8, 4, 8, 0)
            sz:SetRange(1, 128)
            sz.Step = 1
            sz:SetValue(self.BrushSize)
            sz.OnValue = function(_, v) self.BrushSize = v end

            Label("EDIT")
            local r1 = Row()
            FS.Button(r1, "Undo", 80, function() self:Undo() end)
            FS.Button(r1, "Reset", 80, function() self:ResetPaint() end)

            Label("IN-GAME MATERIAL")
            self.LiveRow = Row()
            self.LiveBtn = FS.Toggle(self.LiveRow, "Live apply", 168, false, function(on) self:SetLive(on) end)

            local r2 = Row()
            self.BtnSavePNG = FS.Button(r2, "SAVE PNG", 80, function() self:SavePNG() end, true)
            self.BtnSaveVTF = FS.Button(r2, "SAVE VTF", 80, function() self:SaveVTF() end, true)
            self.BtnSaveVTF:SetTooltip("writes a real .vtf into data/hotloader_fs/export/<addon>/materials/...")

            local r3 = Row()
            self.BtnLoadSaved = FS.Button(r3, "Load saved", 80, function() self:LoadSaved() end)
            self.BtnForget = FS.Button(r3, "Forget", 80, function() self:ForgetSaved() end)
        end

        function IMG:SetTool(name)
            self.Tool = name
            for k, b in pairs(self.ToolButtons or {}) do b.Active = (k == name) end
        end

        function IMG:Load(info)
            self.Info = info
            FS.Counter = FS.Counter + 1

            self.MatRel = nil
            if info.inner then
                self.MatRel = string_match(info.inner, "^materials/(.+)%.[%w]+$")
            end

            self.IsVTF = (info.ext == "vtf")
            local base = self.MatRel

            if self.IsVTF and base then
                self.Mat = CreateMaterial("hlfs_view_" .. FS.Counter, "UnlitGeneric", {
                    ["$basetexture"] = base, ["$translucent"] = 1, ["$vertexalpha"] = 1,
                    ["$vertexcolor"] = 1, ["$nolod"] = 1, ["$pointsamplemagfilter"] = 1,
                })
            elseif info.root ~= "data" and base then
                self.Mat = Material(base .. "." .. info.ext, "smooth")
            elseif info.root == "data" then
                self.Mat = Material("../data/" .. info.path, "smooth")
            end

            if not self.Mat or self.Mat:IsError() then
                self.Mat = nil
                self:SetStatus("Could not load this image (" .. info.path .. ")", 2)
                return
            end

            local tex = self.Mat:GetTexture("$basetexture")
            local w = (tex and not tex:IsError() and tex:Width()) or self.Mat:Width()
            local h = (tex and not tex:IsError() and tex:Height()) or self.Mat:Height()
            self.W, self.H = math.max(1, w or 1), math.max(1, h or 1)

            if tex and tex:IsError() then
                self:SetStatus("The engine could not load this texture (shows as the error texture)", 3)
            end

            self.InfoText = self.W .. " x " .. self.H .. "  -  " .. FS.FormatSize(file.Size(info.path, info.id))

            self.TargetKey = nil
            if self.MatRel and (info.ext == "vtf" or info.ext == "vmt") then
                if file.Exists("materials/" .. self.MatRel .. ".vmt", "GAME") then
                    self.TargetKey = self.MatRel
                end
            end

            self.SavePath = nil
            if info.writable and info.ext == "png" then
                self.PNGOut = info.path
            else
                self.PNGOut = FS.PaintPath(self.MatRel or string_gsub(info.path, "^addons/", ""))
            end

            local key = self.TargetKey or info.path
            self.StateKey = key
            local state = FS.PaintState[key]
            if state then
                self.Strokes = state.strokes
            end

            self:RefreshButtons()
            self:Fit()
            self:SetStatus(self.TargetKey and ("in-game material: " .. self.TargetKey) or "view only - live apply needs a .vmt next to the .vtf", 0)

            if state and (#state.strokes > 0 or state.live) then
                self:SetMode("paint")
                if state.live then
                    self.LiveBtn.On = true
                    self.LiveBtn.Active = true
                end
            end
        end

        function IMG:RefreshButtons()
            local saved = file.Exists(self.PNGOut or "", "DATA")
            self.BtnLoadSaved:SetEnabled(saved and self.TargetKey ~= nil)
            self.BtnForget:SetEnabled(self.TargetKey ~= nil and (saved or FS.Applied[self.TargetKey] ~= nil))
            self.LiveBtn:SetEnabled(self.TargetKey ~= nil)
            self.LiveBtn:SetTooltip(self.TargetKey and "swap the real material's texture for your painting, live" or "needs a .vmt with the same name next to the .vtf")
        end

        function IMG:Fit()
            if not self.W then return end
            local cw, ch = self.Canvas:GetSize()
            if cw < 10 or ch < 10 then
                timer.Simple(0, function() if IsValid(self) then self:Fit() end end)
                return
            end
            local z = math.min((cw - 20) / self.W, (ch - 20) / self.H)
            self.Zoom = math.Clamp(z, 0.05, 32)
            self.OX = (cw - self.W * self.Zoom) / 2
            self.OY = (ch - self.H * self.Zoom) / 2
        end

        function IMG:SetZoom(z)
            local cw, ch = self.Canvas:GetSize()
            local cx, cy = (cw / 2 - self.OX) / self.Zoom, (ch / 2 - self.OY) / self.Zoom
            self.Zoom = math.Clamp(z, 0.05, 32)
            self.OX = cw / 2 - cx * self.Zoom
            self.OY = ch / 2 - cy * self.Zoom
        end

        function IMG:ToImage(lx, ly)
            return (lx - self.OX) / self.Zoom, (ly - self.OY) / self.Zoom
        end

        function IMG:CanvasWheel(delta)
            if not self.W then return end
            local lx, ly = self.Canvas:CursorPos()
            local ix, iy = self:ToImage(lx, ly)
            self.Zoom = math.Clamp(self.Zoom * (1.18 ^ delta), 0.05, 32)
            self.OX = lx - ix * self.Zoom
            self.OY = ly - iy * self.Zoom
        end

        function IMG:CanvasPressed(code)
            if not self.W then return end
            local lx, ly = self.Canvas:CursorPos()

            local panning = (code == MOUSE_MIDDLE) or (code == MOUSE_RIGHT) or (self.Mode == "view" and code == MOUSE_LEFT)
            if panning then
                self.Pan = { lx = lx, ly = ly, ox = self.OX, oy = self.OY }
                self.Canvas:MouseCapture(true)
                return
            end

            if code ~= MOUSE_LEFT or self.Mode ~= "paint" or not self.RT then return end

            local ix, iy = self:ToImage(lx, ly)

            if self.Tool == "pick" then
                self.PickAt = { math.floor(ix), math.floor(iy) }
                return
            end

            local c = self.BrushColor
            local stroke = {
                tool = (self.Tool == "rect") and "rect" or (self.Tool == "restore" and "restore" or "brush"),
                r = c.r, g = c.g, b = c.b, a = c.a, size = self.BrushSize, pts = { ix, iy }, done = 0,
            }

            self.Drawing = stroke
            self.DrawKind = self.Tool
            self.StartPt = { ix, iy }
            self.Canvas:MouseCapture(true)

            if self.Tool == "brush" or self.Tool == "restore" then
                self.Strokes[#self.Strokes + 1] = stroke
                self.Queue[#self.Queue + 1] = stroke
            end
        end

        function IMG:CanvasMoved(x, y)
            self.Hover = { x, y }

            if self.Pan then
                local lx, ly = self.Canvas:CursorPos()
                self.OX = self.Pan.ox + (lx - self.Pan.lx)
                self.OY = self.Pan.oy + (ly - self.Pan.ly)
                return
            end

            local s = self.Drawing
            if not s then return end

            local ix, iy = self:ToImage(x, y)

            if self.DrawKind == "brush" or self.DrawKind == "restore" then
                local pts = s.pts
                local n = #pts
                if math.abs(pts[n - 1] - ix) >= 0.5 or math.abs(pts[n] - iy) >= 0.5 then
                    pts[n + 1] = ix
                    pts[n + 2] = iy
                end
            else
                s.pts[3] = ix
                s.pts[4] = iy
            end
        end

        function IMG:CanvasReleased()
            if self.Pan then
                self.Pan = nil
                self.Canvas:MouseCapture(false)
                return
            end

            local s = self.Drawing
            if not s then return end

            self.Drawing = nil
            self.Canvas:MouseCapture(false)

            if self.DrawKind == "line" or self.DrawKind == "rect" then
                if s.pts[3] then
                    self.Strokes[#self.Strokes + 1] = s
                    self.Queue[#self.Queue + 1] = s
                end
            end

            self:StoreState()
        end

        function IMG:StoreState()
            FS.PaintState[self.StateKey or "?"] = { strokes = self.Strokes, live = self.LiveBtn.On }
        end

        function IMG:SetMode(mode)
            if mode == "paint" then
                if not self.Mat then return end
                if not self:EnsureRT() then return end
            end

            self.Mode = mode
            self.BtnView.Active = (mode == "view")
            self.BtnPaint.Active = (mode == "paint")
            self.Side:SetVisible(mode == "paint")
            self.Canvas:SetCursor(mode == "paint" and "crosshair" or "sizeall")
            self:InvalidateLayout(true)
            self:RefreshButtons()
        end

        function IMG:EnsureRT()
            if self.RT then return true end

            if self.W > MAX_RT or self.H > MAX_RT then
                self:SetStatus("Image is bigger than " .. MAX_RT .. "px - painting is disabled for it", 3)
                return false
            end

            local name = "hlfs_rt_" .. util.CRC((self.StateKey or "x") .. self.W .. "x" .. self.H)
            local okRT, rt = pcall(GetRenderTargetEx, name, self.W, self.H, RT_SIZE_LITERAL,
                MATERIAL_RT_DEPTH_NONE, 4 + 8 + 256, 0, IMAGE_FORMAT_RGBA8888)

            if not okRT or not rt then
                self:SetStatus("Could not create a render target for this size", 2)
                return false
            end

            self.RT = rt
            self.RTMat = CreateMaterial("hlfs_rtmat_" .. FS.Counter .. "_" .. name, "UnlitGeneric", {
                ["$basetexture"] = rt:GetName(), ["$translucent"] = 1, ["$vertexalpha"] = 1,
                ["$vertexcolor"] = 1, ["$nolod"] = 1, ["$pointsamplemagfilter"] = 1,
            })

            self.BaseMat = self.Mat
            self.NeedFull = true
            FS.ActiveImage = self
            return true
        end

        function IMG:Undo()
            if #self.Strokes == 0 then return end
            table.remove(self.Strokes)
            self.NeedFull = true
            self:StoreState()
        end

        function IMG:ResetPaint()
            self.Strokes = {}
            self.BaseMat = self.Mat
            self.NeedFull = true
            self:StoreState()
            self:SetStatus("Painting reset to the original texture", 0)
        end

        function IMG:SetLive(on)
            if not self.TargetKey then return end

            if on then
                if not self.RT then
                    if not self:EnsureRT() then
                        self.LiveBtn.On = false
                        self.LiveBtn.Active = false
                        return
                    end
                end
                local ok, err = FS.ApplyTexture(self.TargetKey, self.RT)
                if not ok then
                    self.LiveBtn.On = false
                    self.LiveBtn.Active = false
                    self:SetStatus(err, 2)
                    return
                end
                self:SetStatus("LIVE: '" .. self.TargetKey .. "' now shows your painting everywhere it is used", 1)
            else
                FS.RestoreTexture(self.TargetKey)
                self:SetStatus("Original texture put back on '" .. self.TargetKey .. "'", 0)
            end

            self:StoreState()
            self:RefreshButtons()
        end

        function IMG:SavePNG()
            if not self.RT then self:SetStatus("Switch to PAINT first", 3) return end
            self.SavePending = true
            self:SetStatus("Saving...", 0)
        end

        function IMG:SaveVTF()
            if not self.RT then self:SetStatus("Switch to PAINT first", 3) return end
            if self.VTF then return end

            local info = self.Info
            local out
            if self.MatRel then
                out = FS.DataDir .. "/export/" .. FS.SafeName(info.addon or info.tag or "addon") .. "/materials/" .. FS.SafeName(self.MatRel) .. ".vtf"
            else
                out = FS.DataDir .. "/vtf/" .. FS.SafeName((string_gsub(info.path, "%.[%w]+$", ""))) .. ".vtf"
            end

            self.VTF = { y = 0, parts = {}, out = out }
            self:SetStatus("Exporting VTF...", 0)
        end

        function IMG:StepVTF()
            local v = self.VTF
            local W, H = self.W, self.H

            render.CapturePixels()
            local rows = math.max(1, math.floor(150000 / W))
            local last = math.min(H, v.y + rows)

            for y = v.y, last - 1 do
                local t, n = {}, 0
                for x = 0, W - 1 do
                    local r, g, b, a = render.ReadPixel(x, y)
                    t[n + 1] = r or 0
                    t[n + 2] = g or 0
                    t[n + 3] = b or 0
                    t[n + 4] = a or 255
                    n = n + 4
                end

                local parts = {}
                for i = 1, n, 4000 do
                    parts[#parts + 1] = string_char(unpack(t, i, math.min(n, i + 3999)))
                end
                v.parts[#v.parts + 1] = table.concat(parts)
            end

            v.y = last
            self:SetStatus(string.format("Exporting VTF... %d%%", math.floor(last / H * 100)), 0)

            if last >= H then
                self.VTFDone = v
                self.VTF = nil
            end
        end

        function IMG:FinishVTF()
            local v = self.VTFDone
            self.VTFDone = nil

            local function U16(n) return string_char(n % 256, math.floor(n / 256) % 256) end
            local function U32(n)
                return string_char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
            end

            local half = "\0\0\0\63"
            local one  = "\0\0\128\63"

            local header = "VTF\0" .. U32(7) .. U32(2) .. U32(80)
                .. U16(self.W) .. U16(self.H) .. U32(0x2100)
                .. U16(1) .. U16(0) .. "\0\0\0\0"
                .. half .. half .. half .. "\0\0\0\0"
                .. one .. U32(0)
                .. "\1" .. U32(0xFFFFFFFF) .. "\0\0" .. U16(1)
            header = header .. string.rep("\0", 80 - #header)

            local dir = string_match(v.out, "^(.*)/[^/]+$")
            if dir then FS.EnsureDir(dir) end

            file.Write(v.out, header .. table.concat(v.parts))

            if file.Exists(v.out, "DATA") then
                self:SetStatus("VTF saved: garrysmod/data/" .. v.out, 1)
            else
                self:SetStatus("Writing data/" .. v.out .. " failed", 2)
            end
        end

        function IMG:LoadSaved()
            local png = self.PNGOut
            if not (png and file.Exists(png, "DATA")) then return end

            local m = Material("../data/" .. png, "smooth")
            if not m or m:IsError() then self:SetStatus("Could not load the saved png", 2) return end

            if not self:EnsureRT() then return end
            self.Strokes = {}
            self.BaseMat = m
            self.NeedFull = true
            self:StoreState()
            self:SetStatus("Continuing from your saved painting", 1)
        end

        function IMG:ForgetSaved()
            if not self.TargetKey then return end

            FS.RestoreTexture(self.TargetKey)
            self.LiveBtn.On = false
            self.LiveBtn.Active = false

            local edits = FS.LoadEdits()
            local png = edits.paints[self.TargetKey]
            edits.paints[self.TargetKey] = nil
            FS.SaveEdits(edits)
            if png and file.Exists(png, "DATA") then file.Delete(png) end

            self:RefreshButtons()
            self:SetStatus("Saved painting removed, original texture restored", 1)
        end

        local function Dot(x, y, r, col)
            if r <= 1.5 then
                surface.SetDrawColor(col)
                surface.DrawRect(x - r, y - r, r * 2, r * 2)
            else
                draw.RoundedBox(r, x - r, y - r, r * 2, r * 2, col)
            end
        end

        function IMG:DrawStrokePart(s)
            local pts = s.pts
            local n = math.floor(#pts / 2)
            local from = s.done or 0

            if s.tool == "rect" then
                if n >= 2 and from < 2 then
                    local x1, y1, x2, y2 = pts[1], pts[2], pts[3], pts[4]
                    surface.SetDrawColor(s.r, s.g, s.b, s.a)
                    surface.DrawRect(math.min(x1, x2), math.min(y1, y2), math.abs(x2 - x1), math.abs(y2 - y1))
                    s.done = 2
                end
                return
            end

            local radius = math.max(0.5, s.size / 2)
            local col = Color(s.r, s.g, s.b, s.a)
            local restore = (s.tool == "restore")
            local step = math.max(1, s.size * (restore and 0.5 or 0.2))

            local function Stamp(x, y)
                if restore then
                    render.SetScissorRect(x - radius, y - radius, x + radius, y + radius, true)
                    surface.SetMaterial(self.Mat)
                    surface.SetDrawColor(255, 255, 255, 255)
                    surface.DrawTexturedRect(0, 0, self.W, self.H)
                    render.SetScissorRect(0, 0, 0, 0, false)
                else
                    Dot(x, y, radius, col)
                end
            end

            for i = from + 1, n do
                local x, y = pts[i * 2 - 1], pts[i * 2]

                if i == 1 then
                    Stamp(x, y)
                else
                    local px, py = pts[i * 2 - 3], pts[i * 2 - 2]
                    local dist = math.sqrt((x - px) ^ 2 + (y - py) ^ 2)
                    local count = math.max(1, math.ceil(dist / step))
                    for k = 1, count do
                        local t = k / count
                        Stamp(px + (x - px) * t, py + (y - py) * t)
                    end
                end
            end

            s.done = n
        end

        function IMG:RenderOps()
            local w, h = self.W, self.H

            if self.NeedFull then
                render.Clear(0, 0, 0, 0)
                surface.SetMaterial(self.BaseMat or self.Mat)
                surface.SetDrawColor(255, 255, 255, 255)
                surface.DrawTexturedRect(0, 0, w, h)

                for _, s in ipairs(self.Strokes) do
                    s.done = 0
                    self:DrawStrokePart(s)
                end

                self.Queue = {}
                self.NeedFull = false
            else
                for _, s in ipairs(self.Queue) do self:DrawStrokePart(s) end

                local cur = self.Drawing
                if cur and (self.DrawKind == "brush" or self.DrawKind == "restore") then
                    self:DrawStrokePart(cur)
                end

                self.Queue = {}
            end
        end

        function IMG:ProcessRT()
            local needSave = self.SavePending
            local needPick = self.PickAt

            local busy = self.NeedFull or #self.Queue > 0 or needSave or needPick or self.VTF
                or (self.Drawing and (self.DrawKind == "brush" or self.DrawKind == "restore"))
            if not busy then return end

            render.PushRenderTarget(self.RT)
            cam.Start2D()
            render.SetWriteDepthToDestAlpha(false)

            local ok, err = pcall(self.RenderOps, self)

            cam.End2D()

            if ok and self.VTF then
                local okV, errV = pcall(self.StepVTF, self)
                if not okV then
                    self.VTF = nil
                    self:SetStatus("VTF export failed: " .. tostring(errV), 2)
                end
            end

            if ok and needPick then
                local okP, r, g, b, a = pcall(function()
                    render.CapturePixels()
                    return render.ReadPixel(self.PickAt[1], self.PickAt[2])
                end)
                self.PickAt = nil
                if okP and r then
                    self.BrushColor = Color(r, g, b, a or 255)
                    if IsValid(self.Mixer) then self.Mixer:SetColor(self.BrushColor) end
                    self:SetTool("brush")
                end
            end

            local data
            if ok and needSave then
                local okC, res = pcall(render.Capture, { format = "png", x = 0, y = 0, w = self.W, h = self.H, alpha = true })
                if okC then data = res end
                self.SavePending = nil
            end

            render.PopRenderTarget()

            if not ok then
                self.Queue = {}
                self.NeedFull = false
                TBH.LogError("FS paint failed: " .. tostring(err))
                self:SetStatus("Paint error: " .. tostring(err), 2)
            end

            if needSave then
                self:FinishSave(data)
            end

            if self.VTFDone then self:FinishVTF() end
        end

        function IMG:FinishSave(data)
            if not isstring(data) or #data < 16 then
                self:SetStatus("Could not capture the render target (render.Capture failed)", 2)
                return
            end

            local out = self.PNGOut
            local dir = string_match(out, "^(.*)/[^/]+$")
            if dir then FS.EnsureDir(dir) end

            file.Write(out, data)
            if not file.Exists(out, "DATA") then self:SetStatus("Writing data/" .. out .. " failed", 2) return end

            if self.TargetKey then
                local edits = FS.LoadEdits()
                edits.paints[self.TargetKey] = out
                FS.SaveEdits(edits)
            end

            self:SetStatus("Saved data/" .. out .. " (" .. FS.FormatSize(#data) .. ")" .. (self.TargetKey and "  -  re-applied automatically when you join" or ""), 1)
            self:RefreshButtons()
        end

        function IMG:PaintCanvas(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, Color(10, 12, 11))

            if not self.Mat then
                draw.SimpleText(self.Status ~= "" and self.Status or "No image", "TBH.Body", w / 2, h / 2, TBH.Colors.textdim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
                return
            end

            local x, y = self.OX, self.OY
            local iw, ih = self.W * self.Zoom, self.H * self.Zoom

            -- Capped checkerboard grid (prevents huge zoomed-in draw-call spikes)
            local x0, y0 = math.max(0, x), math.max(0, y)
            local x1, y1 = math.min(w, x + iw), math.min(h, y + ih)
            if x1 > x0 and y1 > y0 then
                local visW, visH = x1 - x0, y1 - y0
                local t = math.max(12, math.ceil(math.max(visW, visH) / 34))

                surface.SetDrawColor(46, 50, 47)
                surface.DrawRect(x0, y0, visW, visH)

                surface.SetDrawColor(66, 72, 68)
                for ty = 0, math.ceil(visH / t) do
                    for tx = 0, math.ceil(visW / t) do
                        if (tx + ty) % 2 == 0 then
                            local rx, ry = x0 + tx * t, y0 + ty * t
                            surface.DrawRect(rx, ry, math.min(t, x1 - rx), math.min(t, y1 - ry))
                        end
                    end
                end
            end

            local mat = (self.Mode == "paint" and self.RTMat) or self.Mat
            surface.SetMaterial(mat)
            surface.SetDrawColor(255, 255, 255, 255)
            surface.DrawTexturedRect(x, y, iw, ih)

            surface.SetDrawColor(TBH.Colors.outline)
            surface.DrawOutlinedRect(x - 1, y - 1, iw + 2, ih + 2)

            if self.Mode ~= "paint" then return end

            local s = self.Drawing
            if s and s.pts[3] and (self.DrawKind == "line" or self.DrawKind == "rect") then
                local ax, ay = s.pts[1] * self.Zoom + x, s.pts[2] * self.Zoom + y
                local bx, by = s.pts[3] * self.Zoom + x, s.pts[4] * self.Zoom + y

                if self.DrawKind == "line" then
                    surface.SetDrawColor(s.r, s.g, s.b, math.max(120, s.a))
                    surface.DrawLine(ax, ay, bx, by)
                else
                    surface.SetDrawColor(s.r, s.g, s.b, 110)
                    surface.DrawRect(math.min(ax, bx), math.min(ay, by), math.abs(bx - ax), math.abs(by - ay))
                end
            end

            if self.Hover and not self.Pan and (self.Tool == "brush" or self.Tool == "line" or self.Tool == "restore") then
                surface.DrawCircle(self.Hover[1], self.Hover[2], math.max(2, self.BrushSize * self.Zoom / 2), 255, 255, 255, 200)
            end
        end

        function IMG:OnRemove()
            if FS.ActiveImage == self then FS.ActiveImage = nil end
            self:StoreState()
        end

        vgui.Register("TBH.FSImage", IMG, "EditablePanel")

        hook.Add("PostRender", "TBH.FSPaint", function()
            local p = FS.ActiveImage
            if not (IsValid(p) and p.RT and p.Mat) then return end
            p:ProcessRT()
        end)
    end

    ----------------------------------------------------------------------
    -- 3D Model Preview (TBH.FSModel)
    ----------------------------------------------------------------------
    do
        local MD = {}
        local WIRE = Material("models/wireframe")

        function MD:Init()
            self.Yaw, self.Pitch = 35, 12
            self.Status = ""
            self.StatusLevel = 0

            local bar = FS.Toolbar(self, 36)
            bar:DockMargin(0, 0, 0, 6)
            FS.Button(bar, "Reset view", 90, function() self:ResetView() end)
            self.TglWire = FS.Toggle(bar, "Wireframe", 90, false, function(on) self.Wire = on end)
            self.TglAnim = FS.Toggle(bar, "Animate", 80, true)
            FS.Button(bar, "Spawn", 70, function() self:Spawn() end, true)
            FS.Button(bar, "Copy path", 90, function()
                SetClipboardText(self.ModelPath or "")
                FS.Notify("Model path copied", 0)
            end)

            self.Foot = vgui.Create("DPanel", self)
            self.Foot:Dock(BOTTOM)
            self.Foot:SetTall(24)
            self.Foot:DockMargin(0, 6, 0, 0)
            self.Foot.Paint = function(_, w, h)
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel)
                local col = (self.StatusLevel == 2) and TBH.Colors.error or ((self.StatusLevel == 3) and TBH.Colors.warn or TBH.Colors.textdim)
                draw.SimpleText(FS.Fit("TBH.Small", self.Status, w - 20), "TBH.Small", 10, h / 2, col, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
            end

            self.Side = vgui.Create("DScrollPanel", self)
            self.Side:Dock(RIGHT)
            self.Side:SetWide(270)
            self.Side:DockMargin(6, 0, 0, 0)
            self.Side.Paint = function(_, w, h) draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel) end

            local m = vgui.Create("DModelPanel", self)
            self.Model = m
            m:Dock(FILL)
            m:SetFOV(40)
            m:SetCursor("sizeall")

            local oldPaint = m.Paint
            m.Paint = function(p, w, h)
                draw.RoundedBox(6, 0, 0, w, h, Color(14, 17, 15))
                if oldPaint then oldPaint(p, w, h) end
            end

            m.LayoutEntity = function(p)
                if self.TglAnim.On and p.RunAnimation then pcall(p.RunAnimation, p) end
            end

            m.PreDrawModel = function()
                if self.Wire then render.ModelMaterialOverride(WIRE) end
            end
            m.PostDrawModel = function()
                if self.Wire then render.ModelMaterialOverride(nil) end
            end

            m.OnMousePressed = function(p)
                local x, y = p:CursorPos()
                self.Drag = { x = x, y = y }
                p:MouseCapture(true)
            end
            m.OnMouseReleased = function(p)
                self.Drag = nil
                p:MouseCapture(false)
            end
            m.OnCursorMoved = function(_, x, y)
                local d = self.Drag
                if not d then return end
                self.Yaw = self.Yaw - (x - d.x) * 0.5
                self.Pitch = math.Clamp(self.Pitch + (y - d.y) * 0.4, -85, 85)
                d.x, d.y = x, y
            end
            m.OnMouseWheeled = function(_, delta)
                if not self.Dist then return end
                self.Dist = math.Clamp(self.Dist * (0.9 ^ delta), self.MinDist, self.MaxDist)
            end
        end

        function MD:SetStatus(msg, level)
            self.Status = msg or ""
            self.StatusLevel = level or 0
        end

        function MD:ResetView()
            self.Yaw, self.Pitch = 35, 12
            if self.DefDist then self.Dist = self.DefDist end
        end

        function MD:Spawn()
            if not self.ModelPath then return end
            RunConsoleCommand("gm_spawn", self.ModelPath)
            FS.Notify("Spawning " .. self.ModelPath, 0)
        end

        function MD:Think()
            if not (self.Focus and self.Dist) then return end
            local p, y = math.rad(self.Pitch), math.rad(self.Yaw)
            local dir = Vector(math.cos(p) * math.cos(y), math.cos(p) * math.sin(y), math.sin(p))
            self.Model:SetCamPos(self.Focus + dir * self.Dist)
            self.Model:SetLookAt(self.Focus)
        end

        function MD:Row(text, parent)
            local l = vgui.Create("DLabel", parent or self.Side)
            l:Dock(TOP)
            l:SetTall(20)
            l:DockMargin(10, 8, 10, 0)
            l:SetFont("TBH.Small")
            l:SetTextColor(TBH.Colors.tag)
            l:SetText(text)
            return l
        end

        function MD:Control(label, maxv, value, onValue)
            local row = vgui.Create("DPanel", self.Side)
            row:Dock(TOP)
            row:SetTall(26)
            row:DockMargin(8, 3, 14, 0)
            row.Value = value or 0

            row.Paint = function(r, w, h)
                draw.SimpleText(FS.Fit("TBH.Small", label, 96), "TBH.Small", 2, h / 2, TBH.Colors.tag, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
                draw.SimpleText(r.Value .. " / " .. maxv, "TBH.Small", w - 2, h / 2, TBH.Colors.text, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
            end

            local sl = vgui.Create("TBH.FSSlider", row)
            sl:Dock(FILL)
            sl:DockMargin(104, 4, 50, 4)
            sl:SetRange(0, maxv)
            sl.Step = 1
            sl:SetValue(value or 0)
            sl.OnValue = function(_, v)
                v = math.floor(v + 0.5)
                row.Value = v
                onValue(v)
            end

            return sl
        end

        function MD:BuildSide(ent)
            self.Side:Clear()

            local count = math.min(ent:GetSequenceCount() or 0, 600)
            if count > 1 then
                self:Row("SEQUENCE (" .. count .. ")")
                local combo = vgui.Create("DComboBox", self.Side)
                combo:Dock(TOP)
                combo:SetTall(22)
                combo:DockMargin(10, 4, 10, 0)
                combo:SetSortItems(false)

                local startIdx
                for i = 0, count - 1 do
                    local name = ent:GetSequenceName(i) or ("seq " .. i)
                    combo:AddChoice(name, i)
                    if not startIdx and (name == "idle" or name == "idle_all_01" or name == "ragdoll" or name == "reference") then
                        startIdx = i
                    end
                end

                combo.OnSelect = function(_, _, _, i) if IsValid(ent) then ent:ResetSequence(i) end end
                startIdx = startIdx or 0
                combo:ChooseOptionID(startIdx + 1)
                ent:ResetSequence(startIdx)
            end

            local skins = ent:SkinCount() or 1
            if skins > 1 then
                self:Control("SKIN", skins - 1, ent:GetSkin() or 0, function(v) if IsValid(ent) then ent:SetSkin(v) end end)
            end

            for i = 0, (ent:GetNumBodyGroups() or 0) - 1 do
                local c = ent:GetBodygroupCount(i) or 0
                if c > 1 then
                    self:Control(string_upper(ent:GetBodygroupName(i) or ("bodygroup " .. i)), c - 1, ent:GetBodygroup(i) or 0,
                        function(v) if IsValid(ent) then ent:SetBodygroup(i, v) end end)
                end
            end

            local pad = vgui.Create("DPanel", self.Side)
            pad:Dock(TOP)
            pad:SetTall(14)
            pad.Paint = nil
            self.Side:InvalidateLayout(true)
        end

        function MD:LoadInner(info)
            self.Info = info

            local candidates = {}
            local seen = {}
            local function add(c)
                if not isstring(c) or c == "" then return end
                c = string_lower(string_gsub(c, "\\", "/"))
                if not seen[c] then
                    seen[c] = true
                    candidates[#candidates + 1] = c
                end
            end

            local tail = string_match(string_lower(string_gsub(info.path or "", "\\", "/")), "(models/.+)$")
            add(info.inner)
            add(tail)
            add(info.path)
            if info.name and not tail then add("models/" .. info.name) end

            local mdl
            for _, c in ipairs(candidates) do
                if file.Exists(c, "GAME") then
                    mdl = c
                    break
                end
            end

            local guessed = false
            if not mdl then
                mdl = tail or candidates[1]
                guessed = true
            end

            if not mdl then
                self:SetStatus("No usable model path for this file", 2)
                return
            end

            self.ModelPath = mdl
            pcall(util.PrecacheModel, mdl)

            self.Model:SetModel(mdl)
            local ent = self.Model:GetEntity()
            if not IsValid(ent) then
                self:SetStatus("The game refused to create this model (missing .vvd/.vtx/.phy files or a broken .mdl)", 2)
                return
            end

            local warned = false
            if string_lower(ent:GetModel() or "") ~= string_lower(mdl) then
                warned = true
                self:SetStatus("The game loaded a different model than requested (" .. tostring(ent:GetModel()) .. ")", 3)
            elseif guessed then
                warned = true
                self:SetStatus("Loaded " .. mdl .. " (path guessed - the file is not in mounted content)", 3)
            end

            local mn, mx = ent:GetModelRenderBounds()
            if not mn or (mx - mn):Length() < 1 then mn, mx = ent:GetRenderBounds() end
            if not mn or (mx - mn):Length() < 1 then mn, mx = Vector(-16, -16, 0), Vector(16, 16, 72) end

            self.Focus = (mn + mx) / 2
            local radius = math.max(8, (mx - mn):Length() / 2)
            self.DefDist = radius / math.tan(math.rad(20)) * 1.05
            self.Dist = self.DefDist
            self.MinDist = radius * 0.25
            self.MaxDist = radius * 14

            if self.Model.SetFarZ then self.Model:SetFarZ(radius * 60) end
            if self.Model.SetNearZ then self.Model:SetNearZ(math.max(0.5, radius * 0.01)) end

            self:BuildSide(ent)

            if not warned then
                self:SetStatus(string.format("%s  -  %s  |  %d sequences, %d skins, %d bodygroups  |  drag = orbit, wheel = zoom",
                    mdl, FS.FormatSize(file.Size(info.path, info.id) or 0), ent:GetSequenceCount() or 0,
                    ent:SkinCount() or 1, ent:GetNumBodyGroups() or 0), 0)
            end
        end

        function MD:Load(info)
            local ok, err = pcall(self.LoadInner, self, info)
            if not ok then
                self.Focus = nil
                self:SetStatus("Model preview failed: " .. tostring(err), 2)
            end
        end

        vgui.Register("TBH.FSModel", MD, "EditablePanel")
    end

    ----------------------------------------------------------------------
    -- Plain File Info Viewer (TBH.FSInfo)
    ----------------------------------------------------------------------
    do
        local INFO = {}

        function INFO:Load(info, extra)
            self.Info = info
            self.Extra = extra or ""
            self.Size = file.Size(info.path, info.id) or 0

            if info.ext == "mdl" and self.Extra == "" then
                self.Extra = "Models can't be previewed here. Spawn it with 'prop_physics' / 'prop_dynamic': "
                    .. string_gsub(info.inner or info.path, "^addons/[^/]+/", "")
            end
        end

        function INFO:Paint(w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
            local i = self.Info
            if not i then return end

            draw.SimpleText(i.name, "TBH.Header", 16, 14, TBH.Colors.tag)
            draw.SimpleText(i.path, "TBH.Small", 16, 44, TBH.Colors.textdim)
            draw.SimpleText(FS.FormatSize(self.Size), "TBH.Body", 16, 66, TBH.Colors.text)

            local msg = self.Extra ~= "" and self.Extra or "No viewer for this file type. Right click it in the list for more."
            draw.DrawText(msg, "TBH.Body", 16, 100, TBH.Colors.textdim)
        end

        vgui.Register("TBH.FSInfo", INFO, "EditablePanel")
    end

    FS.TEXT_EXT, FS.AUDIO_EXT, FS.IMAGE_EXT = TEXT_EXT, AUDIO_EXT, IMAGE_EXT
end

--------------------------------------------------------------------------------
-- FILESYSTEM PAGE (browser on the left, viewer on the right)
--------------------------------------------------------------------------------

do
    local PANEL = {}
    local ROW_H = 30
    local ADDON_ROW_H = 70
    local MAX_ROWS = 700
    local CONTENT_DIRS = { "lua", "models", "materials", "sound", "maps", "particles", "scripts", "resource", "gamemodes" }

    function PANEL:Init()
        self.Search = ""
        self.Entries = {}
        self.Root = "addons"
        self.PathID = "MOD"
        self.Dir = ""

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
            draw.SimpleText(self.Virtual and "ADDON CONTENT" or "FILESYSTEM", "TBH.Header", 18, 5, TBH.Colors.tag)
            local crumb = self.Virtual and ((self.VTitle or "addon") .. "/" .. self.Dir)
                or ("garrysmod/" .. ((self.Root == "data") and "data/" or "") .. self.Dir)
            if #crumb > 32 then crumb = "..." .. string_sub(crumb, -29) end
            draw.SimpleText(crumb, "TBH.Small", 18, 29, TBH.Colors.textdim)
        end

        local rootBox = vgui.Create("DPanel", bar)
        self.RootBox = rootBox
        rootBox:Dock(LEFT)
        rootBox:SetWide(170)
        rootBox:DockMargin(190, 9, 0, 9)
        rootBox.Paint = nil
        self.BtnAddons = TBH.FS.Button(rootBox, "ADDONS", 76, function() self:SetRoot("addons") end)
        self.BtnData = TBH.FS.Button(rootBox, "DATA", 60, function() self:SetRoot("data") end)
        self.BtnData:SetTooltip("garrysmod/data - files here are read/write, saved in place")

        local refresh = vgui.Create("DButton", bar)
        refresh:Dock(RIGHT)
        refresh:SetWide(80)
        refresh:DockMargin(0, 11, 12, 11)
        refresh:SetText("Rescan")
        refresh:SetFont("TBH.Small")
        refresh:SetColor(TBH.Colors.text)
        refresh:SetTooltip("Read this folder again")
        refresh.Paint = function(btn, w, h)
            draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
            if btn:IsHovered() then draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline) end
        end
        refresh.DoClick = function() self:Scan() self:Populate() end

        local search = vgui.Create("DTextEntry", bar)
        search:Dock(RIGHT)
        search:SetWide(150)
        search:DockMargin(0, 11, 8, 11)
        search:SetFont("TBH.Small")
        search:SetPlaceholderText("filter this folder...")
        search.OnChange = function(entry)
            self.Search = string_lower(entry:GetText())
            self:Populate()
        end

        self.Left = vgui.Create("DPanel", self)
        self.Left:Dock(LEFT)
        self.Left:SetWide(380)
        self.Left:DockMargin(0, 0, 8, 0)
        self.Left.Paint = nil

        self.CountBar = vgui.Create("DPanel", self.Left)
        self.CountBar:Dock(BOTTOM)
        self.CountBar:SetTall(20)
        self.CountBar.Paint = function(_, _, h)
            draw.SimpleText(self.CountText or "", "TBH.Small", 4, h / 2, TBH.Colors.textdim, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
        end

        self.Scroll = vgui.Create("DScrollPanel", self.Left)
        self.Scroll:Dock(FILL)

        self.Viewer = vgui.Create("DPanel", self)
        self.Viewer:Dock(FILL)
        self.Viewer.Paint = function(_, w, h)
            if IsValid(self.Current) then return end
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
            draw.SimpleText("Pick a file on the left", "TBH.Header", w / 2, h / 2 - 40, TBH.Colors.textdim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            draw.SimpleText(".wav .mp3 .ogg  -  play it", "TBH.Body", w / 2, h / 2 - 8, TBH.Colors.dim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            draw.SimpleText(".lua .vmt .txt  -  edit it, saving applies it live", "TBH.Body", w / 2, h / 2 + 14, TBH.Colors.dim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
            draw.SimpleText(".vtf .png .jpg  -  view it, paint on it, apply it to the game", "TBH.Body", w / 2, h / 2 + 36, TBH.Colors.dim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
        end

        self:Scan()
        self:Populate()
        self:RefreshRootButtons()
    end

    function PANEL:SetVirtual(files, title, tag, note)
        self.Virtual = files
        self.VTitle = title
        self.VTag = tag
        self.VNote = note
        self.Root = "addon"
        self.PathID = "GAME"
        self.Dir = ""
        if IsValid(self.RootBox) then self.RootBox:SetVisible(false) end
        self:Scan()
        self:Populate()
    end

    function PANEL:RefreshRootButtons()
        self.BtnAddons.Active = (self.Root == "addons")
        self.BtnData.Active = (self.Root == "data")
    end

    function PANEL:SetRoot(root)
        self.Root = root
        self.PathID = (root == "data") and "DATA" or "MOD"
        self.Dir = ""
        self.Search = ""
        self:RefreshRootButtons()
        self:Scan()
        self:Populate()
    end

    function PANEL:GoTo(dir)
        self.Dir = dir
        self:Scan()
        self:Populate()
        self.Scroll:GetVBar():SetScroll(0)
    end

    function PANEL:GoUp()
        local parent = string_match(self.Dir, "^(.*)/[^/]+$") or ""
        if self.Root == "addons" and parent == "addons" then parent = "" end
        self:GoTo(parent)
    end

    function PANEL:Scan()
        local out = {}

        if self.Virtual then
            local prefix = (self.Dir == "") and "" or (self.Dir .. "/")
            local plen = #prefix
            local seen = {}

            for _, f in ipairs(self.Virtual) do
                local fp = f.path
                if plen == 0 or string_sub(fp, 1, plen) == prefix then
                    local rest = string_sub(fp, plen + 1)
                    local slash = string_find(rest, "/", 1, true)
                    if slash then
                        local d = string_sub(rest, 1, slash - 1)
                        if not seen[d] then
                            seen[d] = true
                            out[#out + 1] = { name = d, path = prefix .. d, kind = "dir" }
                        end
                    else
                        out[#out + 1] = { name = rest, path = fp, kind = "file", ext = TBH.FS.Ext(rest), size = f.size }
                    end
                end
            end
        elseif self.Root == "addons" and self.Dir == "" then
            local _, dirs = file.Find("addons/*", "MOD")
            for _, name in ipairs(dirs or {}) do
                local base = "addons/" .. name
                local entry = { name = name, path = base, kind = "addon", parts = {} }

                for _, sub in ipairs(CONTENT_DIRS) do
                    if file.IsDir(base .. "/" .. sub, "MOD") then
                        entry.parts[#entry.parts + 1] = string_upper(sub)
                    end
                end

                local json = file.Read(base .. "/addon.json", "MOD")
                if isstring(json) and json ~= "" then
                    local okJ, tbl = pcall(util.JSONToTable, json)
                    if okJ and istable(tbl) and isstring(tbl.title) and tbl.title ~= "" then
                        entry.title = tbl.title
                    end
                end

                out[#out + 1] = entry
            end

            for _, f in ipairs((file.Find("addons/*.gma", "MOD")) or {}) do
                out[#out + 1] = {
                    name = f, path = "addons/" .. f, kind = "gma", parts = {},
                    size = file.Size("addons/" .. f, "MOD"),
                }
            end
        else
            local pattern = (self.Dir == "") and "*" or (self.Dir .. "/*")
            local files, dirs = file.Find(pattern, self.PathID)

            for _, name in ipairs(dirs or {}) do
                out[#out + 1] = { name = name, path = (self.Dir == "") and name or (self.Dir .. "/" .. name), kind = "dir" }
            end

            for _, name in ipairs(files or {}) do
                local p = (self.Dir == "") and name or (self.Dir .. "/" .. name)
                out[#out + 1] = { name = name, path = p, kind = "file", ext = TBH.FS.Ext(name), size = file.Size(p, self.PathID) }
            end
        end

        local rank = { addon = 0, dir = 0, file = 1, gma = 2 }
        for _, e in ipairs(out) do e._low = string_lower(e.name) end
        table.sort(out, function(a, b)
            if rank[a.kind] ~= rank[b.kind] then return rank[a.kind] < rank[b.kind] end
            return a._low < b._low
        end)

        self.Entries = out
    end

    function PANEL:Populate()
        self.Scroll:Clear()

        local q = self.Search or ""
        local shown, total = 0, #self.Entries

        if self.Dir ~= "" then self:AddUpRow() end

        for _, e in ipairs(self.Entries) do
            if q == "" or string_find(e._low, q, 1, true)
                or (e.title and string_find(string_lower(e.title), q, 1, true)) then
                shown = shown + 1
                if shown <= MAX_ROWS then self:AddRow(e) end
            end
        end

        if shown > MAX_ROWS then
            local more = vgui.Create("DPanel", self.Scroll)
            more:Dock(TOP)
            more:SetTall(30)
            more.Paint = function(_, _, h)
                draw.SimpleText("+ " .. (shown - MAX_ROWS) .. " more - use the filter box", "TBH.Small", 8, h / 2, TBH.Colors.warn, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
            end
        end

        if total == 0 then
            local empty = vgui.Create("DPanel", self.Scroll)
            empty:Dock(TOP)
            empty:SetTall(50)
            empty.Paint = function(_, _, h)
                draw.SimpleText("Nothing here.", "TBH.Body", 6, h / 2, TBH.Colors.textdim, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
            end
        end

        self.CountText = shown .. " of " .. total .. " shown" .. (self.VNote and ("  -  " .. self.VNote) or "")
    end

    function PANEL:AddUpRow()
        local row = vgui.Create("DButton", self.Scroll)
        row:Dock(TOP)
        row:SetTall(ROW_H)
        row:DockMargin(0, 0, 0, 3)
        row:SetText("")
        row.Paint = function(r, w, h)
            draw.RoundedBox(5, 0, 0, w, h, r:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bgPanel)
            draw.SimpleText(".. (up)", "TBH.Body", 14, h / 2, TBH.Colors.tag, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
        end
        row.DoClick = function() self:GoUp() end
    end

    function PANEL:InfoFor(e)
        local path = e.path
        local info = {
            path = path, id = self.PathID, name = e.name, ext = e.ext or TBH.FS.Ext(e.name),
            root = self.Root, writable = (self.Root == "data"),
        }

        if self.Root == "addons" then
            info.addon = string_match(path, "^addons/([^/]+)/")
            info.inner = string_match(path, "^addons/[^/]+/(.+)$")
        elseif self.Root == "addon" then
            info.inner = path
            info.tag = self.VTag
        end

        return info
    end

    function PANEL:ClearViewer(thenDo)
        local cur = self.Current
        if IsValid(cur) and cur.IsDirty and cur:IsDirty() then
            Derma_Query("You have unsaved changes in this file.", "Hotloader",
                "Discard them", function()
                    cur:Remove()
                    self.Current = nil
                    thenDo()
                end,
                "Cancel", function() end)
            return
        end

        if IsValid(cur) then cur:Remove() end
        self.Current = nil
        thenDo()
    end

    local function IsNestedAddonFile(path)
        path = string_lower(string_gsub(path or "", "\\", "/"))
        local rest = string_match(path, "^addons/[^/]+/(.+)$")
        if not rest then return false end
        return not (string_sub(rest, 1, 7) == "models/" or string_sub(rest, 1, 10) == "materials/")
    end

    function PANEL:OpenFile(e)
        local info = self:InfoFor(e)
        local ext = info.ext
        local FS = TBH.FS
        self.CurrentEntry = e

        local blocked = (not self.Virtual) and (ext == "mdl" or ext == "vmt") and IsNestedAddonFile(info.path)

        self:ClearViewer(function()
            local panel

            if blocked then
                panel = vgui.Create("TBH.FSInfo", self.Viewer)
                panel:Dock(FILL)
                panel:Load(info, ".mdl and .vmt files in NESTED folders are not supported.\n\nThe engine only mounts garrysmod/addons/<addon>/models/...")
            elseif FS.AUDIO_EXT[ext] then
                panel = vgui.Create("TBH.FSAudio", self.Viewer)
                panel:Dock(FILL)
                panel.OnStep = function(delta) self:StepAudio(delta) end
                panel:Load(info)
            elseif ext == "mdl" then
                panel = vgui.Create("TBH.FSModel", self.Viewer)
                panel:Dock(FILL)
                panel:Load(info)
            elseif FS.IMAGE_EXT[ext] then
                panel = vgui.Create("TBH.FSImage", self.Viewer)
                panel:Dock(FILL)
                panel:Load(info)
            elseif FS.TEXT_EXT[ext] then
                panel = vgui.Create("TBH.FSEditor", self.Viewer)
                panel:Dock(FILL)
                panel:Load(info)
            else
                panel = vgui.Create("TBH.FSInfo", self.Viewer)
                panel:Dock(FILL)
                panel:Load(info)
            end

            self.Current = panel
            self.Viewer:InvalidateLayout(true)
            if panel.Fit and panel.W then
                timer.Simple(0.05, function() if IsValid(panel) then panel:Fit() end end)
            end
        end)
    end

    function PANEL:StepAudio(delta)
        local list = {}
        local at = 0

        for _, e in ipairs(self.Entries) do
            if e.kind == "file" and TBH.FS.AUDIO_EXT[e.ext] then
                list[#list + 1] = e
                if self.CurrentEntry == e then at = #list end
            end
        end

        if #list == 0 then return end
        local nextI = ((at - 1 + delta) % #list) + 1
        self:OpenFile(list[nextI])
    end

    function PANEL:AddRow(e)
        local isAddon = (e.kind == "addon" or e.kind == "gma")
        local row = vgui.Create("DButton", self.Scroll)
        row:Dock(TOP)
        row:SetTall(isAddon and ADDON_ROW_H or ROW_H)
        row:DockMargin(0, 0, 0, 3)
        row:SetText("")

        local isUs = isAddon and string_sub(e._low, 1, 10) == "hotloader_"
        local icon = TBH.FS.Icon(e.ext, e.kind == "dir" or e.kind == "addon")
        if e.kind == "gma" then icon = TBH.FS.Icon("gma") end

        row.Paint = function(r, w, h)
            local selected = (self.CurrentEntry == e)
            local col = TBH.Colors.bgPanel
            if r:IsHovered() then col = TBH.Colors.bgPanel2 end
            draw.RoundedBox(5, 0, 0, w, h, col)
            if selected then draw.RoundedBoxEx(5, 0, 0, 4, h, TBH.Colors.tag, true, false, true, false) end

            if icon then
                surface.SetMaterial(icon)
                surface.SetDrawColor(255, 255, 255, 255)
                surface.DrawTexturedRect(12, h / 2 - 8, 16, 16)
            end

            local name = e.name
            local maxc = isAddon and 34 or 40
            if #name > maxc then name = string_sub(name, 1, maxc) .. "..." end

            if isAddon then
                draw.SimpleText(name, "TBH.Body", 38, 8, TBH.Colors.text)

                local sub = e.title or ""
                if e.kind == "gma" and e.size then sub = TBH.FS.FormatSize(e.size) .. " - cannot be browsed" end
                if #sub > 48 then sub = string_sub(sub, 1, 48) .. "..." end
                draw.SimpleText(sub, "TBH.Small", 38, 27, TBH.Colors.textdim)

                local x = w - 8
                surface.SetFont("TBH.Small")
                local chips = {}
                if isUs then chips[#chips + 1] = { "THIS ADDON", true } end
                for i = #e.parts, 1, -1 do chips[#chips + 1] = { e.parts[i], false } end

                for _, c in ipairs(chips) do
                    local tw = surface.GetTextSize(c[1])
                    local cw = tw + 12
                    x = x - cw
                    if x < 40 then break end
                    draw.RoundedBox(7, x, h - 22, cw, 15, c[2] and TBH.Colors.accent or TBH.Colors.bg)
                    draw.SimpleText(c[1], "TBH.Small", x + cw / 2, h - 14.5, c[2] and Color(14, 26, 12) or TBH.Colors.dim, TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
                    x = x - 4
                end
            else
                draw.SimpleText(name, "TBH.Body", 38, h / 2, e.kind == "dir" and TBH.Colors.tag or TBH.Colors.text, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
                if e.kind == "file" and e.size then
                    draw.SimpleText(TBH.FS.FormatSize(e.size), "TBH.Small", w - 10, h / 2, TBH.Colors.dim, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
                end
            end
        end

        row.DoClick = function()
            if e.kind == "addon" or e.kind == "dir" then
                self:GoTo(e.path)
            elseif e.kind == "file" then
                self:OpenFile(e)
            end
        end

        row.DoRightClick = function()
            local menu = DermaMenu()
            menu:AddOption("Copy name", function() SetClipboardText(e.name) end):SetIcon("icon16/page_copy.png")
            menu:AddOption("Copy path", function()
                SetClipboardText(self.Virtual and e.path or ("garrysmod/" .. ((self.Root == "data") and "data/" or "") .. e.path))
            end):SetIcon("icon16/page_copy.png")

            if e.kind == "file" and (self.Virtual or not ((e.ext == "mdl" or e.ext == "vmt") and IsNestedAddonFile(e.path))) then
                menu:AddOption("Open as text", function()
                    local info = self:InfoFor(e)
                    self:ClearViewer(function()
                        local ed = vgui.Create("TBH.FSEditor", self.Viewer)
                        ed:Dock(FILL)
                        ed:Load(info)
                        self.Current = ed
                        self.CurrentEntry = e
                        self.Viewer:InvalidateLayout(true)
                    end)
                end):SetIcon("icon16/page_white_text.png")
            end

            if self.Root == "data" and (e.kind == "file" or e.kind == "dir") then
                menu:AddSpacer()
                menu:AddOption("Delete", function()
                    Derma_Query("Delete " .. e.path .. " ?", "Hotloader",
                        "Delete", function()
                            if e.kind == "file" then
                                file.Delete(e.path)
                            else
                                local function wipe(dir)
                                    local fs, ds = file.Find(dir .. "/*", "DATA")
                                    for _, f in ipairs(fs or {}) do file.Delete(dir .. "/" .. f) end
                                    for _, d in ipairs(ds or {}) do wipe(dir .. "/" .. d) end
                                    file.Delete(dir)
                                end
                                wipe(e.path)
                            end
                            self:Scan()
                            self:Populate()
                        end,
                        "Cancel", function() end)
                end):SetIcon("icon16/delete.png")
            end

            menu:Open()
        end
    end

    function PANEL:OnRemove()
        if IsValid(self.Current) then self.Current:Remove() end
    end

    vgui.Register("TBH.FilesystemPage", PANEL, "EditablePanel")
end

--------------------------------------------------------------------------------
-- INSTALLED ADDONS TAB WRAPPER: WORKSHOP ADDONS | FILESYSTEM ADDONS
--------------------------------------------------------------------------------

do
    local PANEL = {}

    function PANEL:Init()
        self.Mode = "workshop"

        local bar = vgui.Create("DPanel", self)
        bar:Dock(TOP)
        bar:SetTall(38)
        bar:DockMargin(0, 0, 0, 6)
        bar.Paint = function(_, w, h)
            draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bgPanel)
        end

        local function Segment(mode, text, iconPath, wide)
            local btn = vgui.Create("DButton", bar)
            btn:Dock(LEFT)
            btn:SetWide(wide)
            btn:DockMargin(5, 5, 0, 5)
            btn:SetText("")

            local iconMat = TBH.GetIcon(iconPath)
            btn.Paint = function(b, w, h)
                local active = self.Mode == mode
                draw.RoundedBox(5, 0, 0, w, h, active and TBH.Colors.accent or (b:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bg))

                if iconMat then
                    surface.SetMaterial(iconMat)
                    surface.SetDrawColor(255, 255, 255, active and 255 or 170)
                    surface.DrawTexturedRect(12, h / 2 - 8, 16, 16)
                end

                draw.SimpleText(text, "TBH.Body", 36, h / 2, active and Color(14, 26, 12) or TBH.Colors.textdim, TEXT_ALIGN_LEFT, TEXT_ALIGN_CENTER)
            end
            btn.DoClick = function() self:SetMode(mode) end
        end

        Segment("workshop", "WORKSHOP ADDONS", "icon16/package.png", 190)
        Segment("filesystem", "FILESYSTEM ADDONS", "icon16/folder.png", 200)

        bar.PaintOver = function(_, w, h)
            local hint = (self.Mode == "filesystem")
                and "browse folders, play sounds, edit lua live, paint materials"
                or "your main menu Addons list - hotload any of them"
            draw.SimpleText(hint, "TBH.Small", w - 12, h / 2, TBH.Colors.dim, TEXT_ALIGN_RIGHT, TEXT_ALIGN_CENTER)
        end

        self.Workshop = vgui.Create("TBH.InstalledPage", self)
        self.Workshop:Dock(FILL)
        self.Workshop:DockPadding(8, 8, 8, 8)
    end

    function PANEL:SetMode(mode)
        self.Mode = mode

        if mode == "filesystem" then
            if not IsValid(self.Filesystem) then
                self.Filesystem = vgui.Create("TBH.FilesystemPage", self)
                self.Filesystem:Dock(FILL)
                self.Filesystem:DockPadding(8, 8, 8, 8)
            end

            self.Workshop:SetVisible(false)
            self.Filesystem:SetVisible(true)
        else
            self.Workshop:SetVisible(true)
            if IsValid(self.Filesystem) then self.Filesystem:SetVisible(false) end
        end

        self:InvalidateLayout(true)
    end

    vgui.Register("TBH.InstalledTab", PANEL, "EditablePanel")
end

--------------------------------------------------------------------------------
-- Show Content In Addon (GMA virtual filesystem browser)
--------------------------------------------------------------------------------

function TBH.FS.OpenContentWindow(title, wsid, files, note)
    local frame = vgui.Create("DFrame")
    frame:SetSize(math.min(ScrW() - 60, 1300), math.min(ScrH() - 60, 780))
    frame:Center()
    frame:SetTitle("Content - " .. tostring(title) .. "  (" .. #files .. " files)")
    frame:SetSizable(true)
    frame:MakePopup()
    frame.Paint = function(_, w, h)
        draw.RoundedBox(6, 0, 0, w, h, TBH.Colors.bg)
        draw.RoundedBoxEx(6, 0, 0, w, 24, TBH.Colors.bgPanel, true, true, false, false)
    end

    local page = vgui.Create("TBH.FilesystemPage", frame)
    page:Dock(FILL)
    page:DockMargin(0, 0, 0, 0)
    page:SetVirtual(files, tostring(title), "ws_" .. tostring(wsid), note)
end

function TBH.FS.ShowAddonContent(title, wsid, gmaPath)
    wsid = tostring(wsid)

    local paths = {}
    if isstring(gmaPath) and gmaPath ~= "" then paths[#paths + 1] = gmaPath end
    for _, g in ipairs({
        "content/4000/" .. wsid .. "/gmpublisher.gma",
        "content/4000/" .. wsid .. "/" .. wsid .. "_legacy.bin",
        "cache/workshop/" .. wsid .. ".gma",
        "cache/workshop/" .. wsid .. ".cache",
    }) do
        paths[#paths + 1] = g
    end

    local lastErr
    for _, path in ipairs(paths) do
        local files, err = TBH.FS.ListGMA(path)
        if files then
            TBH.FS.OpenContentWindow(title, wsid, files, nil)
            return
        end
        lastErr = err
    end

    TBH.Msg("Show content: " .. tostring(lastErr))

    Derma_Query(
        "Lua is not allowed to read this addon's .gma directly:\n" .. tostring(paths[1])
        .. "\n\nThe engine can mount it instead, which also gives the file list. On huge addons that can freeze the game briefly. Try it?",
        "Hotloader", "Mount and list",
        function()
            for _, path in ipairs(paths) do
                local ok, success, list = pcall(game.MountGMA, path)
                if ok and success and istable(list) then
                    local out = {}
                    for _, f in ipairs(list) do
                        out[#out + 1] = { path = string_lower(f), size = file.Size(f, "GAME") or 0 }
                    end
                    table.sort(out, function(x, y) return x.path < y.path end)

                    TBH.FS.OpenContentWindow(title, wsid, out, "listed through the engine")
                    return
                end
            end

            TBH.NotifyLocally("Could not find or read a .gma for " .. tostring(title) .. " (tried " .. #paths .. " locations).", 2, 8)
        end,
        "Cancel", function() end
    )
end

function TBH.FS.FindGMA(wsid)
    wsid = tostring(wsid)

    for _, a in ipairs((engine and engine.GetAddons and engine.GetAddons()) or {}) do
        if tostring(a.wsid) == wsid and isstring(a.file) and a.file ~= "" then return a.file end
    end

    for _, c in ipairs({ "cache/workshop/" .. wsid .. ".gma", "download/workshop/" .. wsid .. ".gma" }) do
        if (file.Size(c, "MOD") or 0) > 0 then return c end
    end

    for _, id in ipairs({ "WORKSHOP", "GAME", "MOD", "DOWNLOAD" }) do
        local ok, found = pcall(file.Find, "content/4000/" .. wsid .. "/*.gma", id)
        if ok and found and found[1] then return "content/4000/" .. wsid .. "/" .. found[1] end
    end
end

function TBH.FS.ShowContentByWSID(wsid, title)
    local path = TBH.FS.FindGMA(wsid)
    if not path then
        TBH.NotifyLocally("Could not find the .gma for " .. tostring(wsid) .. " (is it downloaded?)", 3, 6)
        return
    end

    TBH.FS.ShowAddonContent(title or wsid, wsid, path)
end
