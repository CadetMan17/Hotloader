-- Filesystem tab live Lua runner (plain chunks, ENT/SWEP/EFFECT, STOOLs, RUN SERVER)
-- and GLOBAL PLAY streamed sound system.

TBH.FS = TBH.FS or {}

--------------------------------------------------------------------------------
-- Live Lua Runner
--------------------------------------------------------------------------------

do
    local FS = TBH.FS

    FS.ServerLuaCVar = SERVER and (GetConVar("hotloader_fs_serverlua") or CreateConVar("hotloader_fs_serverlua", "1", { FCVAR_ARCHIVE, FCVAR_NOTIFY }, "Let superadmins push lua from the Filesystem tab editor to the server (RUN SERVER). Listen server host is always allowed.")) or nil

    function FS.Classify(rel)
        -- Fix: detect STOOLs explicitly so editing stools doesn't try to overwrite gmod_tool
        local stool = string.match(rel, "^weapons/gmod_tool/stools/([^/]+)%.lua$")
        if stool then return "stools", stool, nil end

        for _, kind in ipairs({ "weapons", "entities", "effects" }) do
            local single = string.match(rel, "^" .. kind .. "/([^/]+)%.lua$")
            if single then return kind, single, nil end

            local cls, sub = string.match(rel, "^" .. kind .. "/([^/]+)/(.+)$")
            if cls then return kind, cls, sub end
        end
    end

    local function ReadLua(path, overrides)
        if overrides[path] then return overrides[path] end
        return file.Read(path, "LUA")
    end

    local function RunPlain(rel, code)
        local fn = CompileString(code, "hotloader_fs/" .. rel, false)
        if isstring(fn) then return false, fn end

        local ok, err = pcall(fn)
        if not ok then return false, tostring(err) end

        return true, "ran " .. rel
    end

    local function RunStool(mode, rel, code)
        local toolSWEP = weapons.GetStored("gmod_tool")
        if not toolSWEP then return false, "gmod_tool is not registered" end
        toolSWEP.Tool = toolSWEP.Tool or {}

        local ToolObj = _G.ToolObj
        if not (istable(ToolObj) and isfunction(ToolObj.Create)) then
            local axisTool = toolSWEP.Tool.axis
            ToolObj = istable(axisTool) and getmetatable(axisTool) or nil
        end
        if not (istable(ToolObj) and isfunction(ToolObj.Create)) then
            return false, "ToolObj class not found"
        end

        local fn = CompileString(code, "hotloader_fs/" .. rel, false)
        if isstring(fn) then return false, fn end

        local env = setmetatable({}, { __index = _G })
        local TOOL = ToolObj:Create()
        TOOL.Mode = mode
        env.TOOL = TOOL
        env.SWEP = toolSWEP
        env.ToolObj = ToolObj
        env.AddCSLuaFile = function() end
        setfenv(fn, env)

        local ok, err = pcall(fn)
        if not ok then return false, tostring(err) end

        local final = rawget(env, "TOOL") or TOOL
        if istable(final) then
            if final.Mode == nil then final.Mode = mode end
            pcall(function() if final.CreateConVars then final:CreateConVars() end end)
            toolSWEP.Tool[final.Mode] = final
            TBH.ToolTemplates = TBH.ToolTemplates or {}
            TBH.ToolTemplates[final.Mode] = final
            TBH.RepairToolguns()
        end

        return true, "re-registered stool '" .. mode .. "' across live toolguns"
    end

    local function RunScripted(kind, class, sub, rel, code)
        if kind == "stools" then
            return RunStool(class, rel, code)
        end

        local overrides = { [rel] = code }
        local entry

        if not sub then
            entry = rel
        else
            local dir = kind .. "/" .. class .. "/"
            local listTbl = SERVER and { "init.lua", "shared.lua" } or { "cl_init.lua", "shared.lua" }
            if kind == "effects" then listTbl = { "init.lua", "cl_init.lua" } end

            for _, name in ipairs(listTbl) do
                if overrides[dir .. name] or file.Exists(dir .. name, "LUA") then
                    entry = dir .. name
                    break
                end
            end

            if not entry then return false, "no " .. (SERVER and "init.lua" or "cl_init.lua") .. " / shared.lua found for " .. class end
        end

        if kind == "effects" and SERVER then return false, "effects only exist on the client" end

        local tbl, global
        if kind == "weapons" then
            tbl = { Primary = {}, Secondary = {}, Folder = "weapons/" .. class, ClassName = class }
            global = "SWEP"
        elseif kind == "entities" then
            tbl = { Folder = "entities/" .. class, ClassName = class }
            global = "ENT"
        else
            tbl = {}
            global = "EFFECT"
        end

        local env = setmetatable({}, { __index = _G })
        env[global] = tbl
        env.AddCSLuaFile = function() end

        local curDir = string.match(entry, "^(.*/)[^/]+$") or ""
        local depth = 0

        local function RunFile(path)
            depth = depth + 1
            if depth > 12 then error("include depth too deep: " .. path) end

            local src = ReadLua(path, overrides)
            if not src then
                depth = depth - 1
                error("include: could not read " .. path)
            end

            local fn = CompileString(src, "hotloader_fs/" .. path, false)
            if isstring(fn) then
                depth = depth - 1
                error(fn, 0)
            end

            setfenv(fn, env)

            local prevDir = curDir
            curDir = string.match(path, "^(.*/)[^/]+$") or ""
            local res = fn()
            curDir = prevDir
            depth = depth - 1

            return res
        end

        env.include = function(name)
            local try = { curDir .. name, name }
            for _, p in ipairs(try) do
                if ReadLua(p, overrides) then return RunFile(p) end
            end
            return include(name)
        end

        local ok, err = pcall(RunFile, entry)
        if not ok then return false, tostring(err) end

        if kind == "weapons" then
            weapons.Register(tbl, class)
            if weapons.OnLoaded then weapons.OnLoaded() end
        elseif kind == "entities" then
            scripted_ents.Register(tbl, class)
            if scripted_ents.OnLoaded then scripted_ents.OnLoaded() end
        else
            effects.Register(tbl, class)
        end

        local refreshed = 0
        if kind ~= "effects" then
            for _, ent in ipairs(ents.FindByClass(class)) do
                for k, v in pairs(tbl) do
                    if isfunction(v) then ent[k] = v end
                end
                refreshed = refreshed + 1
            end
        end

        return true, "re-registered " .. kind .. "/" .. class .. " (" .. entry .. "), " .. refreshed .. " existing entit" .. (refreshed == 1 and "y" or "ies") .. " updated"
    end

    function FS.RunLua(rel, code)
        local kind, class, sub = FS.Classify(rel)
        local ok, res, msg = pcall(function()
            if kind then return RunScripted(kind, class, sub, rel, code) end
            return RunPlain(rel, code)
        end)

        if not ok then return false, tostring(res) end
        return res, msg
    end

    if CLIENT then
        local MAX_COMPRESSED = 60000

        function FS.SendToServer(rel, code)
            local comp = util.Compress(code)
            if not comp or #comp > MAX_COMPRESSED then
                return false, "file is too big to send in one message (" .. (comp and #comp or 0) .. " bytes compressed, max " .. MAX_COMPRESSED .. ")"
            end

            TBH.Net:Start("fsrun")
            net.WriteString(rel)
            net.WriteUInt(#comp, 32)
            net.WriteData(comp, #comp)
            net.SendToServer()

            return true, "sent to the server, waiting for the result..."
        end

        TBH.Net:Receive("fsresult", function()
            local ok = net.ReadBool()
            local msg = net.ReadString()
            TBH.NotifyLocally("SERVER: " .. msg, ok and 1 or 2, 6)
        end)
    end

    if SERVER then
        local function Reply(ply, ok, msg)
            if not IsValid(ply) then
                TBH.Msg("FS: " .. msg, ok and TBH.Colors.ok or TBH.Colors.error)
                return
            end

            TBH.Net:Start("fsresult")
            net.WriteBool(ok)
            net.WriteString(string.sub(msg, 1, 400))
            net.Send(ply)
        end

        TBH.Net:Receive("fsrun", function(len, ply)
            local rel = net.ReadString()
            local size = net.ReadUInt(32)

            if not IsValid(ply) then return end

            local allowed = ply:IsListenServerHost()
                or (ply:IsSuperAdmin() and FS.ServerLuaCVar:GetBool())

            if not allowed then
                Reply(ply, false, "permission denied (superadmin + hotloader_fs_serverlua 1 needed)")
                return
            end

            if size == 0 or size > 60000 then
                Reply(ply, false, "bad message size")
                return
            end

            local comp = net.ReadData(size)
            local code = util.Decompress(comp)

            if not isstring(code) or #code > 400000 then
                Reply(ply, false, "could not decompress the file (or it is too big)")
                return
            end

            if #rel > 260 or string.find(rel, "..", 1, true) or string.sub(rel, -4) ~= ".lua" then
                Reply(ply, false, "invalid path: " .. string.sub(rel, 1, 80))
                return
            end

            local ok, msg = FS.RunLua(rel, code)
            TBH.Msg("FS: " .. ply:Nick() .. " ran " .. rel .. " -> " .. tostring(msg), ok and TBH.Colors.ok or TBH.Colors.error)
            Reply(ply, ok, tostring(msg))
        end)
    end
end

--------------------------------------------------------------------------------
-- Global Play audio streaming
--------------------------------------------------------------------------------

do
    local FS = TBH.FS
    FS.GlobalChannels = FS.GlobalChannels or {}

    local function StopAll()
        for _, ch in ipairs(FS.GlobalChannels) do
            if IsValid(ch) then ch:Stop() end
        end
        FS.GlobalChannels = {}
    end

    if CLIENT then
        function FS.GlobalPlay(path, vol, pitch)
            TBH.Net:Start("fsglobalplay")
            net.WriteString(path)
            net.WriteFloat(vol)
            net.WriteFloat(pitch)
            net.SendToServer()
        end

        function FS.GlobalStop()
            TBH.Net:Start("fsglobalstop")
            net.SendToServer()
        end

        TBH.Net:Receive("fsglobalplay", function()
            local path = net.ReadString()
            local vol = math.Clamp(net.ReadFloat(), 0, 1)
            local pitch = math.Clamp(net.ReadFloat(), 0.1, 3)

            if not file.Exists(path, "GAME") then return end

            for i = #FS.GlobalChannels, 1, -1 do
                if not IsValid(FS.GlobalChannels[i]) then table.remove(FS.GlobalChannels, i) end
            end

            if #FS.GlobalChannels >= 8 then
                local old = table.remove(FS.GlobalChannels, 1)
                if IsValid(old) then old:Stop() end
            end

            sound.PlayFile(path, "", function(ch)
                if not IsValid(ch) then return end
                ch:SetVolume(vol)
                ch:SetPlaybackRate(pitch)
                FS.GlobalChannels[#FS.GlobalChannels + 1] = ch
            end)
        end)

        TBH.Net:Receive("fsglobalstop", StopAll)
    end

    if SERVER then
        local cvar = GetConVar("hotloader_fs_globalsound") or CreateConVar("hotloader_fs_globalsound", "1", { FCVAR_ARCHIVE, FCVAR_NOTIFY }, "Who may use GLOBAL PLAY in the Filesystem tab audio player. 0 = nobody, 1 = admins, 2 = superadmins")
        local last = {}

        local function Allowed(ply)
            if not IsValid(ply) then return false end
            if ply:IsListenServerHost() then return true end

            local level = cvar:GetInt()
            if level <= 0 then return false end
            if level >= 2 then return ply:IsSuperAdmin() end
            return ply:IsAdmin()
        end

        TBH.Net:Receive("fsglobalplay", function(len, ply)
            local path = string.lower(net.ReadString())
            local vol = net.ReadFloat()
            local pitch = net.ReadFloat()

            if not Allowed(ply) then
                TBH.Net:Start("fsresult")
                net.WriteBool(false)
                net.WriteString("global play is not allowed for you (hotloader_fs_globalsound)")
                net.Send(ply)
                return
            end

            if (last[ply] or 0) > CurTime() then return end
            last[ply] = CurTime() + 0.75

            local ext = string.match(path, "%.(%w+)$")
            if #path > 200 or string.sub(path, 1, 6) ~= "sound/" or string.find(path, "..", 1, true)
                or not (ext == "wav" or ext == "mp3" or ext == "ogg") then
                return
            end

            TBH.Msg("FS: " .. ply:Nick() .. " played " .. path .. " for everyone")

            TBH.Net:Start("fsglobalplay")
            net.WriteString(path)
            net.WriteFloat(math.Clamp(vol, 0, 1))
            net.WriteFloat(math.Clamp(pitch, 0.1, 3))
            net.Broadcast()
        end)

        TBH.Net:Receive("fsglobalstop", function(len, ply)
            if not Allowed(ply) then return end
            TBH.Net:Start("fsglobalstop")
            net.Broadcast()
        end)
    end
end
