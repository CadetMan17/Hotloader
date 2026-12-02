-- Compatibility helpers for vehicle frameworks (LVS/LFS/Glide/simfphys)
-- and weapon bases (ARC9/ArcCW/M9K PhysicsCollide collision-rule guard).

TBH.Compat = TBH.Compat or {}

local string_find  = string.find
local string_lower = string.lower

local CollisionGuard = { depth = 0, installed = false }
local GuardEntityFuncs = { "SetCollisionGroup", "SetSolid", "SetSolidFlags", "SetNotSolid", "SetMoveType" }
local GuardPhysFuncs = { "EnableCollisions" }
local guardEntOrig, guardPhysOrig = {}, {}
local guardWrapped = setmetatable({}, { __mode = "k" })

local function GuardEnter()
    CollisionGuard.depth = CollisionGuard.depth + 1
    if CollisionGuard.depth > 1 then return end

    local E, P = FindMetaTable("Entity"), FindMetaTable("PhysObj")

    for i = 1, #GuardEntityFuncs do
        local name = GuardEntityFuncs[i]
        local orig = E and E[name]
        if isfunction(orig) then
            guardEntOrig[name] = orig
            E[name] = function(self, a, b, c)
                timer.Simple(0, function()
                    if IsValid(self) then orig(self, a, b, c) end
                end)
            end
        end
    end

    for i = 1, #GuardPhysFuncs do
        local name = GuardPhysFuncs[i]
        local orig = P and P[name]
        if isfunction(orig) then
            guardPhysOrig[name] = orig
            P[name] = function(self, a, b, c)
                timer.Simple(0, function()
                    if IsValid(self) then orig(self, a, b, c) end
                end)
            end
        end
    end
end

local function GuardLeave()
    CollisionGuard.depth = math.max(0, CollisionGuard.depth - 1)
    if CollisionGuard.depth > 0 then return end

    local E, P = FindMetaTable("Entity"), FindMetaTable("PhysObj")

    for name, orig in pairs(guardEntOrig) do
        if E then E[name] = orig end
    end
    for name, orig in pairs(guardPhysOrig) do
        if P then P[name] = orig end
    end

    guardEntOrig, guardPhysOrig = {}, {}
end

function TBH.Compat.GuardCollide(fn)
    if guardWrapped[fn] then return fn end

    local wrapper = function(...)
        GuardEnter()
        local r = { pcall(fn, ...) }
        GuardLeave()

        if not r[1] then error(r[2], 0) end
        return unpack(r, 2)
    end

    guardWrapped[wrapper] = true
    guardWrapped[fn] = true

    return wrapper
end

function TBH.Compat.InstallCollisionGuard()
    if CollisionGuard.installed or not SERVER then return end
    CollisionGuard.installed = true

    for _, metaName in ipairs({ "Entity", "PhysObj" }) do
        local M = FindMetaTable(metaName)
        local old = M and M.AddCallback

        if isfunction(old) then
            M.AddCallback = function(self, hookName, fn, ...)
                if hookName == "PhysicsCollide" and isfunction(fn) then
                    fn = TBH.Compat.GuardCollide(fn)
                end
                return old(self, hookName, fn, ...)
            end
        end
    end
end

local VehicleFamilies = {
    { name = "simfphys", paths = { "simfphys" }, names = { "simfphys" }, base = "gmod_sent_vehicle_fphysics_base" },
    { name = "LVS", paths = { "lua/lvs_framework", "lua/entities/lvs_" }, names = { "%f[%w]lvs%f[%W]" }, base = "lvs_base" },
    { name = "LFS", paths = { "lunasflightschool" }, names = { "%f[%w]lfs%f[%W]" }, base = "lunasflightschool_basescript" },
    { name = "Glide", paths = { "lua/glide/", "lua/entities/base_glide", "lua/entities/glide_" }, names = { "%f[%w]glide%f[%W]" }, base = "base_glide" },
}

function TBH.Compat.DetectWeaponFamily(bundle)
    local name = string_lower(bundle.Name or "")
    if string_find(name, "arc9", 1, true) or string_find(name, "arccw", 1, true) or string_find(name, "m9k", 1, true) then
        return true
    end

    local files = bundle.FlatFiles or {}
    for i = 1, #files do
        local f = string_lower(files[i])
        if string_find(f, "arc9", 1, true) or string_find(f, "arccw", 1, true)
            or string_find(f, "m9k", 1, true) or string_find(f, "bobs_", 1, true) then
            return true
        end
    end

    return false
end

function TBH.Compat.DetectVehicleFamilies(bundle)
    local found = {}
    local name = string_lower(bundle.Name or "")
    local files = bundle.FlatFiles or {}

    for _, fam in ipairs(VehicleFamilies) do
        local hit = false

        for _, pat in ipairs(fam.names) do
            if string_find(name, pat) then hit = true break end
        end

        if not hit then
            for i = 1, #files do
                local f = string_lower(files[i])
                for _, path in ipairs(fam.paths) do
                    if string_find(f, path, 1, true) then hit = true break end
                end
                if hit then break end
            end
        end

        if hit then found[#found + 1] = fam end
    end

    return found
end

function TBH.Compat.CheckVehicleBases(bundle)
    for _, fam in ipairs(bundle.VehicleFamilies or {}) do
        local have = (scripted_ents and scripted_ents.GetStored and scripted_ents.GetStored(fam.base))
            or (weapons and weapons.GetStored and weapons.GetStored(fam.base))

        if not have then
            local msg = "\"" .. tostring(bundle.Name) .. "\" looks like a " .. fam.name ..
                " addon but the " .. fam.name .. " base (" .. fam.base .. ") isn't loaded. Hotload the base addon first, then this one."

            if CLIENT then
                TBH.NotifyLocally(msg, 3, 12)
            else
                TBH.Msg(msg)
            end
        end
    end
end
