-- Extended addon compatibility safeguards:
--   * Particle (.pcf) precache registration
--   * Weapon attachment base auto-reload (TFA / ArcCW / ARC9 / CW 2.0)
--   * NPC/NextBot framework checks (VJ Base / DrGBase)
--   * Wiremod & StarfallEx module/tool post-init refresh
--   * Generic SWEP/ENT baseclass inheritance refresh & compat diagnostics

TBH.Compat = TBH.Compat or {}

local AddonsCompat = TBH.Compat.Addons or {
    State = {
        precachedPCFs = {},
        detected = {},
    },
}
TBH.Compat.Addons = AddonsCompat

local string_find  = string.find
local string_lower = string.lower
local string_sub   = string.sub

local function PrecacheBundleParticles(bundle)
    if not (game and isfunction(game.AddParticles)) then return 0 end

    local files = bundle.FlatFiles or {}
    local count = 0

    for i = 1, #files do
        local f = files[i]
        local low = string_lower(tostring(f))
        if string_sub(low, 1, 10) == "particles/" and string_sub(low, -4) == ".pcf" then
            if not AddonsCompat.State.precachedPCFs[low] then
                AddonsCompat.State.precachedPCFs[low] = true
                local ok = pcall(game.AddParticles, f)
                if ok then count = count + 1 end
            end
        end
    end

    if count > 0 then
        TBH.Diag("[" .. tostring(bundle.Name) .. "] precached " .. count .. " particle file(s)")
    end

    return count
end

function AddonsCompat.InspectBundle(bundle)
    if not istable(bundle) then return {} end

    local files = bundle.FlatFiles or {}
    local flags = {}

    for i = 1, #files do
        local f = string_lower(tostring(files[i]))
        if string_sub(f, 1, 12) == "lua/tfa/att/" then
            flags.tfaAtt = true
        elseif string_sub(f, 1, 30) == "lua/arccw/shared/attachments/" then
            flags.arccwAtt = true
        elseif string_sub(f, 1, 29) == "lua/arc9/common/attachments" then
            flags.arc9Att = true
        elseif string_sub(f, 1, 26) == "lua/cw/shared/attachments/" then
            flags.cw2Att = true
        elseif string_sub(f, 1, 9) == "lua/wire/" or string_find(f, "gmod_wire_", 1, true) then
            flags.wiremod = true
        elseif string_sub(f, 1, 13) == "lua/starfall/" then
            flags.starfall = true
        elseif string_find(f, "autorun/vj_", 1, true) or string_find(f, "entities/npc_vj_", 1, true) then
            flags.vjBase = true
        elseif string_sub(f, 1, 12) == "lua/drgbase/" or string_find(f, "entities/drg_", 1, true) then
            flags.drgBase = true
        elseif string_sub(f, 1, 9) == "lua/pac3/"
            or f == "lua/autorun/pac_core_init.lua"
            or f == "lua/autorun/pac_init.lua"
            or f == "lua/autorun/pac_editor_init.lua" then
            flags.pac3 = true
        elseif string_sub(f, 1, 19) == "lua/darkrp_modules/" or string_sub(f, 1, 23) == "lua/darkrp_customthings/" then
            flags.darkrpMod = true
        elseif string_sub(f, 1, 11) == "lua/vmanip/" then
            flags.vmanip = true
        end
    end

    bundle.CompatFlags = flags
    AddonsCompat.State.detected[bundle.ID] = { name = bundle.Name, flags = flags }
    return flags
end

function AddonsCompat.PreInit(bundle)
    if not istable(bundle) then return end
    local flags = AddonsCompat.InspectBundle(bundle)
    if flags.pac3 then
        bundle.AllowRealEntities = true
    end
    PrecacheBundleParticles(bundle)
end

local function WarnMissingBase(bundle, msg)
    if CLIENT then
        TBH.NotifyLocally(msg, 3, 10)
    else
        TBH.Msg(msg, TBH.Colors.warn)
    end
    TBH.Diag("[" .. tostring(bundle.Name) .. "] compat notice: " .. msg)
end

function AddonsCompat.PostInit(bundle)
    if not istable(bundle) or bundle.Unloaded then return end

    local flags = bundle.CompatFlags or AddonsCompat.InspectBundle(bundle)

    -- 1. TFA attachment reload if base is present
    if flags.tfaAtt then
        if istable(_G.TFA) then
            timer.Simple(0.25, function()
                if bundle.Unloaded then return end
                if isfunction(_G.TFA.LoadAttachments) then
                    pcall(_G.TFA.LoadAttachments)
                elseif isfunction(_G.TFAUpdateAttachments) then
                    pcall(_G.TFAUpdateAttachments)
                end
            end)
        end
    end

    -- 2. ArcCW attachment reload (or friendly hint if ArcCW base isn't loaded)
    if flags.arccwAtt then
        if istable(_G.ArcCW) and isfunction(_G.ArcCW.LoadAtts) then
            timer.Simple(0.25, function()
                if not bundle.Unloaded then pcall(_G.ArcCW.LoadAtts) end
            end)
        elseif not istable(_G.ArcCW) and not bundle:HasExecutedFile("autorun/arccw_autorun.lua") then
            WarnMissingBase(bundle, "\"" .. tostring(bundle.Name) .. "\" contains ArcCW attachments, but ArcCW Base is not loaded yet.")
        end
    end

    -- 3. ARC9 attachment reload (or friendly hint if ARC9 base isn't loaded)
    if flags.arc9Att then
        if istable(_G.ARC9) and isfunction(_G.ARC9.LoadAtts) then
            timer.Simple(0.25, function()
                if not bundle.Unloaded then pcall(_G.ARC9.LoadAtts) end
            end)
        elseif not istable(_G.ARC9) and not bundle:HasExecutedFile("autorun/arc9_autorun.lua") then
            WarnMissingBase(bundle, "\"" .. tostring(bundle.Name) .. "\" contains ARC9 attachments, but ARC9 Base is not loaded yet.")
        end
    end

    -- 4. CW 2.0 attachment reload
    if flags.cw2Att and istable(_G.CustomizableWeaponry) then
        timer.Simple(0.25, function()
            if bundle.Unloaded then return end
            if isfunction(_G.CustomizableWeaponry.loadAttachments) then
                pcall(_G.CustomizableWeaponry.loadAttachments, _G.CustomizableWeaponry)
            end
        end)
    end

    -- 5. VJ Base & DrGBase dependency checks for SNPC / NextBot packs
    if flags.vjBase and not istable(_G.VJ) and not _G.VJBASE_VERSION then
        WarnMissingBase(bundle, "\"" .. tostring(bundle.Name) .. "\" uses VJ Base, which isn't loaded yet. Hotload VJ Base first if NPCs fail to spawn.")
    end

    if flags.drgBase and not istable(_G.DrGBase) then
        WarnMissingBase(bundle, "\"" .. tostring(bundle.Name) .. "\" uses DrGBase, which isn't loaded yet. Hotload DrGBase first if NextBots fail to spawn.")
    end

    -- 6. DarkRP module notice if current gamemode is not DarkRP-derived
    if flags.darkrpMod and not istable(_G.DarkRP) then
        WarnMissingBase(bundle, "\"" .. tostring(bundle.Name) .. "\" contains DarkRP modules, but the active gamemode is not DarkRP.")
    end

    -- 7. Generic baseclass / weapon / SENT inheritance refresh for any bundle that registered classes
    local regEnts = #(bundle.RegisteredClasses and bundle.RegisteredClasses.entities or {})
    local regWeps = #(bundle.RegisteredClasses and bundle.RegisteredClasses.weapons or {})
    if (regEnts > 0 or regWeps > 0) and not bundle.IsWeaponFamily and #(bundle.VehicleFamilies or {}) == 0 then
        timer.Simple(0.4, function()
            if bundle.Unloaded then return end
            if regWeps > 0 and weapons and isfunction(weapons.OnLoaded) then pcall(weapons.OnLoaded) end
            if regEnts > 0 and scripted_ents and isfunction(scripted_ents.OnLoaded) then pcall(scripted_ents.OnLoaded) end
        end)
    end

    -- 8. Wiremod / Starfall toolgun refresh
    if (flags.wiremod or flags.starfall) and isfunction(TBH.RepairToolguns) then
        timer.Simple(0.5, function()
            if not bundle.Unloaded then pcall(TBH.RepairToolguns) end
        end)
    end

    -- 9. PAC3 mid-game hotload compatibility (client LocalPlayer + Initialized hook + editor/outfits sync)
    if flags.pac3 and istable(_G.pac) then
        if CLIENT then
            local function SyncPAC3Client()
                if bundle.Unloaded or not istable(_G.pac) then return false end
                local lp = _G.LocalPlayer and _G.LocalPlayer() or NULL
                if not IsValid(lp) then return false end

                _G.pac.LocalPlayer = lp
                if isfunction(lp.GetViewModel) then
                    local okVM, vm = pcall(lp.GetViewModel, lp)
                    if okVM then _G.pac.LocalViewModel = vm end
                end
                if isfunction(lp.GetHands) then
                    local okH, hands = pcall(lp.GetHands, lp)
                    if okH then _G.pac.LocalHands = hands end
                end

                if not _G.pac._tbhInitializedFired then
                    _G.pac._tbhInitializedFired = true
                    if isfunction(_G.pac.RemoveHook) then
                        pcall(_G.pac.RemoveHook, "OnEntityCreated", "init")
                    end
                    if isfunction(_G.pac.CallHook) then
                        _G.pac.in_initialize = true
                        pcall(_G.pac.CallHook, "Initialized")
                        _G.pac.in_initialize = nil
                    end
                end

                if isfunction(_G.pac.IsEnabled) and _G.pac.IsEnabled() and isfunction(_G.pac.EnableAddedHooks) then
                    pcall(_G.pac.EnableAddedHooks)
                end

                return true
            end

            if not SyncPAC3Client() then
                local hookId = "TBH.PAC3InitSync." .. tostring(bundle.ID)
                hook.Add("Think", hookId, function()
                    if bundle.Unloaded or SyncPAC3Client() then
                        hook.Remove("Think", hookId)
                    end
                end)
            end

            timer.Simple(0.6, function()
                if bundle.Unloaded or not istable(_G.pac) then return end
                SyncPAC3Client()
                pcall(RunConsoleCommand, "pac_request_outfits")
                if istable(_G.pace) and IsValid(_G.g_ContextMenu) and isfunction(_G.CreateContextMenu) then
                    pcall(_G.CreateContextMenu)
                end
            end)
        elseif SERVER then
            timer.Simple(0.4, function()
                if bundle.Unloaded or not istable(_G.pac) then return end
                if istable(_G.pace) and isfunction(_G.pace.RequestOutfits) then
                    for _, ply in ipairs(player.GetAll()) do
                        if IsValid(ply) then
                            pcall(_G.pace.RequestOutfits, ply)
                        end
                    end
                end
            end)
        end
    end
end

concommand.Add("hotloader_compat_status", function(ply)
    if SERVER and IsValid(ply) and not ply:IsSuperAdmin() then return end

    local realm = SERVER and "SERVER" or "CLIENT"
    TBH.Msg("=== Hotloader Addon Compatibility Status (" .. realm .. ") ===")
    TBH.Msg("  Precached .pcf particles: " .. table.Count(AddonsCompat.State.precachedPCFs))
    TBH.Msg("  Loaded frameworks: ULib=" .. tostring(istable(_G.ULib))
        .. " ULX=" .. tostring(istable(_G.ulx))
        .. " XGUI=" .. tostring(istable(_G.xgui))
        .. " CAMI=" .. tostring(istable(_G.CAMI))
        .. " Wire=" .. tostring(istable(_G.WireLib))
        .. " SF=" .. tostring(istable(_G.SF))
        .. " PAC3=" .. tostring(istable(_G.pac))
        .. " PAC3Editor=" .. tostring(istable(_G.pace))
        .. " VJ=" .. tostring(istable(_G.VJ) or _G.VJBASE_VERSION ~= nil)
        .. " TFA=" .. tostring(istable(_G.TFA))
        .. " ArcCW=" .. tostring(istable(_G.ArcCW))
        .. " ARC9=" .. tostring(istable(_G.ARC9)))

    for id, info in pairs(AddonsCompat.State.detected) do
        local active = {}
        for k, v in pairs(info.flags or {}) do
            if v then active[#active + 1] = k end
        end
        if #active > 0 then
            table.sort(active)
            TBH.Msg("  Bundle #" .. tostring(id) .. " (" .. tostring(info.name) .. "): " .. table.concat(active, ", "))
        end
    end
end)
