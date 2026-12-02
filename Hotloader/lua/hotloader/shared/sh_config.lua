-- Shared configuration, theme palette, gamemode table, frame-hook list, and ConVars.

TBH = TBH or {}

TBH.Version = "1.2.0"
TBH.NetString = "hotloader"

--------------------------------------------------------------------------------
-- Theme palette (neon dark green defaults; dynamically updated on client)
--------------------------------------------------------------------------------

TBH.Colors = TBH.Colors or {
    tag      = Color(124, 211, 78),   -- bright steam green
    accent   = Color(94, 168, 62),    -- mid green
    dim      = Color(58, 104, 44),    -- deep green
    text     = Color(226, 234, 226),
    textdim  = Color(148, 160, 148),
    bg       = Color(16, 20, 17),
    bgPanel  = Color(26, 33, 27),
    bgPanel2 = Color(34, 43, 36),
    outline  = Color(52, 70, 55),
    error    = Color(236, 100, 100),
    warn     = Color(236, 184, 82),
    info     = Color(110, 176, 236),
    ok       = Color(124, 211, 78),
}

TBH.FrameHooks = {
    Think = true, Tick = true,
    HUDPaint = true, HUDPaintBackground = true, DrawOverlay = true, PostDrawHUD = true, PreDrawHUD = true,
    PreDrawOpaqueRenderables = true, PostDrawOpaqueRenderables = true,
    PreDrawTranslucentRenderables = true, PostDrawTranslucentRenderables = true,
    PreDrawViewModel = true, PostDrawViewModel = true, PostDrawViewModels = true,
    RenderScene = true, PreRender = true, PostRender = true, RenderScreenspaceEffects = true,
    CalcView = true, CalcViewModelView = true, CreateMove = true, StartCommand = true,
    Move = true, SetupMove = true, FinishMove = true, PlayerTick = true,
    ShouldDrawLocalPlayer = true, HUDShouldDraw = true, PostPlayerDraw = true, PrePlayerDraw = true,
}

--------------------------------------------------------------------------------
-- Supported game modes for map-switch hotloading (TTT, DarkRP, Prop Hunt, Fazbear Hunt)
--------------------------------------------------------------------------------

TBH.Gamemodes = {
    { key = "ttt",      name = "Trouble in Terrorist Town", match = { "^terrortown$", "^ttt" }, mapPrefix = "ttt_" },
    { key = "darkrp",   name = "DarkRP",                    match = { "^darkrp" },              mapPrefix = "rp_" },
    { key = "prophunt", name = "Prop Hunt",                 match = { "^prop_?hunt", "^ph$" },  mapPrefix = "" },
    { key = "fazbear",  name = "Fazbear Hunt",              match = { "^fazbear" },             mapPrefix = "" },
}

TBH.GamemodeByKey = {}
for i = 1, #TBH.Gamemodes do
    local gm = TBH.Gamemodes[i]
    TBH.GamemodeByKey[gm.key] = gm
end

--------------------------------------------------------------------------------
-- ConVars
--------------------------------------------------------------------------------

local function GetOrCreateConVar(name, default, flags, help)
    if SERVER then
        return GetConVar(name) or CreateConVar(name, default, flags or { FCVAR_ARCHIVE, FCVAR_NOTIFY }, help or "")
    end
    return GetConVar(name) or CreateClientConVar(name, default, true, false, help or "")
end

if SERVER then
    TBH.CVarRequirements  = GetOrCreateConVar("hotloader_requirements", "1", { FCVAR_ARCHIVE, FCVAR_NOTIFY }, "Automatically hotload an addon's Required Items")
    TBH.CVarMaxFiles      = GetOrCreateConVar("hotloader_max_files", "20000", { FCVAR_ARCHIVE }, "Maximum files per hotloaded addon")
    TBH.CVarTimeout       = GetOrCreateConVar("hotloader_timeout", "180", { FCVAR_ARCHIVE }, "Download watchdog timeout in seconds")
    TBH.CVarCooldown      = GetOrCreateConVar("hotloader_cooldown", "10", { FCVAR_ARCHIVE }, "Per-player hotload request cooldown in seconds")
    TBH.CVarMaxQueue      = GetOrCreateConVar("hotloader_max_queue", "10", { FCVAR_ARCHIVE }, "Maximum queued hotloads")
    TBH.CVarLateSync      = GetOrCreateConVar("hotloader_latesync", "1", { FCVAR_ARCHIVE, FCVAR_NOTIFY }, "Sync hotloaded addons to players who join later")
    TBH.CVarAnnounce      = GetOrCreateConVar("hotloader_announce", "1", { FCVAR_ARCHIVE, FCVAR_NOTIFY }, "Chat announcements when addons get hotloaded")
    TBH.CVarCleanupEmpty  = GetOrCreateConVar("hotloader_cleanup_on_empty", "1", { FCVAR_ARCHIVE, FCVAR_NOTIFY }, "Wipe the hotload session registry when the last player leaves, so a new session starts completely clean")
    TBH.CVarMaxCollection = GetOrCreateConVar("hotloader_max_collection", "15", { FCVAR_ARCHIVE }, "Maximum addons hotloaded at once from a single Workshop collection")
    TBH.CVarBatchDelay    = GetOrCreateConVar("hotloader_batch_delay", "3", { FCVAR_ARCHIVE }, "Seconds between addons when a batch/collection is hotloading (stability pacing)")
end

if CLIENT then
    TBH.CVarHints         = GetOrCreateConVar("hotloader_hints", "1", nil, "Show Hotloader welcome hints")
    TBH.CVarLogs          = GetOrCreateConVar("hotloader_logs", "0", nil, "Verbose hotload logs in console")
    TBH.CVarAutoSubscribe = GetOrCreateConVar("hotloader_autosubscribe", "1", nil, "Subscribing to a new Workshop addon in-game automatically requests a hotload")
    TBH.CVarEnableAddons  = GetOrCreateConVar("hotloader_enableaddons", "1", nil, "Enabling a disabled addon from the Addons menu automatically requests a hotload")

    -- ColorPicker expects <prefix>_r / _g / _b
    TBH.CVarThemeAccentR  = GetOrCreateConVar("hotloader_theme_accent_r", "94",  nil, "Theme accent color red (0-255)")
    TBH.CVarThemeAccentG  = GetOrCreateConVar("hotloader_theme_accent_g", "168", nil, "Theme accent color green (0-255)")
    TBH.CVarThemeAccentB  = GetOrCreateConVar("hotloader_theme_accent_b", "62",  nil, "Theme accent color blue (0-255)")
    TBH.CVarThemeBgImage  = GetOrCreateConVar("hotloader_theme_bg", "", nil, "Optional background image path for Material()")
    TBH.CVarThemeAlpha    = GetOrCreateConVar("hotloader_theme_alpha", "100", nil, "Background image transparency (0-255)")
    TBH.CVarVerboseLog    = GetOrCreateConVar("hotloader_verbose_log", "0", nil, "Verbose debug logging to crash-log .txt file (OFF by default)")
    TBH.CVarBrowserPersist = GetOrCreateConVar("hotloader_browser_persist", "1", nil, "Save and restore browser logins/storage across game restarts")
end
