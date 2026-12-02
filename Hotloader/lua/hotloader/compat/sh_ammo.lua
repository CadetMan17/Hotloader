-- Runtime custom ammo types (NW2-backed counters + game/Player/Weapon/Entity detours).

do
    local REF_AMMO = "_hotloader_refammo_ammo"

    TBH.Detours = TBH.Detours or {}

    local function Detour(basetbl, key, detourName, func)
        local storeKey = detourName .. "." .. key
        local old = TBH.Detours[storeKey] or basetbl[key]

        if old then
            basetbl[key] = function(...)
                local retval = func(...)
                if retval ~= nil then
                    return retval
                end
                return old(...)
            end

            TBH.Detours[storeKey] = old
        end
    end

    if game.GetAmmoID(REF_AMMO) == -1 then
        game.AddAmmoType({ name = REF_AMMO })
    end

    timer.Simple(0.25, function()
        local ammoTypes = {}   -- [id] = ammoData
        local isTBHAmmo = {}   -- [name] = id

        local function GetAmmoData(any)
            if isnumber(any) then
                return ammoTypes[any]
            end
            if isstring(any) then
                local id = isTBHAmmo[any]
                if id then return ammoTypes[id] end
            end
        end

        local _R = debug.getregistry()
        local Entity = _R.Entity
        local Player = _R.Player

        if CLIENT then
            TBH.Net:Receive("hotloader_ammo", function()
                hook.Run("HUDAmmoPickedUp", net.ReadString(), net.ReadInt(32))
                surface.PlaySound("items/ammo_pickup.wav")
            end)
        end

        local function QuickDetour(key, valuename)
            Detour(game, key, "game", function(id)
                local data = ammoTypes[id]
                if data then
                    return data[valuename]
                end
            end)
        end

        Detour(Player, "GiveAmmo", "Player", function(self, count, ammoType, hidePopup)
            local data = GetAmmoData(ammoType)
            if data then
                local keyname = "TBH_AmmoCount_" .. data.name
                local oldCount = self:GetNW2Int(keyname)

                self:SetNW2Int(keyname, oldCount + count)

                if not hidePopup then
                    TBH.Net:Start("hotloader_ammo")
                    net.WriteString(data.name)
                    net.WriteInt(count, 32)
                    net.Send(self)
                end
            end
        end)

        Detour(Player, "RemoveAmmo", "Player", function(self, count, ammoName)
            local data = GetAmmoData(ammoName)
            if data then
                local keyname = "TBH_AmmoCount_" .. data.name
                local newCount = self:GetNW2Int(keyname) - count
                if newCount < 0 then newCount = 0 end

                self:SetNW2Int(keyname, newCount)
            end
        end)

        Detour(Player, "SetAmmo", "Player", function(self, count, ammoType)
            local data = GetAmmoData(ammoType)
            if data then
                self:SetNW2Int("TBH_AmmoCount_" .. data.name, count)
            end
        end)

        Detour(Player, "GetAmmoCount", "Player", function(self, ammoType)
            local data = GetAmmoData(ammoType)
            if data then
                return self:GetNW2Int("TBH_AmmoCount_" .. data.name)
            end
        end)

        Detour(Player, "GetAmmo", "Player", function(self)
            local GetAmmoOriginal = TBH.Detours["Player.GetAmmo"] or Player.GetAmmo
            local ammo = GetAmmoOriginal(self)
            if not istable(ammo) then ammo = {} end

            for id, ammoData in pairs(ammoTypes) do
                local ammoCount = self:GetNW2Int("TBH_AmmoCount_" .. ammoData.name)
                if ammoCount > 0 then
                    ammo[id] = ammoCount
                end
            end

            return ammo
        end)

        QuickDetour("GetAmmoMax", "maxcarry")
        QuickDetour("GetAmmoName", "name")
        QuickDetour("GetAmmoForce", "force")
        QuickDetour("GetAmmoNPCDamage", "npcdmg")
        QuickDetour("GetAmmoDamageType", "dmgtype")
        QuickDetour("GetAmmoPlayerDamage", "plydmg")

        do
            local game_GetAmmoTypes = TBH.Detours["game.GetAmmoTypes"] or game.GetAmmoTypes

            Detour(game, "GetAmmoTypes", "game", function()
                local gameAmmoTypes = game_GetAmmoTypes()
                for id, ammoData in pairs(ammoTypes) do
                    gameAmmoTypes[id] = ammoData.name
                end
                return gameAmmoTypes
            end)
        end

        do
            local Weapon = _R.Weapon
            local IsScripted = Weapon.IsScripted
            local IsValidFn = Entity.IsValid

            local function WeaponQuickDetour(key, ammoTabKey)
                Detour(Weapon, key, "Weapon", function(self)
                    local tab = self[ammoTabKey]
                    if (IsValidFn(self) and IsScripted(self)) and (tab and tab.Ammo) then
                        return isTBHAmmo[tab.Ammo]
                    end
                end)
            end

            WeaponQuickDetour("GetPrimaryAmmoType", "Primary")
            WeaponQuickDetour("GetSecondaryAmmoType", "Secondary")
        end

        Detour(game, "AddAmmoType", "game", function(ammoData)
            if not istable(ammoData) or not isstring(ammoData.name) then return end

            local name = ammoData.name

            if not isTBHAmmo[name] and game.GetAmmoID(name) == -1 then
                local id = #game.GetAmmoTypes() + 1
                ammoTypes[id] = ammoData
                isTBHAmmo[name] = id
                return true
            end
        end)

        Detour(game, "GetAmmoID", "game", function(name)
            if isstring(name) then
                return isTBHAmmo[name]
            end
        end)

        Detour(game, "GetAmmoData", "game", function(id)
            return ammoTypes[id]
        end)

        Detour(Entity, "FireBullets", "Entity", function(self, bulletData)
            local ammoType = bulletData.AmmoType
            local id = isTBHAmmo[ammoType]

            if id then
                local data = ammoTypes[id]
                bulletData.AmmoType = REF_AMMO
                bulletData.Tracer = data.tracer or bulletData.Tracer
                bulletData.Force = data.force or bulletData.Force
            end
        end)

        if SERVER and GAMEMODE ~= nil and isfunction(GAMEMODE.PlayerCanPickupWeapon) then
            Detour(GAMEMODE, "PlayerCanPickupWeapon", "GAMEMODE", function(self, ply, wep)
                if IsValid(wep) and wep:IsScripted() then
                    local primary = wep.Primary
                    local secondary = wep.Secondary

                    if istable(primary) and isTBHAmmo[primary.Ammo] and primary.DefaultClip then
                        ply:GiveAmmo(primary.DefaultClip, primary.Ammo)
                    end

                    if istable(secondary) and isTBHAmmo[secondary.Ammo] and secondary.DefaultClip then
                        ply:GiveAmmo(secondary.DefaultClip, secondary.Ammo)
                    end
                end
            end)
        end
    end)
end
