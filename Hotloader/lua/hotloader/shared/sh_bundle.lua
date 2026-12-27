-- Bundle sandbox & lifecycle engine:
--   * Cached file-tree indexing & platform-matched file sorting
--   * Sandboxed hook / timer / list / concommand / net / cvars / properties / include / module
--   * Fresh-boot world simulation during active init steps
--   * Frame-spread coroutine init pump with collision-guard & baseclass resolution
--   * ULib / ULX hook reinitialization & module loading integration
--   * Soft unload + class registry cleanup + bundle profiler statistics

TBH.Bundles = TBH.Bundles or {}

do
    local Bundle = {}
    Bundle.__index = Bundle
    TBH.Bundle = Bundle

    local file_Read    = file.Read
    local string_find  = string.find
    local string_match = string.match
    local string_gsub  = string.gsub
    local string_sub   = string.sub
    local string_gmatch = string.gmatch
    local string_lower = string.lower
    local table_concat = table.concat
    local isLinux      = system.IsLinux()

    local BundleCounter = 0

    local ClassTypes = {
        entities = { Global = "ENT", Table = scripted_ents, Count = 2 },
        weapons  = { Global = "SWEP", Table = weapons, Count = 3 },
    }

    if CLIENT then
        ClassTypes.effects = { Global = "EFFECT", Table = effects, Count = 2 }
        ClassTypes.vgui    = { Global = "PANEL", Table = vgui, Count = 2 }
    end

    local function IsClientClassType(typename)
        return typename == "vgui" or typename == "effects"
    end

    local function CleanRelLuaPath(path)
        if not isstring(path) then return "" end
        local p = string_gsub(path, "\\", "/")
        p = string_gsub(p, "^%./+", "")
        p = string_gsub(p, "^/+", "")
        while string_find(p, "/./", 1, true) do
            p = string_gsub(p, "/%./", "/")
        end
        return p
    end

    local function CanonicalizePath(path)
        local p = CleanRelLuaPath(path)
        if p == "" then return "" end

        local parts = {}
        for seg in string_gmatch(p, "[^/]+") do
            if seg == ".." then
                if #parts > 0 and parts[#parts] ~= ".." then
                    parts[#parts] = nil
                end
            elseif seg ~= "." and seg ~= "" then
                parts[#parts + 1] = seg
            end
        end

        return table_concat(parts, "/")
    end

    local function NormPathKey(relpath)
        local p = CanonicalizePath(relpath)
        p = string_gsub(string_lower(p), "^lua/", "")
        return p
    end

    ------------------------------------------------------------------------
    -- Hook tracking (preserves priority vararg for ULib / compatible hook libs)
    ------------------------------------------------------------------------

    function Bundle:GIDHook(event, identifier)
        return "TBH." .. tostring(self.ID) .. "." .. event .. "." .. tostring(identifier)
    end

    function Bundle:AddHook(event, identifier, callback, ...)
        local ev = self.Hooks[event]
        if not ev then
            ev = {}
            self.Hooks[event] = ev
        end

        ev[identifier] = callback

        local key = event .. "\1" .. tostring(identifier)
        local gid = self:GIDHook(event, identifier)
        self.HookGIDs[key] = gid

        local prio = select(1, ...)
        if isnumber(prio) then
            self.HookPriorities[key] = prio
        else
            self.HookPriorities[key] = 0
        end

        local registered = callback

        if not isstring(identifier) then
            local bundle = self
            registered = function(...)
                if not IsValid(identifier) then
                    bundle:RemoveHook(event, identifier)
                    return
                end
                return callback(identifier, ...)
            end
        end

        if TBH.FrameHooks[event] then
            local inner, bundle = registered, self
            registered = function(...)
                if not bundle.InitFinished then return end
                return inner(...)
            end
        end

        self.RegisteredHookFns[key] = registered

        local h = _G.hook
        if h and isfunction(h.Add) then
            h.Add(event, gid, registered, ...)
        end
    end

    function Bundle:RemoveHook(event, identifier)
        local key = event .. "\1" .. tostring(identifier)
        local gid = self.HookGIDs[key]

        if gid then
            local h = _G.hook
            if h and isfunction(h.Remove) then
                h.Remove(event, gid)
            end
            self.HookGIDs[key] = nil
        end

        self.HookPriorities[key] = nil
        self.RegisteredHookFns[key] = nil

        if self.Hooks[event] then
            self.Hooks[event][identifier] = nil
        end
    end

    function Bundle:CallHooks(event, ...)
        local ev = self.Hooks[event]
        if not ev then return end

        for identifier, callback in pairs(ev) do
            local ok, err
            if isstring(identifier) then
                ok, err = pcall(callback, ...)
            else
                ok, err = pcall(callback, identifier, ...)
            end
            if not ok then
                self:Error("hook '" .. tostring(event) .. "' [" .. tostring(identifier) .. "]: " .. tostring(err))
            end
        end
    end

    ------------------------------------------------------------------------
    -- Timer tracking
    ------------------------------------------------------------------------

    function Bundle:TimerGID(name)
        return "TBH." .. tostring(self.ID) .. ".timer." .. tostring(name)
    end

    ------------------------------------------------------------------------
    -- Executed-file bookkeeping (prevents duplicate execution across loaders)
    ------------------------------------------------------------------------

    function Bundle:HasExecutedFile(relpath)
        return self.ExecutedFiles[NormPathKey(relpath)] == true
    end

    function Bundle:MarkExecutedFile(relpath)
        self.ExecutedFiles[NormPathKey(relpath)] = true
    end

    ------------------------------------------------------------------------
    -- Sandboxed environment
    ------------------------------------------------------------------------

    function Bundle:BuildEnvironment()
        local bundle = self
        local env = {}

        -- Dynamic hookSandbox: always delegates unknown keys to live _G.hook
        local hookSandbox = setmetatable({}, {
            __index = function(_, key)
                local h = _G.hook
                return h and h[key]
            end,
        })

        if TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.RegisterHookSandbox then
            TBH.Compat.ULib.RegisterHookSandbox(hookSandbox, bundle)
        end

        function hookSandbox.Add(event, identifier, callback, ...)
            if not isstring(event) or identifier == nil then return end
            if callback == nil then return bundle:RemoveHook(event, identifier) end
            if not isfunction(callback) then return end
            bundle:AddHook(event, identifier, callback, ...)
        end

        function hookSandbox.Remove(event, identifier, ...)
            if not isstring(event) or identifier == nil then return end
            bundle:RemoveHook(event, identifier)
        end

        function hookSandbox.GetTable()
            local h = _G.hook
            local real = (h and isfunction(h.GetTable)) and h.GetTable() or {}
            local merged = {}

            for event, tab in pairs(real) do
                local copy = {}
                for id, fn in pairs(tab) do copy[id] = fn end
                merged[event] = copy
            end

            for event, tab in pairs(bundle.Hooks) do
                if not merged[event] then merged[event] = {} end
                for id, fn in pairs(tab) do
                    merged[event][id] = fn
                end
            end

            return merged
        end

        function hookSandbox.GetULibTable()
            local h = _G.hook
            if not (h and isfunction(h.GetULibTable)) then return nil end

            local ok, real = pcall(h.GetULibTable)
            if not ok or not istable(real) then return nil end

            local merged = {}
            for event, prios in pairs(real) do
                if istable(prios) then
                    merged[event] = {}
                    for prio, ids in pairs(prios) do
                        if istable(ids) then
                            local copy = {}
                            for id, entry in pairs(ids) do
                                if istable(entry) then
                                    copy[id] = { fn = entry.fn, isstring = entry.isstring }
                                elseif isfunction(entry) then
                                    copy[id] = { fn = entry, isstring = isstring(id) }
                                else
                                    copy[id] = entry
                                end
                            end
                            merged[event][prio] = copy
                        end
                    end
                end
            end

            for event, tab in pairs(bundle.Hooks) do
                merged[event] = merged[event] or {}
                for id, fn in pairs(tab) do
                    local key = event .. "\1" .. tostring(id)
                    local prio = bundle.HookPriorities[key] or 0
                    merged[event][prio] = merged[event][prio] or {}
                    merged[event][prio][id] = { fn = fn, isstring = isstring(id) }
                end
            end

            return merged
        end

        env.hook = hookSandbox

        -- timer sandbox
        local timerSandbox = setmetatable({}, {
            __index = function(_, key)
                local t = _G.timer
                return t and t[key]
            end,
        })

        local function HoldTimers()
            return bundle.InitActive == true and not bundle.InitFinished
        end

        function timerSandbox.Simple(delay, func)
            if HoldTimers() and isfunction(func) then
                bundle.HeldTimers[#bundle.HeldTimers + 1] = function()
                    timer.Simple(delay, func)
                end
                return
            end
            return timer.Simple(delay, func)
        end

        function timerSandbox.Create(name, delay, reps, func, ...)
            if name == nil then return timer.Create(name, delay, reps, func, ...) end

            if HoldTimers() and isfunction(func) then
                local nargs = select("#", ...)
                local args = nargs > 0 and { ... } or nil
                local entry = { name = tostring(name) }
                entry.start = function()
                    local gid = bundle:TimerGID(name)
                    bundle.Timers[tostring(name)] = gid
                    if args then
                        timer.Create(gid, delay, reps, func, unpack(args, 1, nargs))
                    else
                        timer.Create(gid, delay, reps, func)
                    end
                end
                bundle.HeldTimers[#bundle.HeldTimers + 1] = entry
                bundle.HeldByName[tostring(name)] = entry
                return
            end

            local gid = bundle:TimerGID(name)
            bundle.Timers[tostring(name)] = gid
            return timer.Create(gid, delay, reps, func, ...)
        end

        function timerSandbox.Remove(name)
            local held = bundle.HeldByName[tostring(name)]
            if held then
                held.cancelled = true
                bundle.HeldByName[tostring(name)] = nil
                return
            end

            local gid = bundle.Timers[tostring(name)]
            if gid then
                timer.Remove(gid)
                bundle.Timers[tostring(name)] = nil
                return
            end
            return timer.Remove(name)
        end

        function timerSandbox.Exists(name)
            local gid = bundle.Timers[tostring(name)]
            if gid and timer.Exists(gid) then return true end
            return timer.Exists(name)
        end

        env.timer = timerSandbox

        -- registration tracking
        bundle.ListKeys, bundle.ListValues = bundle.ListKeys or {}, bundle.ListValues or {}
        bundle.ConCommands, bundle.NetNames = bundle.ConCommands or {}, bundle.NetNames or {}
        bundle.ConCommandSet, bundle.NetNameSet = bundle.ConCommandSet or {}, bundle.NetNameSet or {}
        bundle.CVarCallbacks, bundle.PropertyNames = bundle.CVarCallbacks or {}, bundle.PropertyNames or {}

        local listSandbox = setmetatable({}, { __index = list })

        function listSandbox.Set(name, key, value)
            bundle.ListKeys[#bundle.ListKeys + 1] = { name, key }
            return list.Set(name, key, value)
        end

        function listSandbox.Add(name, value)
            bundle.ListValues[#bundle.ListValues + 1] = { name, value }
            return list.Add(name, value)
        end

        env.list = listSandbox

        local concommandSandbox = setmetatable({}, { __index = concommand })

        function concommandSandbox.Add(name, ...)
            if isstring(name) then
                local low = string_lower(name)
                if not bundle.ConCommandSet[low] then
                    bundle.ConCommandSet[low] = true
                    bundle.ConCommands[#bundle.ConCommands + 1] = low
                end
            end
            return concommand.Add(name, ...)
        end

        env.concommand = concommandSandbox

        local netSandbox = setmetatable({}, { __index = net })

        function netSandbox.Receive(name, ...)
            if isstring(name) then
                local low = string_lower(name)
                if not bundle.NetNameSet[low] then
                    bundle.NetNameSet[low] = true
                    bundle.NetNames[#bundle.NetNames + 1] = low
                end
            end
            return net.Receive(name, ...)
        end

        env.net = netSandbox

        local cvarsSandbox = setmetatable({}, { __index = cvars })

        function cvarsSandbox.AddChangeCallback(name, fn, id)
            bundle.CVarCallbacks[#bundle.CVarCallbacks + 1] = { name, id }
            return cvars.AddChangeCallback(name, fn, id)
        end

        env.cvars = cvarsSandbox

        if properties then
            local propertiesSandbox = setmetatable({}, { __index = properties })

            function propertiesSandbox.Add(name, tab)
                if isstring(name) then bundle.PropertyNames[#bundle.PropertyNames + 1] = name end
                return properties.Add(name, tab)
            end

            env.properties = propertiesSandbox
        end

        -- include / IncludeCS / AddCSLuaFile / CompileFile / require / module
        env.include = function(path)
            local result = bundle:Include(path)
            return result
        end

        env.IncludeCS = function(path)
            if SERVER then
                bundle:AddCSLuaFileSandboxed(path)
            end
            local result = bundle:Include(path)
            return result
        end

        env.AddCSLuaFile = function(path, ...)
            bundle:AddCSLuaFileSandboxed(path)
        end

        env.CompileFile = function(path)
            local result = bundle:CompileFileSandboxed(path)
            return result
        end

        env.require = function(name, ...)
            local modname = tostring(name)
            local modpath = "includes/modules/" .. modname .. ".lua"

            if bundle:HasExecutedFile(modpath) then
                return _G.package and _G.package.loaded and _G.package.loaded[modname] or true
            end

            if _G.package and _G.package.loaded and _G.package.loaded[modname] ~= nil then
                return _G.require(name, ...)
            end

            local body = file_Read(modpath, "LUA") or file_Read("lua/" .. modpath, "GAME")
            if body then
                return bundle:InitializeFile(modpath)
            end

            return _G.require(name, ...)
        end

        env.module = function(name, ...)
            local callingEnv = getfenv(2)
            local moduleEnv = {}

            local hasSeeAll = false
            local loaders = { ... }
            for i = 1, #loaders do
                if loaders[i] == package.seeall then
                    hasSeeAll = true
                    break
                end
            end

            local M = _G[name]
            M = (istable(M) and M) or {}

            setmetatable(moduleEnv, {
                __index = function(_, key)
                    if hasSeeAll and callingEnv[key] ~= nil then
                        return callingEnv[key]
                    end
                    return M[key]
                end,
                __newindex = function(_, key, value)
                    M[key] = value
                end,
            })

            setfenv(2, moduleEnv)
            _G[name] = M
        end

        -- Fresh boot fakes (active only while an init unit executes, prior to InitPostEntity)
        local function FakeActive()
            return bundle.InitActive == true and not bundle.InitPostEntity and not bundle.AllowRealEntities
        end

        local function PostInitFake(func, retval)
            return function(...)
                if FakeActive() then
                    if retval == "emptytable" then return {} end
                    return retval
                end
                return func(...)
            end
        end

        if CLIENT then
            local realEntity = Entity

            env.Player = PostInitFake(Player, NULL)
            env.LocalPlayer = PostInitFake(LocalPlayer, NULL)

            env.Entity = function(...)
                if not FakeActive() then return realEntity(...) end
                local ent = realEntity(...)
                if IsValid(ent) and ent:IsPlayer() then return NULL end
                return ent
            end

            local playerSandbox = setmetatable({
                GetAll         = PostInitFake(player.GetAll, "emptytable"),
                GetHumans      = PostInitFake(player.GetHumans, "emptytable"),
                GetCount       = PostInitFake(player.GetCount, 0),
                GetByAccountID = PostInitFake(player.GetByAccountID, false),
                GetBySteamID   = PostInitFake(player.GetBySteamID, false),
                GetBySteamID64 = PostInitFake(player.GetBySteamID64, false),
                GetByUniqueID  = PostInitFake(player.GetByUniqueID, false),
            }, { __index = player })

            env.player = playerSandbox
        end

        local entsSandbox = setmetatable({
            GetAll   = PostInitFake(ents.GetAll, "emptytable"),
            GetCount = PostInitFake(ents.GetCount, 0),
        }, { __index = ents })

        env.ents = entsSandbox

        -- Global fallback: reads fall through to _G, writes update _G directly
        setmetatable(env, {
            __index = function(_, key)
                return _G[key]
            end,
            __newindex = function(_, key, value)
                _G[key] = value
            end,
        })

        self.Environment = env
    end

    ------------------------------------------------------------------------
    -- Bundle creation
    ------------------------------------------------------------------------

    function Bundle:Create(files, name, wsid)
        BundleCounter = BundleCounter + 1

        TBH.Diag("[" .. tostring(name) .. "] bundle creating (file tree from " .. #(files or {}) .. " files)")

        local bundle = setmetatable({}, Bundle)

        bundle.ID = BundleCounter
        bundle.WSID = wsid and tostring(wsid) or nil
        bundle.Name = name or "unknown"
        bundle.Files = {}
        bundle.FindCache = {}
        bundle.FlatFiles = files or {}
        bundle.Hooks = {}
        bundle.HookGIDs = {}
        bundle.HookPriorities = {}
        bundle.RegisteredHookFns = {}
        bundle.Timers = {}
        bundle.Errors = {}
        bundle.ExecutedFiles = {}
        bundle.IncludeStack = {}
        bundle.InitPostEntity = false
        bundle.LoadMapNav = false
        bundle.Unloaded = false
        bundle.RegisteredClasses = {
            entities = {},
            weapons = {},
            effects = {},
            vgui = {},
        }
        bundle.PendingBaseClasses = {}
        bundle.InitActive = false
        bundle.InitFinished = false
        bundle.HeldTimers = {}
        bundle.HeldByName = {}

        bundle.Information = {
            models = 0,
            materials = 0,
            lua = 0,
            sound = 0,
            other = 0,
        }

        TBH.Bundles[bundle.ID] = bundle

        bundle:BuildEnvironment()
        bundle:BuildFileTree(files or {})

        TBH.Diag("[" .. tostring(name) .. "] file tree built")

        return bundle
    end

    ------------------------------------------------------------------------
    -- File tree (optimized: gmatch without per-file table allocation)
    ------------------------------------------------------------------------

    function Bundle:BuildFileTree(files)
        local root = self.Files
        self.FindCache = {}

        for i = 1, #files do
            local filename = files[i]
            local folder = string_match(filename, "^%w+")

            if folder then
                local bucket = self.Information[folder]
                if bucket then
                    self.Information[folder] = bucket + 1
                else
                    self.Information.other = self.Information.other + 1
                end
            end

            if SERVER then
                if not self.LoadMapNav and filename == ("maps/" .. game.GetMap() .. ".nav") then
                    self.LoadMapNav = true
                end
            elseif CLIENT then
                if folder == "resource" and string_match(filename, "%.properties$") then
                    TBH.ParsePropertiesFile(filename)
                end
            end

            if folder == "lua" or folder == "gamemodes" then
                local curdir = root
                for seg in string_gmatch(filename, "[^/]+") do
                    if string_sub(seg, -4) == ".lua" then
                        curdir[#curdir + 1] = seg
                    else
                        local sub = curdir[seg]
                        if not sub then
                            sub = {}
                            curdir[seg] = sub
                        end
                        curdir = sub
                    end
                end
            end
        end
    end

    ------------------------------------------------------------------------
    -- Tree queries (cached per path for fast repeated lookups)
    ------------------------------------------------------------------------

    local function ShallowCopyArray(arr)
        local n = #arr
        if n == 0 then return {} end
        local copy = {}
        for i = 1, n do copy[i] = arr[i] end
        return copy
    end

    function Bundle:Find(...)
        local nargs = select("#", ...)
        local key = nargs > 0 and table_concat({ ... }, "\1", 1, nargs) or ""
        local cached = self.FindCache and self.FindCache[key]

        if cached then
            return ShallowCopyArray(cached.files), ShallowCopyArray(cached.folders)
        end

        local curdir = self.Files
        for i = 1, nargs do
            local name = select(i, ...)
            curdir = curdir and curdir[name] or nil
            if not curdir then break end
        end

        local files, folders = {}, {}

        if curdir then
            for k, value in pairs(curdir) do
                if istable(value) then
                    folders[#folders + 1] = k
                else
                    files[#files + 1] = value
                end
            end

            table.sort(folders)

            table.sort(files, function(a, b)
                if isLinux then return a > b end
                return a < b
            end)
        end

        if self.FindCache then
            self.FindCache[key] = { files = files, folders = folders }
        end

        return ShallowCopyArray(files), ShallowCopyArray(folders)
    end

    function Bundle:DeepFind(...)
        local files, dirs = self:Find(...)

        if files[1] == nil and dirs[1] == nil then
            files, dirs = self:Find("gamemodes", engine.ActiveGamemode(), "entities", ...)
        end

        return files, dirs
    end

    ------------------------------------------------------------------------
    -- include() & file path resolution (supports lua/ + gamemode entities/)
    ------------------------------------------------------------------------

    local function ResolveGameLuaBody(path)
        if not isstring(path) or path == "" then return nil, nil end

        local clean = CanonicalizePath(path)
        if clean == "" then return nil, nil end

        local noLua = string_gsub(clean, "^lua/", "")
        local body = file_Read(noLua, "LUA")
        if body then
            return "lua/" .. noLua, body
        end

        local tryLua = "lua/" .. noLua
        body = file_Read(tryLua, "GAME")
        if body then return tryLua, body end

        body = file_Read(clean, "GAME")
        if body then return clean, body end

        local gmPath = "gamemodes/" .. tostring(engine.ActiveGamemode() or "") .. "/entities/" .. noLua
        body = file_Read(gmPath, "GAME")
        if body then return gmPath, body end

        return nil, nil
    end

    function Bundle:TryResolveFromCaller(callerPath, cleanTarget)
        if not isstring(callerPath) or callerPath == "" then return nil end

        local dir = string_match(callerPath, "^.*/") or ""
        if dir ~= "" then
            local candidate = CanonicalizePath(dir .. cleanTarget)
            if candidate ~= "" and ResolveGameLuaBody(candidate) then
                return candidate
            end
        end

        local lowDir = string_lower(dir)
        if lowDir == "autorun/client/" or lowDir == "autorun/server/" then
            local candidate = CanonicalizePath("autorun/" .. cleanTarget)
            if candidate ~= "" and ResolveGameLuaBody(candidate) then
                return candidate
            end
        end

        return nil
    end

    function Bundle:GetAbsolutePath(path)
        if not isstring(path) then return path end

        local cleanTarget = CanonicalizePath(path)
        if cleanTarget == "" then return path end

        -- 1. Check active bundle IncludeStack first (deterministic relative resolution)
        local stack = self.IncludeStack
        if stack then
            for i = #stack, 1, -1 do
                local hit = self:TryResolveFromCaller(stack[i], cleanTarget)
                if hit then return hit end
            end
        end

        -- 2. Fallback to Lua call stack (for hooks/timers calling include later)
        for i = 2, 16 do
            local callst = debug.getinfo(i, "S")
            if not callst then break end

            local source = string_gsub(callst.source or "", "\\", "/")
            if not string_find(string_lower(source), "hotloader/", 1, true) then
                local _, endpos = string_find(source, "lua/", 1, true)
                if not endpos then
                    _, endpos = string_find(source, "entities/", 1, true)
                end

                if endpos then
                    local relCaller = CleanRelLuaPath(string_sub(source, endpos + 1))
                    local hit = self:TryResolveFromCaller(relCaller, cleanTarget)
                    if hit then return hit end
                end
            end
        end

        -- 3. Fallback to root lua/ relative path (e.g. "ulib/shared/defines.lua")
        return cleanTarget
    end

    ------------------------------------------------------------------------
    -- Compiling + running files (with ULib hook-script interception)
    ------------------------------------------------------------------------

    function Bundle:CompileChunk(relpath)
        local resolvedPath, body = ResolveGameLuaBody(relpath)

        if not body then
            local disp = string_gsub(CleanRelLuaPath(relpath), "^lua/", "")
            self:Error("attempted to compile a missing file: lua/" .. tostring(disp))
            return nil
        end

        local fn = CompileString(body, resolvedPath, false)

        if not isfunction(fn) then
            self:Error("syntax error while compiling " .. resolvedPath .. ": " .. tostring(fn))
            return nil
        end

        return setfenv(fn, self.Environment)
    end

    function Bundle:ExecuteCompiled(fn, relpath)
        self:MarkExecutedFile(relpath)

        local stack = self.IncludeStack
        if not stack then
            stack = {}
            self.IncludeStack = stack
        end

        local pushed = string_gsub(CanonicalizePath(relpath), "^lua/", "")
        stack[#stack + 1] = pushed

        local results
        if TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.IsHookScript(relpath) then
            results = { pcall(TBH.Compat.ULib.ExecuteHookScript, self, fn, relpath) }
            stack[#stack] = nil

            if not results[1] then
                self:Error(tostring(results[2]))
                return
            end

            return unpack(results, 2)
        end

        results = { pcall(fn) }
        stack[#stack] = nil

        if not results[1] then
            self:Error(tostring(results[2]))
            return
        end

        return unpack(results, 2)
    end

    function Bundle:InitializeFile(relpath)
        local fn = self:CompileChunk(relpath)
        if not fn then return end
        return self:ExecuteCompiled(fn, relpath)
    end

    function Bundle:Include(path)
        local abs = self:GetAbsolutePath(path)
        local compiled = self:CompileChunk(abs)
        if not compiled then return end

        return self:ExecuteCompiled(compiled, abs)
    end

    function Bundle:CompileFileSandboxed(path)
        local fn = self:CompileChunk(self:GetAbsolutePath(path))
        if fn then return fn end
    end

    function Bundle:AddCSLuaFileSandboxed(path)
        if not SERVER or not isfunction(_G.AddCSLuaFile) then return end

        local absolute

        if path == nil then
            local stack = self.IncludeStack
            if stack and #stack > 0 then
                absolute = stack[#stack]
            else
                for i = 2, 16 do
                    local info = debug.getinfo(i, "S")
                    if not info then break end

                    local src = string_gsub(info.source or "", "\\", "/")
                    if not string_find(string_lower(src), "hotloader/", 1, true) then
                        local _, endpos = string_find(src, "lua/", 1, true)
                        if endpos then
                            local rel = CleanRelLuaPath(string_sub(src, endpos + 1))
                            if ResolveGameLuaBody(rel) then
                                absolute = rel
                                break
                            end
                        end
                    end
                end
            end
        else
            absolute = self:GetAbsolutePath(path)
        end

        if isstring(absolute) and absolute ~= "" then
            absolute = string_gsub(absolute, "^lua/", "")
            local ok, err = pcall(_G.AddCSLuaFile, absolute)
            if not ok then
                self:Error("AddCSLuaFile('" .. tostring(absolute) .. "') failed: " .. tostring(err))
            end
        end
    end

    ------------------------------------------------------------------------
    -- Error & console collection
    ------------------------------------------------------------------------

    function Bundle:Error(msg)
        msg = string_sub(tostring(msg), 1, 400)
        self.Errors[#self.Errors + 1] = msg
    end

    function Bundle:Message(msg)
        if SERVER then
            if game.IsDedicated() then
                MsgC(TBH.Colors.tag, "[Hotloader] ", TBH.Colors.textdim, msg .. "\n")
            end
        else
            if TBH.CVarLogs and TBH.CVarLogs:GetBool() then
                MsgC(TBH.Colors.tag, "[Hotloader] ", TBH.Colors.textdim, msg .. "\n")
            end
        end
    end

    function Bundle:GetStats()
        local hookCount = 0
        for _, tab in pairs(self.Hooks or {}) do
            hookCount = hookCount + table.Count(tab)
        end

        return {
            id = self.ID,
            wsid = self.WSID,
            name = self.Name,
            initDuration = self.InitDuration or 0,
            steps = self.DiagStepCount or 0,
            resumes = self.DiagResumes or 0,
            hooks = hookCount,
            timers = table.Count(self.Timers or {}),
            concommands = #(self.ConCommands or {}),
            nets = #(self.NetNames or {}),
            entities = #(self.RegisteredClasses.entities or {}),
            weapons = #(self.RegisteredClasses.weapons or {}),
            effects = #(self.RegisteredClasses.effects or {}),
            vgui = #(self.RegisteredClasses.vgui or {}),
            tools = #(self.RegisteredTools or {}),
            errors = #(self.Errors or {}),
            errorList = self.Errors or {},
            info = self.Information,
            isULib = self.IsULibAddon == true,
            isULX = self.IsULXAddon == true,
            unloaded = self.Unloaded == true,
        }
    end

    ------------------------------------------------------------------------
    -- ENT / SWEP / EFFECT / PANEL registration
    ------------------------------------------------------------------------

    local function CreateNewClass(classtype)
        local dat = ClassTypes[classtype]
        if not dat then return end

        local CLASS = {}
        if classtype == "weapons" then
            CLASS.Primary = {}
            CLASS.Secondary = {}
        end

        _G[dat.Global] = CLASS
        return dat.Global, dat.Table, dat.Count
    end

    local function RegisterNewClass(classtype, classname, tblname, basetable, registercount, bundle)
        local CLASS = _G[tblname]

        if SERVER and classtype == "entities" and TBH.CollisionGuardEnabled
            and istable(CLASS) and isfunction(CLASS.PhysicsCollide)
            and TBH.Compat and TBH.Compat.GuardCollide then
            CLASS.PhysicsCollide = TBH.Compat.GuardCollide(CLASS.PhysicsCollide)
        end

        if CLASS and table.Count(CLASS) >= registercount then
            if classtype == "vgui" then
                if not basetable.GetControlTable(classname) then
                    basetable.Register(classname, CLASS, CLASS.Base)
                end
            else
                if basetable.Register then
                    local ok = pcall(basetable.Register, CLASS, classname)
                    if not ok then
                        pcall(basetable.Register, classname, CLASS)
                    end

                    if not IsClientClassType(classtype) and basetable.Get then
                        if bundle and istable(bundle.PendingBaseClasses) then
                            bundle.PendingBaseClasses[#bundle.PendingBaseClasses + 1] = { basetable, classname }
                        else
                            timer.Simple(0.1, function()
                                pcall(function() baseclass.Set(classname, basetable.Get(classname)) end)
                            end)
                        end
                    end
                end
            end

            if bundle and istable(bundle.RegisteredClasses) then
                local listTbl = bundle.RegisteredClasses[classtype]
                if listTbl then
                    listTbl[#listTbl + 1] = classname
                end
            end
        end

        _G[tblname] = nil
    end

    function Bundle:ResolveBaseClasses()
        local pending = self.PendingBaseClasses
        self.PendingBaseClasses = nil

        if not istable(pending) or #pending == 0 then return end

        for _ = 1, 2 do
            for i = 1, #pending do
                local basetable, classname = pending[i][1], pending[i][2]
                pcall(function()
                    local tab = basetable.Get(classname)
                    if tab then baseclass.Set(classname, tab) end
                end)
            end
        end
    end

    function Bundle:ClearEnvGlobal(name)
        if istable(self.Environment) then
            rawset(self.Environment, name, nil)
        end
    end

    ------------------------------------------------------------------------
    -- Toolgun STOOL registration
    ------------------------------------------------------------------------

    TBH.ToolTemplates = TBH.ToolTemplates or {}
    TBH.ToolPushed = TBH.ToolPushed or setmetatable({}, { __mode = "k" })

    local function PushToolToToolgun(toolname, TOOL, ply)
        if not IsValid(ply) then return end

        local toolgun = ply:GetWeapon("gmod_tool")
        if not IsValid(toolgun) or not istable(toolgun.Tool) then return end

        local pushed = TBH.ToolPushed[toolgun]
        if not pushed then
            pushed = {}
            TBH.ToolPushed[toolgun] = pushed
        end

        if pushed[toolname] == TOOL then return end

        local tool = table.Copy(TOOL)
        tool.SWEP = toolgun
        tool.Weapon = toolgun
        tool.Owner = ply

        if isfunction(tool.Init) then
            local okInit, errInit = pcall(tool.Init, tool)
            if not okInit then
                TBH.Verbose("tool '" .. tostring(toolname) .. "' Init() failed (tool kept): " .. tostring(errInit))
            end
        end

        toolgun.Tool[toolname] = tool
        pushed[toolname] = TOOL
    end

    function TBH.RepairToolguns()
        if next(TBH.ToolTemplates) == nil then return end

        local players = player.GetAll()
        for i = 1, #players do
            local ply = players[i]
            for toolname, TOOL in pairs(TBH.ToolTemplates) do
                pcall(PushToolToToolgun, toolname, TOOL, ply)
            end
        end

        if CLIENT then
            local cv = GetConVar("gmod_toolmode")
            if cv then pcall(TBH.PushToolConVars, cv:GetString()) end
        end
    end

    if CLIENT then
        TBH.ToolConVarsSent = TBH.ToolConVarsSent or {}

        function TBH.PushToolConVars(mode)
            if not isstring(mode) or TBH.ToolConVarsSent[mode] then return end

            local TOOL = TBH.ToolTemplates[mode]
            if not istable(TOOL) or not istable(TOOL.ClientConVar) then return end

            TBH.ToolConVarsSent[mode] = true

            local listTbl = {}
            for key in pairs(TOOL.ClientConVar) do
                local cv = GetConVar(mode .. "_" .. key)
                if cv then
                    listTbl[#listTbl + 1] = { name = cv:GetName(), val = cv:GetString() }
                end
            end

            for i = 1, #listTbl do
                local e = listTbl[i]
                timer.Simple(i * 0.03, function()
                    RunConsoleCommand(e.name, e.val .. " ")
                    timer.Simple(0.06, function()
                        RunConsoleCommand(e.name, e.val)
                    end)
                end)
            end
        end

        cvars.AddChangeCallback("gmod_toolmode", function(_, _, new)
            TBH.PushToolConVars(new)
        end, "TBH.ToolConVars")
    end

    function Bundle:InitializeTools()
        local GM = gmod.GetGamemode()
        if not GM or not GM.IsSandboxDerived then return end

        local tools = self:DeepFind("lua", "weapons", "gmod_tool", "stools")
        if #tools == 0 then return end

        local toolSWEP = weapons.GetStored("gmod_tool")
        if not toolSWEP then
            self:Error("tools: gmod_tool is not registered, cannot add stools")
            return
        end

        toolSWEP.Tool = toolSWEP.Tool or {}

        local ToolObj
        local axisTool = toolSWEP.Tool.axis
        if istable(axisTool) then
            ToolObj = getmetatable(axisTool)
        end

        if not (istable(ToolObj) and isfunction(ToolObj.Create)) then
            ToolObj = nil
            if istable(_G.ToolObj) and isfunction(_G.ToolObj.Create) then
                ToolObj = _G.ToolObj
            else
                for _, t in pairs(toolSWEP.Tool) do
                    local mt = istable(t) and getmetatable(t)
                    if istable(mt) and isfunction(mt.Create) then
                        ToolObj = mt
                        break
                    end
                end
            end
        end

        if not ToolObj then
            self:Error("tools: could not find ToolObj class, stools skipped")
            return
        end

        local oldSWEP, oldTOOL, oldToolObj = _G.SWEP, _G.TOOL, _G.ToolObj
        local registered = {}

        _G.SWEP = toolSWEP
        _G.ToolObj = ToolObj

        for i = 1, #tools do
            local filename = tools[i]
            local toolname = string_sub(filename, 1, -5)

            local okTool, errTool = pcall(function()
                self:ClearEnvGlobal("TOOL")
                self:ClearEnvGlobal("SWEP")
                self:ClearEnvGlobal("ToolObj")

                local before = {}
                for k, v in pairs(toolSWEP.Tool) do before[k] = v end

                local TOOL = ToolObj:Create()
                TOOL.Mode = toolname

                _G.TOOL = TOOL
                self:InitializeFile("weapons/gmod_tool/stools/" .. filename)

                local selfRegistered = false
                for k, v in pairs(toolSWEP.Tool) do
                    if before[k] ~= v and istable(v) then
                        selfRegistered = true
                        TBH.ToolTemplates[k] = v
                        registered[#registered + 1] = k
                    end
                end

                local final = _G.TOOL
                if istable(final) and not (selfRegistered and (final == TOOL)) then
                    if final.Mode == nil then final.Mode = toolname end

                    local okCV, errCV = pcall(function() final:CreateConVars() end)
                    if not okCV then
                        self:Error("stool '" .. toolname .. "' CreateConVars failed: " .. tostring(errCV))
                    end

                    toolSWEP.Tool[final.Mode] = final
                    TBH.ToolTemplates[final.Mode] = final
                    registered[#registered + 1] = final.Mode
                end
            end)

            if not okTool then
                self:Error("stool '" .. toolname .. "' failed to load: " .. tostring(errTool))
            end

            _G.TOOL = nil
            self:ClearEnvGlobal("TOOL")
        end

        _G.SWEP = oldSWEP
        _G.TOOL = oldTOOL
        _G.ToolObj = oldToolObj or ToolObj
        self:ClearEnvGlobal("TOOL")
        self:ClearEnvGlobal("SWEP")
        self:ClearEnvGlobal("ToolObj")

        TBH.LoadedTools = TBH.LoadedTools or {}
        for i = 1, #registered do
            TBH.LoadedTools[registered[i]] = true
        end

        self.RegisteredTools = registered

        TBH.RepairToolguns()

        if not timer.Exists("TBH.ToolRepair") then
            timer.Create("TBH.ToolRepair", 2, 0, function()
                TBH.RepairToolguns()
            end)
        end
    end

    ------------------------------------------------------------------------
    -- Soft unload + class/registration purge
    ------------------------------------------------------------------------

    local function FindRegistry(getter, class)
        if not (debug and debug.getupvalue and isfunction(getter)) then return nil end

        for i = 1, 40 do
            local name, val = debug.getupvalue(getter, i)
            if name == nil then break end
            if istable(val) and rawget(val, class) ~= nil then return val end
        end
    end

    function Bundle:PurgeRegistrations()
        local removed = { lists = 0, tools = 0, classes = 0 }

        for _, e in ipairs(self.ListKeys or {}) do
            local ok = false
            if isfunction(list.RemoveEntry) then ok = pcall(list.RemoveEntry, e[1], e[2]) end

            local okHand = pcall(function()
                local tab = list.GetForEdit(e[1])
                if tab[e[2]] ~= nil then tab[e[2]] = nil ok = true end
            end)

            if ok or okHand then removed.lists = removed.lists + 1 end
        end

        for _, e in ipairs(self.ListValues or {}) do
            pcall(function()
                local tab = list.GetForEdit(e[1])
                for i = #tab, 1, -1 do
                    if tab[i] == e[2] then table.remove(tab, i) removed.lists = removed.lists + 1 end
                end
            end)
        end

        local function OtherBundleOwns(fieldSet, key)
            for _, other in pairs(TBH.Bundles or {}) do
                if other ~= self and istable(other) and not other.Unloaded then
                    local set = other[fieldSet]
                    if istable(set) and set[key] then return true end
                end
            end
            return false
        end

        for _, name in ipairs(self.ConCommands or {}) do
            local low = string_lower(name)
            if not OtherBundleOwns("ConCommandSet", low) then
                pcall(concommand.Remove, name)
            end
        end

        for _, name in ipairs(self.NetNames or {}) do
            local low = string_lower(name)
            if istable(net.Receivers) and not OtherBundleOwns("NetNameSet", low) then
                net.Receivers[low] = nil
            end
        end

        for _, c in ipairs(self.CVarCallbacks or {}) do
            if c[2] ~= nil then pcall(cvars.RemoveChangeCallback, c[1], c[2]) end
        end

        for _, name in ipairs(self.PropertyNames or {}) do
            if properties and istable(properties.List) then properties.List[name] = nil end
        end

        local toolSWEP = weapons.GetStored("gmod_tool")

        for _, mode in ipairs(self.RegisteredTools or {}) do
            if TBH.ToolTemplates then TBH.ToolTemplates[mode] = nil end
            if TBH.LoadedTools then TBH.LoadedTools[mode] = nil end
            if TBH.ToolConVarsSent then TBH.ToolConVarsSent[mode] = nil end

            if toolSWEP and istable(toolSWEP.Tool) and toolSWEP.Tool[mode] ~= nil then
                toolSWEP.Tool[mode] = nil
                removed.tools = removed.tools + 1
            end

            for _, ply in ipairs(player.GetAll()) do
                local toolgun = ply:GetWeapon("gmod_tool")
                if IsValid(toolgun) and istable(toolgun.Tool) then
                    toolgun.Tool[mode] = nil
                    local pushed = TBH.ToolPushed and TBH.ToolPushed[toolgun]
                    if pushed then pushed[mode] = nil end
                end
            end
        end

        if CLIENT and #(self.RegisteredTools or {}) > 0 then
            local cv = GetConVar("gmod_toolmode")
            if cv then
                for _, mode in ipairs(self.RegisteredTools) do
                    if cv:GetString() == mode then
                        RunConsoleCommand("gmod_toolmode", "weld")
                        break
                    end
                end
            end
        end

        local function DropClasses(classes, getter)
            for i = 1, #classes do
                local class = classes[i]
                local registry = FindRegistry(getter, class)
                if registry then
                    registry[class] = nil
                    removed.classes = removed.classes + 1
                end
                if baseclass and baseclass.Set then pcall(baseclass.Set, class, nil) end
            end
        end

        DropClasses(self.RegisteredClasses.entities or {}, scripted_ents.GetStored)
        DropClasses(self.RegisteredClasses.weapons or {}, weapons.GetStored)

        return removed
    end

    function Bundle:Unload(removeEntities)
        if self.Unloaded then return end
        self.Unloaded = true
        self.InitFinished = true
        self.HeldTimers, self.HeldByName = {}, {}

        self.PumpAlive = false
        self.InitActive = false

        local h = _G.hook
        for key, gid in pairs(self.HookGIDs) do
            local event = string_match(key, "^(.-)\1")
            if event and h and isfunction(h.Remove) then
                h.Remove(event, gid)
            end
        end

        self.HookGIDs = {}
        self.Hooks = {}
        self.HookPriorities = {}
        self.RegisteredHookFns = {}

        for _, gid in pairs(self.Timers) do
            timer.Remove(gid)
        end

        self.Timers = {}

        local entityClasses = self.RegisteredClasses.entities or {}
        local weaponClasses = self.RegisteredClasses.weapons or {}

        for i = 1, #entityClasses do
            pcall(function()
                list.RemoveEntry("SpawnableEntities", entityClasses[i])
                list.RemoveEntry("SpawnableSent", entityClasses[i])
            end)
        end

        for i = 1, #weaponClasses do
            pcall(function()
                list.RemoveEntry("Weapon", weaponClasses[i])
                list.RemoveEntry("SpawnableWeapons", weaponClasses[i])
            end)
        end

        if SERVER and removeEntities then
            for i = 1, #entityClasses do
                local classname = entityClasses[i]
                for _, ent in ipairs(ents.FindByClass(classname)) do
                    if IsValid(ent) then ent:Remove() end
                end
            end

            for i = 1, #weaponClasses do
                local classname = weaponClasses[i]
                for _, ply in ipairs(player.GetAll()) do
                    local wep = ply:GetWeapon(classname)
                    if IsValid(wep) then ply:StripWeapon(classname) end
                end
            end
        end

        local okPurge, purged = pcall(self.PurgeRegistrations, self)
        if okPurge then
            TBH.Verbose(string.format("[%s] unload purged %d list entries, %d tools, %d classes",
                tostring(self.Name), purged.lists, purged.tools, purged.classes))
        else
            TBH.LogError("unload purge failed for " .. tostring(self.Name) .. ": " .. tostring(purged))
        end

        TBH.Bundles[self.ID] = nil

        if CLIENT then
            TBH.QueueSpawnMenuRefresh(1)
        end

        hook.Run("TBH.BundleUnloaded", self)
    end

    ------------------------------------------------------------------------
    -- Staged coroutine initialization
    ------------------------------------------------------------------------

    function Bundle:BuildInitUnits()
        local units = {}

        local function AddAutorunFolder(...)
            local filelist = self:Find("lua", ...)
            local prefix = table_concat({ ... }, "/")

            for i = 1, #filelist do
                units[#units + 1] = function()
                    self:InitializeFile(prefix .. "/" .. filelist[i])
                end
            end
        end

        AddAutorunFolder("autorun")

        if SERVER then
            AddAutorunFolder("autorun", "server")
        else
            AddAutorunFolder("autorun", "client")
        end

        -- ULib & ULX module discovery (runs ulib/modules/* and standalone ulx/modules/*)
        if TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.AppendModuleUnits then
            TBH.Compat.ULib.AppendModuleUnits(self, units)
        end

        local function AddClassUnits(classtype)
            local dat = ClassTypes[classtype]
            if not dat then return end

            local files, dirs = self:DeepFind("lua", classtype)

            for i = 1, #files do
                local filename = files[i]
                local classname = string_sub(filename, 1, -5)

                units[#units + 1] = function()
                    self:ClearEnvGlobal(dat.Global)
                    local tblname, basetable, registercount = CreateNewClass(classtype)

                    _G[tblname].Folder = classtype .. "/" .. classname
                    self:InitializeFile(classtype .. "/" .. filename)

                    RegisterNewClass(classtype, classname, tblname, basetable, registercount, self)
                end
            end

            for i = 1, #dirs do
                local classname = dirs[i]

                if classtype ~= "weapons" or classname ~= "gmod_tool" then
                    units[#units + 1] = function()
                        local classfiles = self:DeepFind("lua", classtype, classname)
                        self:ClearEnvGlobal(dat.Global)
                        local tblname, basetable, registercount = CreateNewClass(classtype)

                        _G[tblname].Folder = classtype .. "/" .. classname

                        for j = 1, #classfiles do
                            local filename = classfiles[j]
                            local path = classtype .. "/" .. classname .. "/" .. filename

                            if filename == "init.lua" and (SERVER or IsClientClassType(classtype)) then
                                self:InitializeFile(path)
                            elseif filename == "cl_init.lua" and CLIENT then
                                self:InitializeFile(path)
                            elseif filename == "shared.lua" then
                                self:InitializeFile(path)
                            end
                        end

                        RegisterNewClass(classtype, classname, tblname, basetable, registercount, self)
                    end
                end
            end
        end

        AddClassUnits("vgui")
        AddClassUnits("weapons")

        units[#units + 1] = function()
            self:InitializeTools()
        end

        AddClassUnits("entities")
        AddClassUnits("effects")

        units[#units + 1] = function() self:CallHooks("PreGamemodeLoaded") end
        units[#units + 1] = function() self:CallHooks("OnGamemodeLoaded") end
        units[#units + 1] = function() self:CallHooks("PostGamemodeLoaded") end
        units[#units + 1] = function() self:CallHooks("Initialize") end
        units[#units + 1] = function() self.InitPostEntity = true end
        units[#units + 1] = function() self:CallHooks("InitPostEntity") end

        if SERVER then
            units[#units + 1] = function()
                local authedCallbacks = self.Hooks.PlayerAuthed
                if authedCallbacks and not table.IsEmpty(authedCallbacks) then
                    for _, ply in ipairs(player.GetAll()) do
                        if IsValid(ply) then
                            self:CallHooks("PlayerAuthed", ply, ply:SteamID(), tostring(ply:UniqueID()))
                        end
                    end
                end

                local callbacks = self.Hooks.PlayerInitialSpawn
                if callbacks and not table.IsEmpty(callbacks) then
                    for _, ply in ipairs(player.GetAll()) do
                        if IsValid(ply) then
                            self:CallHooks("PlayerInitialSpawn", ply, false)
                        end
                    end
                end
            end
        end

        return units
    end

    function Bundle:Initialize(onComplete)
        if self.InitStarted then return end
        self.InitStarted = true

        self.InitStartTime = SysTime()
        self.PumpAlive = true

        if TBH.Compat and TBH.Compat.DetectVehicleFamilies then
            self.VehicleFamilies = TBH.Compat.DetectVehicleFamilies(self)
        end
        if TBH.Compat and TBH.Compat.DetectWeaponFamily then
            self.IsWeaponFamily = TBH.Compat.DetectWeaponFamily(self)
            if SERVER and self.IsWeaponFamily and TBH.Compat.InstallCollisionGuard then
                TBH.CollisionGuardEnabled = true
                TBH.Compat.InstallCollisionGuard()
            end
        end
        if TBH.Compat and TBH.Compat.Addons and TBH.Compat.Addons.PreInit then
            pcall(TBH.Compat.Addons.PreInit, self)
        end
        if SERVER and TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.MarkClientsPending then
            if TBH.Compat.ULib.IsULibBundle(self) then self.IsULibAddon = true end
            if TBH.Compat.ULib.IsULXBundle(self) then self.IsULXAddon = true end
            pcall(TBH.Compat.ULib.MarkClientsPending, self)
        end

        local savedENT, savedSWEP, savedPANEL, savedEFFECT =
            _G.ENT, _G.SWEP, _G.PANEL, _G.EFFECT

        local units = self:BuildInitUnits()
        self.DiagStepCount = #units

        TBH.Diag("[" .. self.Name .. "] init starting: " .. #units .. " steps (frame-spread, " ..
            string.format("%.0f", (SERVER and 0.010 or 0.008) * 1000) .. "ms budget/frame)")

        self:Message("[" .. self.Name .. "] initializing (" .. (SERVER and "server" or "client") .. ", " .. #units .. " steps)...")

        local co = coroutine.create(function()
            for i = 1, #units do
                self.InitActive = true
                local ok, err = pcall(units[i])
                self.InitActive = false
                if not ok then
                    self:Error("init step failed: " .. tostring(err))
                    TBH.Diag("[" .. self.Name .. "] init step #" .. i .. " ERRORED: " .. string_sub(tostring(err), 1, 200))
                end
                coroutine.yield(true)
            end
        end)

        local budget = SERVER and 0.010 or 0.008
        local resumeCount = 0

        local function Pump()
            if not self.PumpAlive then return end

            local t0 = SysTime()
            local done = (coroutine.status(co) == "dead")

            while not done and (SysTime() - t0) < budget do
                local tUnit = SysTime()
                local ok, err = coroutine.resume(co)
                resumeCount = resumeCount + 1

                if ok and (SysTime() - tUnit) > 0.25 then
                    TBH.Diag("[" .. self.Name .. "] SLOW init step #" .. resumeCount .. " took " ..
                        string.format("%.3f", SysTime() - tUnit) .. "s")
                end

                if not ok then
                    self:Error("initialization crashed: " .. tostring(err))
                    TBH.Diag("[" .. self.Name .. "] init pump CRASHED: " .. string_sub(tostring(err), 1, 200))
                    done = true
                    break
                end

                done = (coroutine.status(co) == "dead")
            end

            if done then
                self.PumpAlive = false
                self.DiagResumes = resumeCount
                self:FinishInitialize(savedENT, savedSWEP, savedPANEL, savedEFFECT, onComplete)
            else
                timer.Simple(0, Pump)
            end
        end

        Pump()
    end

    function Bundle:FinishInitialize(savedENT, savedSWEP, savedPANEL, savedEFFECT, onComplete)
        self.InitActive = false
        self.InitPostEntity = true
        self.InitFinished = true

        local held = self.HeldTimers or {}
        self.HeldTimers, self.HeldByName = {}, {}
        for i = 1, #held do
            local h = held[i]
            if isfunction(h) then
                pcall(h)
            elseif istable(h) and not h.cancelled then
                pcall(h.start)
            end
        end

        self:ResolveBaseClasses()

        if #(self.VehicleFamilies or {}) > 0 and TBH.Compat and TBH.Compat.CheckVehicleBases then
            timer.Simple(1, function()
                if self.Unloaded then return end

                if weapons and isfunction(weapons.OnLoaded) then pcall(weapons.OnLoaded) end
                if scripted_ents and isfunction(scripted_ents.OnLoaded) then pcall(scripted_ents.OnLoaded) end

                pcall(TBH.Compat.CheckVehicleBases, self)

                if CLIENT then TBH.QueueSpawnMenuRefresh(2) end
            end)
        end

        if self.IsWeaponFamily then
            timer.Simple(0.5, function()
                if self.Unloaded then return end
                if weapons and isfunction(weapons.OnLoaded) then pcall(weapons.OnLoaded) end
                if scripted_ents and isfunction(scripted_ents.OnLoaded) then pcall(scripted_ents.OnLoaded) end
            end)
        end

        if TBH.Compat and TBH.Compat.ULib and TBH.Compat.ULib.PostInit then
            pcall(TBH.Compat.ULib.PostInit, self)
        end
        if TBH.Compat and TBH.Compat.Addons and TBH.Compat.Addons.PostInit then
            pcall(TBH.Compat.Addons.PostInit, self)
        end

        _G.ENT = savedENT
        _G.SWEP = savedSWEP
        _G.PANEL = savedPANEL
        _G.EFFECT = savedEFFECT

        if SERVER then
            if navmesh and navmesh.IsLoaded and not navmesh.IsLoaded() and self.LoadMapNav then
                navmesh.Load()
            end
        end

        local hookcount = 0
        for _, tab in pairs(self.Hooks) do
            hookcount = hookcount + table.Count(tab)
        end

        local elapsed = math.Round(SysTime() - (self.InitStartTime or SysTime()), 3)
        self.InitDuration = elapsed
        self.HookCount = hookcount

        TBH.Diag(string.format("[%s] init COMPLETE: %d steps, %d resumes, %d lua error(s), %.3fs total",
            tostring(self.Name), self.DiagStepCount or 0, self.DiagResumes or 0, #self.Errors, elapsed))

        self:Message(string.format(
            "[%s] initialized in %s seconds - %d hooks, %d lua files, %d models, %d materials, %d sounds",
            self.Name, tostring(elapsed), hookcount,
            self.Information.lua, self.Information.models,
            self.Information.materials, self.Information.sound
        ))

        hook.Run("TBH.BundleInitialized", self)
        TBH.Verbose("Bundle '" .. tostring(self.Name) .. "' (wsid " .. tostring(self.WSID) .. ") initialized: " ..
            tostring(self.Information.lua) .. " lua files, " .. tostring(self.Information.models) .. " models, " ..
            tostring(self.Information.materials) .. " materials, " .. tostring(self.Information.sound) .. " sounds")

        if isfunction(onComplete) then
            local ok, err = pcall(onComplete, self)
            if not ok then
                TBH.LogError("Bundle completion callback failed: " .. tostring(err))
            end
        end

        timer.Simple(1, function()
            if CLIENT then
                TBH.QueueSpawnMenuRefresh(3)
            end

            if self.Errors[1] ~= nil then
                local realm = SERVER and "SERVER" or "CLIENT"
                local errors = table_concat(self.Errors, "\n")

                MsgC(TBH.Colors.warn, "\n[Hotloader] " .. realm .. " errors while hotloading '" .. self.Name .. "':\n")
                MsgC(TBH.Colors.textdim, string_sub(errors, 1, 4000) .. "\n\n")

                hook.Run("TBH.BundleErrored", self, self.Errors)
            end
        end)
    end
end

-- Shared bundle statistics command: hotloader_stats [wsid]
concommand.Add("hotloader_stats", function(ply, cmd, args)
    if SERVER and IsValid(ply) and not ply:IsAdmin() then return end

    local filterWsid = TBH.ExtractWSID(args and args[1] or "")
    local realm = SERVER and "SERVER" or "CLIENT"
    local shown = 0

    TBH.Msg("=== Bundle Profiler Stats (" .. realm .. ") ===")
    for _, b in pairs(TBH.Bundles or {}) do
        if istable(b) and (not filterWsid or b.WSID == filterWsid) then
            local st = b:GetStats()
            shown = shown + 1
            TBH.Msg(string.format("  [%s] %s | %.3fs | hooks:%d timers:%d ent:%d wep:%d tool:%d cmd:%d net:%d err:%d%s",
                tostring(st.wsid or ("#" .. st.id)), tostring(st.name), st.initDuration,
                st.hooks, st.timers, st.entities, st.weapons, st.tools,
                st.concommands, st.nets, st.errors,
                (st.isULib and " [ULib]" or "") .. (st.isULX and " [ULX]" or "")))
        end
    end

    if shown == 0 then
        TBH.Msg("  (no matching active bundles)")
    end
end)
