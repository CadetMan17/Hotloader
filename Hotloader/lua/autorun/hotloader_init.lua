--[[
 _   _  ___ _____ _     ___    _    ____  _____ ____
| | | |/ _ \_   _| |   / _ \  / \  |  _ \| ____|  _ \
| |_| | | | || | | |  | | | |/ _ \ | | | |  _| | |_) |
|  _  | |_| || | | |__| |_| / ___ \| |_| | |___|  _ <
|_| |_|\___/ |_| |_____\___/_/   \_\____/|_____|_| \_\

  Entry point (lua/autorun/hotloader_init.lua)
  Distributes client/shared/compat/ui modules and loads every subsystem in
  deterministic dependency order.
]]

if SERVER then
    AddCSLuaFile()
end

TBH = TBH or {}

local SHARED_FILES = {
    "hotloader/shared/sh_config.lua",
    "hotloader/shared/sh_utils.lua",
    "hotloader/shared/sh_net.lua",
    "hotloader/shared/sh_modules.lua",
    "hotloader/compat/sh_localization.lua",
    "hotloader/compat/sh_ammo.lua",
    "hotloader/compat/sh_vehicles_weapons.lua",
    "hotloader/compat/sh_ulib_ulx.lua",
    "hotloader/compat/sh_addons_compat.lua",
    "hotloader/shared/sh_bundle.lua",
    "hotloader/shared/sh_fs_runner.lua",
}

local SERVER_FILES = {
    "hotloader/server/sv_steamapi.lua",
    "hotloader/server/sv_pipeline.lua",
}

local CLIENT_FILES = {
    "hotloader/client/cl_session.lua",
    "hotloader/client/cl_meta.lua",
    "hotloader/ui/cl_theme.lua",
    "hotloader/ui/cl_browser.lua",
    "hotloader/ui/cl_spawnmenu.lua",
    "hotloader/ui/cl_filesystem.lua",
}

for i = 1, #SHARED_FILES do
    local path = SHARED_FILES[i]
    if SERVER then
        AddCSLuaFile(path)
    end
    include(path)
end

if SERVER then
    for i = 1, #CLIENT_FILES do
        AddCSLuaFile(CLIENT_FILES[i])
    end

    for i = 1, #SERVER_FILES do
        include(SERVER_FILES[i])
    end

    if isfunction(TBH.ServerStartup) then
        TBH.ServerStartup()
    end
end

if CLIENT then
    for i = 1, #CLIENT_FILES do
        include(CLIENT_FILES[i])
    end

    if isfunction(TBH.ClientStartup) then
        TBH.ClientStartup()
    end
end
