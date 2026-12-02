-- Embedded Workshop web browser (DHTML/CEF) with accent-themed injected
-- HOTLOAD / LOAD MAP / HOTLOAD COLLECTION buttons, persistent login/session
-- storage across restarts, random Workshop featured discovery, and spawnmenu
-- focus handshake.

if not CLIENT then return end

local string_find  = string.find
local string_match = string.match
local string_gsub  = string.gsub
local string_sub   = string.sub
local string_lower = string.lower

local BROWSER_SESSION_FILE  = "hotloader_browser_session.json"
local FEATURED_CACHE_FILE   = "hotloader_featured_pool.json"
local SESSION_MAX_ORIGINS   = 40
local SESSION_MAX_VAL_BYTES = 32768

--------------------------------------------------------------------------------
-- Persistent Browser Session & Login Vault (survives game restarts)
--------------------------------------------------------------------------------

TBH.BrowserSessionVault = TBH.BrowserSessionVault or nil

local function GetOrigin(url)
    if not isstring(url) or url == "" then return nil end
    local scheme, host = string_match(url, "^(https?)://([^/%?#]+)")
    if not scheme or not host then return nil end
    return string_lower(scheme) .. "://" .. string_lower(host)
end

local function IsBrowserPersistEnabled()
    if TBH.CVarBrowserPersist then
        return TBH.CVarBrowserPersist:GetBool()
    end
    return true
end

local function IsModernChromiumEngine()
    local b = string_lower(tostring(BRANCH or ""))
    if string_find(b, "x86-64", 1, true) or string_find(b, "chromium", 1, true) then
        return true
    end
    if jit and jit.arch == "x64" then
        return true
    end
    return false
end

local function LoadBrowserSessionVault()
    if istable(TBH.BrowserSessionVault) and istable(TBH.BrowserSessionVault.origins) then
        return TBH.BrowserSessionVault
    end

    local vault = { ver = 1, lastURL = "", origins = {} }
    local body = file.Read(BROWSER_SESSION_FILE, "DATA")
    if isstring(body) and body ~= "" then
        local ok, tbl = pcall(util.JSONToTable, body)
        if ok and istable(tbl) then
            if isstring(tbl.lastURL) and string_match(tbl.lastURL, "^https?://") then
                vault.lastURL = tbl.lastURL
            end
            if istable(tbl.origins) then
                for origin, entry in pairs(tbl.origins) do
                    if isstring(origin) and string_match(origin, "^https?://") and istable(entry) then
                        vault.origins[origin] = {
                            ls      = istable(entry.ls) and entry.ls or {},
                            ss      = istable(entry.ss) and entry.ss or {},
                            cookies = isstring(entry.cookies) and entry.cookies or "",
                            updated = tonumber(entry.updated) or os.time(),
                        }
                    end
                end
            end
        end
    end

    TBH.BrowserSessionVault = vault
    return vault
end

local function TrimSessionOrigins(vault)
    local list = {}
    for origin, entry in pairs(vault.origins) do
        list[#list + 1] = { origin = origin, updated = tonumber(entry.updated) or 0 }
    end
    if #list <= SESSION_MAX_ORIGINS then return end

    table.sort(list, function(a, b) return a.updated < b.updated end)
    local removeCount = #list - SESSION_MAX_ORIGINS
    for i = 1, removeCount do
        vault.origins[list[i].origin] = nil
    end
end

local function WriteBrowserSessionVaultNow()
    local vault = LoadBrowserSessionVault()
    TrimSessionOrigins(vault)
    local ok, json = pcall(util.TableToJSON, vault, false)
    if ok and isstring(json) then
        file.Write(BROWSER_SESSION_FILE, json)
    end
end

function TBH.SaveBrowserSessionVault(immediate)
    if immediate then
        timer.Remove("TBH.SaveBrowserSession")
        WriteBrowserSessionVaultNow()
        return
    end
    timer.Remove("TBH.SaveBrowserSession")
    timer.Create("TBH.SaveBrowserSession", 0.6, 1, WriteBrowserSessionVaultNow)
end

function TBH.ClearBrowserSessionVault()
    TBH.BrowserSessionVault = { ver = 1, lastURL = "", origins = {} }
    WriteBrowserSessionVaultNow()

    for view in pairs(TBH.BrowserViews or {}) do
        if IsValid(view) and IsValid(view.HTML) then
            pcall(function()
                if view.HTML.ClearCookie then view.HTML:ClearCookie() end
            end)
            view._restoredOrigins = {}
            view:JS([[try{localStorage.clear();sessionStorage.clear();}catch(e){}try{var cs=(document.cookie||'').split(';');for(var i=0;i<cs.length;i++){var n=cs[i].split('=')[0].trim();if(n){document.cookie=n+'=;expires=Thu, 01 Jan 1970 00:00:00 GMT;path=/';}}}catch(e){}]])
        end
    end
end

local function SanitizeKVMap(raw)
    local clean = {}
    if not istable(raw) then return clean end
    local n = 0
    for k, v in pairs(raw) do
        if isstring(k) and k ~= "" and isstring(v) and #k <= 512 and #v <= SESSION_MAX_VAL_BYTES then
            clean[k] = v
            n = n + 1
            if n >= 120 then break end
        end
    end
    return clean
end

hook.Add("ShutDown", "TBH.FlushBrowserSessionOnExit", function()
    if IsBrowserPersistEnabled() and istable(TBH.BrowserSessionVault) then
        pcall(WriteBrowserSessionVaultNow)
    end
end)

LoadBrowserSessionVault()

--------------------------------------------------------------------------------
-- URL helpers & HOTLOAD button eligibility
--------------------------------------------------------------------------------

function TBH.CanHotloadBrowserURL(url)
    if not isstring(url) or url == "" then return false end
    local low = string_lower(url)
    -- Never allow HOTLOAD on Workshop browse / search / collections directory pages
    if string_find(low, "/workshop/browse", 1, true) then
        return false
    end
    -- Require an actual Workshop filedetails item/collection URL with numeric ?id=
    if (string_find(low, "/sharedfiles/filedetails", 1, true) or string_find(low, "/workshop/filedetails", 1, true))
        and TBH.ExtractWSID(url) ~= nil then
        return true
    end
    return false
end

function TBH.NormalizeURL(text)
    text = string.Trim(tostring(text or ""))
    if text == "" then return nil end

    if string_match(text, "^%d+$") then
        return "https://steamcommunity.com/sharedfiles/filedetails/?id=" .. text
    end
    if string_match(text, "^https?://") then
        return text
    end
    if string_match(text, "^steamcommunity%.com") or string_match(text, "^www%.steamcommunity%.com") then
        return "https://" .. text
    end
    if string_match(text, "^[%w%-%_%.]+%.[%a]+$") or string_match(text, "^[%w%-%_%.]+%.[%a]+/") then
        return "https://" .. text
    end

    local q = string_gsub(text, "[^%w%s%-%_%%%+%.]", "")
    q = string_gsub(q, "%s+", "+")
    if q == "" then return nil end

    return "https://steamcommunity.com/workshop/browse/?appid=4000&searchtext=" .. q
end

function TBH.CleanWorkshopTitle(title)
    if not isstring(title) then return nil end
    local cleaned = string_match(title, "^Steam%s*Workshop::?%s*(.+)$") or title
    cleaned = string_gsub(cleaned, "%s+$", "")
    cleaned = string_gsub(cleaned, "^%s+", "")
    if cleaned == "" then return nil end
    return string_sub(cleaned, 1, 100)
end

--------------------------------------------------------------------------------
-- Injected JavaScript
--------------------------------------------------------------------------------

local BROWSER_JS = [==[
(function(){
    function clamp255(x) { x = Math.round(x); return x < 0 ? 0 : (x > 255 ? 255 : x); }
    function rgb(a) { return 'rgb(' + a[0] + ',' + a[1] + ',' + a[2] + ')'; }
    function rgba(a, al) { return 'rgba(' + a[0] + ',' + a[1] + ',' + a[2] + ',' + al + ')'; }

    window.__tbhSetAccent = function(r, g, b) {
        try {
            r = clamp255(r); g = clamp255(g); b = clamp255(b);
            var acc    = [r, g, b];
            var bright = [clamp255(r * 1.45), clamp255(g * 1.45), clamp255(b * 1.45)];
            var mid    = [clamp255(r * 0.67), clamp255(g * 0.67), clamp255(b * 0.67)];
            var dark   = [clamp255(r * 0.10 + 4), clamp255(g * 0.10 + 4), clamp255(b * 0.10 + 4)];
            var light  = [clamp255(r + (255 - r) * 0.72), clamp255(g + (255 - g) * 0.72), clamp255(b + (255 - b) * 0.72)];

            var css = document.getElementById('hotloader_style');
            if (!css) {
                css = document.createElement('style');
                css.id = 'hotloader_style';
                (document.head || document.documentElement).appendChild(css);
            }
            css.textContent = ''
                + '#hotloader_hotload_btn{display:inline-block;cursor:pointer;margin:6px 0 4px 0;'
                + 'background:linear-gradient(to bottom,' + rgb(bright) + ' 0%,' + rgb(acc) + ' 100%);color:' + rgb(dark) + ';font-weight:bold;'
                + 'font-family:"Motiva Sans",Arial,sans-serif;font-size:12px;text-transform:uppercase;letter-spacing:.6px;'
                + 'padding:0 14px;height:22px;line-height:22px;border-radius:2px;border:1px solid ' + rgb(mid) + ';'
                + 'text-decoration:none !important;box-shadow:0 0 8px ' + rgba(bright, .35) + ';}'
                + '#hotloader_hotload_btn:hover{filter:brightness(1.15);box-shadow:0 0 14px ' + rgba(bright, .6) + ';}'
                + '#hotloader_hotload_btn_fixed{position:fixed;top:10px;right:10px;z-index:999999;display:inline-block;cursor:pointer;'
                + 'background:linear-gradient(to bottom,' + rgb(bright) + ' 0%,' + rgb(acc) + ' 100%);color:' + rgb(dark) + ';font-weight:bold;'
                + 'font-family:"Motiva Sans",Arial,sans-serif;font-size:13px;text-transform:uppercase;letter-spacing:.6px;'
                + 'padding:0 18px;height:28px;line-height:28px;border-radius:3px;border:1px solid ' + rgb(mid) + ';'
                + 'text-decoration:none !important;box-shadow:0 0 16px ' + rgba(bright, .5) + ';}'
                + '#hotloader_hotload_btn_fixed:hover{filter:brightness(1.15);}'
                + '#hotloader_flash{position:fixed;top:46px;right:10px;z-index:999999;background:' + rgb(dark) + ';color:' + rgb(light) + ';'
                + 'padding:8px 12px;border-radius:3px;font:12px Arial;border:1px solid ' + rgb(acc) + ';}';
        } catch(e) {}
    };
    window.__tbhSetAccent(@@R@@, @@G@@, @@B@@);

    function b64EncodeUnicode(str) {
        try {
            return btoa(unescape(encodeURIComponent(str)));
        } catch(e) {
            try { return btoa(str); } catch(e2) { return ''; }
        }
    }

    function b64DecodeUnicode(b64) {
        try {
            return decodeURIComponent(escape(atob(b64)));
        } catch(e) {
            try { return atob(b64); } catch(e2) { return ''; }
        }
    }

    window.__tbhRestoreSession = function(b64, allowReload) {
        try {
            var origin = location.origin || '';
            if (!origin || !/^https?:\/\//i.test(origin)) {
                window.__tbhRestoredDone = true;
                return;
            }
            var data = {};
            if (b64 && b64.length > 0) {
                var json = b64DecodeUnicode(b64);
                if (json) { data = JSON.parse(json) || {}; }
            }

            var injected = 0;

            if (data.ls && typeof localStorage !== 'undefined') {
                for (var k in data.ls) {
                    if (Object.prototype.hasOwnProperty.call(data.ls, k)) {
                        try {
                            if (localStorage.getItem(k) === null && typeof data.ls[k] === 'string') {
                                localStorage.setItem(k, data.ls[k]);
                                injected++;
                            }
                        } catch(e) {}
                    }
                }
            }

            if (data.ss && typeof sessionStorage !== 'undefined') {
                for (var sk in data.ss) {
                    if (Object.prototype.hasOwnProperty.call(data.ss, sk)) {
                        try {
                            if (sessionStorage.getItem(sk) === null && typeof data.ss[sk] === 'string') {
                                sessionStorage.setItem(sk, data.ss[sk]);
                            }
                        } catch(e) {}
                    }
                }
            }

            if (data.cookies && typeof data.cookies === 'string' && data.cookies.length > 0) {
                var existing = {};
                try {
                    var curPairs = (document.cookie || '').split(';');
                    for (var c = 0; c < curPairs.length; c++) {
                        var eq = curPairs[c].indexOf('=');
                        if (eq > 0) { existing[curPairs[c].slice(0, eq).trim()] = true; }
                    }
                } catch(e) {}

                var isHttps = (location.protocol === 'https:');
                var pairs = data.cookies.split(';');
                for (var j = 0; j < pairs.length; j++) {
                    var p = pairs[j].trim();
                    var pEq = p.indexOf('=');
                    if (pEq > 0) {
                        var cname = p.slice(0, pEq).trim();
                        if (cname && !existing[cname]) {
                            try {
                                document.cookie = p + '; max-age=2592000; path=/; SameSite=Lax' + (isHttps ? '; Secure' : '');
                                injected++;
                            } catch(e) {}
                        }
                    }
                }
            }

            window.__tbhRestoredDone = true;

            if (injected > 0 && allowReload) {
                var activeEl = document.activeElement;
                var typing = activeEl && (activeEl.tagName === 'INPUT' || activeEl.tagName === 'TEXTAREA');
                if (!typing) {
                    try { tbh.markReloaded(origin); } catch(e) {}
                    setTimeout(function() { try { location.reload(); } catch(e) {} }, 120);
                }
            }
        } catch(e) {
            window.__tbhRestoredDone = true;
        }
    };

    if (window.__tbhBoys) { return; }
    window.__tbhBoys = true;

    var lastSavedDigest = '';
    function captureStorage(force) {
        try {
            var origin = location.origin || '';
            if (!origin || !/^https?:\/\//i.test(origin)) { return; }

            var ls = {};
            try {
                if (typeof localStorage !== 'undefined') {
                    for (var i = 0; i < localStorage.length; i++) {
                        var k = localStorage.key(i);
                        var v = localStorage.getItem(k);
                        if (typeof k === 'string' && typeof v === 'string' && v.length <= 32768) {
                            ls[k] = v;
                        }
                    }
                }
            } catch(e) {}

            var ss = {};
            try {
                if (typeof sessionStorage !== 'undefined') {
                    for (var j = 0; j < sessionStorage.length; j++) {
                        var sk = sessionStorage.key(j);
                        var sv = sessionStorage.getItem(sk);
                        if (typeof sk === 'string' && typeof sv === 'string' && sv.length <= 32768) {
                            ss[sk] = sv;
                        }
                    }
                }
            } catch(e) {}

            var ck = '';
            try { ck = document.cookie || ''; } catch(e) {}

            var hasAny = (ck.length > 0) || (Object.keys(ls).length > 0) || (Object.keys(ss).length > 0);
            if (!hasAny && !window.__tbhRestoredDone && !force) { return; }

            var payload = {
                ls: ls,
                ss: ss,
                cookies: ck,
                restored: !!window.__tbhRestoredDone
            };
            var json = JSON.stringify(payload);
            if (!force && json === lastSavedDigest) { return; }
            lastSavedDigest = json;

            var b64 = b64EncodeUnicode(json);
            if (b64) {
                try { tbh.saveSession(origin, b64); } catch(e) {}
            }
        } catch(e) {}
    }
    window.__tbhCaptureStorage = captureStorage;

    try {
        window.addEventListener('pagehide', function(){ captureStorage(true); }, false);
        window.addEventListener('beforeunload', function(){ captureStorage(true); }, false);
        document.addEventListener('submit', function(){
            setTimeout(function(){ captureStorage(true); }, 100);
        }, true);
        document.addEventListener('visibilitychange', function(){ captureStorage(false); }, false);
    } catch(e) {}

    function wsid() {
        var href = location.href || '';
        var path = (location.pathname || '').toLowerCase();
        if (path.indexOf('/workshop/browse') !== -1) { return null; }
        if (path.indexOf('/filedetails') === -1) { return null; }
        var m = href.match(/[?&]id=(\d+)/);
        return m ? m[1] : null;
    }

    function removeButtons() {
        var ids = ['hotloader_hotload_btn', 'hotloader_hotload_btn_fixed'];
        for (var i = 0; i < ids.length; i++) {
            var el = document.getElementById(ids[i]);
            if (el && el.parentNode) { el.parentNode.removeChild(el); }
        }
    }

    function isCollectionPage() {
        try {
            if (!wsid()) { return false; }
            if (document.querySelector('.collectionChildren, #collectionChildren, .collectionItems, #collectionItems, .collectionItem')) { return true; }
            var crumbs = document.querySelectorAll('.breadcrumbs a');
            for (var i = 0; i < crumbs.length; i++) {
                var href = crumbs[i].getAttribute('href') || '';
                var txt = (crumbs[i].textContent || '').trim().toLowerCase();
                if (/section=collections/i.test(href) || txt === 'collections') { return true; }
            }
        } catch(e) {}
        return false;
    }

    function report() {
        var col = false;
        try { col = isCollectionPage(); } catch(e) {}
        try { tbh.url(location.href, document.title || '', col); } catch(e) {}
    }
    report();

    function cleanTitle() {
        return (document.title || '').replace(/^Steam\s*Workshop::?\s*/, '');
    }

    function isMapPage() {
        try {
            var nodes = document.querySelectorAll('.workshopTags a, .workshopTag, a.tag, .workshopTags');
            for (var i = 0; i < nodes.length; i++) {
                var t = (nodes[i].textContent || '').trim().toLowerCase();
                if (t === 'map' || t === 'maps' || t === 'map pack') return true;
            }
            if (document.querySelector('a[href*="requiredtags%5B%5D=Map"]')) return true;
            if (document.querySelector('a[href*="requiredtags[]=Map"]')) return true;
        } catch(e) {}
        return false;
    }

    function flash(msg) {
        try {
            var d = document.createElement('div');
            d.id = 'hotloader_flash';
            d.textContent = msg;
            document.body.appendChild(d);
            setTimeout(function(){ if (d.parentNode) { d.parentNode.removeChild(d); } }, 2200);
        } catch(e) {}
    }

    function makeButton(fixed) {
        var a = document.createElement('a');
        a.id = fixed ? 'hotloader_hotload_btn_fixed' : 'hotloader_hotload_btn';
        a.href = 'javascript:void(0)';
        a.title = 'Download and mount this addon instantly with Hotloader';

        a.updateLabel = function() {
            var map = isMapPage();
            var col = !map && isCollectionPage();
            a._tbhMap = map;
            a._tbhCol = col;
            a.innerHTML = map
                ? '<span style="font-size:14px">&#128506;</span> LOAD MAP'
                : (col
                    ? '<span style="font-size:14px">&#9889;</span> HOTLOAD COLLECTION'
                    : '<span style="font-size:14px">&#9889;</span> HOTLOAD');
            a.title = map
                ? 'Hotload this map addon and switch the server to it - everyone gets the map'
                : (col
                    ? 'Hotload every addon in this collection, one after another'
                    : 'Download and mount this addon instantly with Hotloader');
        };
        a.updateLabel();

        a.addEventListener('click', function(ev) {
            ev.preventDefault();
            ev.stopPropagation();
            var id = wsid();
            if (!id) { flash('No addon id found on this page'); return; }
            var map = a._tbhMap || isMapPage();
            try { tbh.hotload(id, cleanTitle(), map); } catch(e) {}
            var colNow = !map && (a._tbhCol || isCollectionPage());
            flash(map ? 'Load-map requested! Switch back to the game.'
                : (colNow ? 'Collection hotload requested! Switch back to the game.' : 'Hotload requested! Switch back to the game.'));
        });
        return a;
    }

    function placedInPage() {
        if (!wsid()) {
            removeButtons();
            return false;
        }
        if (document.getElementById('hotloader_hotload_btn')) { return true; }

        var sub = document.querySelector('.general_btn.subscribe') || document.querySelector('#SubscribeItemBtn');
        var host = null;

        if (sub && sub.parentNode) { host = sub.parentNode; }
        if (!host) {
            var rdb = document.querySelector('.rightDetailsBlock');
            if (rdb) { host = rdb; }
        }
        if (!host) {
            var wis = document.querySelector('.workshopItemSubscription');
            if (wis) { host = wis; }
        }

        if (host) {
            var wrap = document.createElement('div');
            wrap.style.margin = '6px 0 4px 0';
            wrap.appendChild(makeButton(false));
            host.appendChild(wrap);
            return true;
        }

        return false;
    }

    var ok = false;
    try { ok = placedInPage(); } catch(e) {}

    if (!ok) {
        setTimeout(function() {
            try {
                if (!document.getElementById('hotloader_hotload_btn') &&
                    !document.getElementById('hotloader_hotload_btn_fixed') &&
                    wsid() && document.body) {
                    document.body.appendChild(makeButton(true));
                }
            } catch(e) {}
        }, 2500);
    }

    var last = 0;
    try {
        var mo = new MutationObserver(function() {
            var n = Date.now();
            if (n - last < 600) { return; }
            last = n;
            try { placedInPage(); } catch(e) {}
        });
        mo.observe(document.documentElement, { childList: true, subtree: true });
    } catch(e) {}

    var lastHref = location.href;
    setInterval(function() {
        if (location.href !== lastHref) {
            lastHref = location.href;
            try { placedInPage(); } catch(e) {}
        }
        if (!wsid()) {
            removeButtons();
        } else {
            try {
                var b = document.getElementById('hotloader_hotload_btn') || document.getElementById('hotloader_hotload_btn_fixed');
                if (b && b.updateLabel) { b.updateLabel(); }
            } catch(e) {}
        }
        captureStorage(false);
        report();
    }, 2500);
})();
]==]

function TBH.BrowserJS()
    local c = TBH.Colors.accent or Color(94, 168, 62)
    return (string_gsub(BROWSER_JS, "@@(%w+)@@", {
        R = tostring(c.r), G = tostring(c.g), B = tostring(c.b),
    }))
end

--------------------------------------------------------------------------------
-- Random Featured Picks Pool (curated verified fallback + live Workshop scraper)
--------------------------------------------------------------------------------

local FALLBACK_FEATURED_POOL = {
    { id = "160250458",  name = "Wiremod",               desc = "Logic gates, E2 chips, constraints & automation" },
    { id = "773402917",  name = "Advanced Duplicator 2", desc = "Save, share, and spawn complex contraptions" },
    { id = "104691717",  name = "PAC3",                  desc = "Custom player models, outfits & effects editor" },
    { id = "104548572",  name = "Playable Piano",        desc = "Sit down and play music in-world" },
    { id = "104607228",  name = "Fire Extinguisher",     desc = "A working fire extinguisher with foam physics" },
    { id = "104479831",  name = "Stacker Improved",      desc = "Stack props accurately along any axis" },
    { id = "104815552",  name = "SmartSnap",             desc = "Snap grid overlay on prop faces and edges" },
    { id = "104482086",  name = "Precision Tool",        desc = "Nudge, align, weld, and rotate with pixel precision" },
    { id = "106944414",  name = "Weight STOOL",          desc = "Change physical mass on any prop" },
    { id = "104575630",  name = "Fading Door Tool",      desc = "Keypad/button-triggered hidden passages" },
    { id = "105982362",  name = "Unbreakable Tool",      desc = "Protect props from taking damage" },
    { id = "105841291",  name = "More Materials",        desc = "Expanded material tool textures for building" },
    { id = "112806637",  name = "GMod Legs 3",           desc = "See your first-person legs & body cleanly" },
    { id = "557962238",  name = "ULib",                  desc = "Core admin library framework required by ULX" },
    { id = "557962280",  name = "ULX",                   desc = "Admin commands, XGUI !menu, bans, and votemap" },
}

TBH.BrowserLiveFeatured = TBH.BrowserLiveFeatured or {}
local featuredFetchInFlight = false
local lastFeaturedFetch = 0

local function CleanHTMLEntities(str)
    if not isstring(str) then return "" end
    str = string_gsub(str, "<[^>]->", "")
    str = string_gsub(str, "&amp;", "&")
    str = string_gsub(str, "&quot;", '"')
    str = string_gsub(str, "&#39;", "'")
    str = string_gsub(str, "&apos;", "'")
    str = string_gsub(str, "&lt;", "<")
    str = string_gsub(str, "&gt;", ">")
    return string.Trim(str)
end

local function EscapeHTMLText(str)
    str = tostring(str or "")
    str = string_gsub(str, "&", "&amp;")
    str = string_gsub(str, "<", "&lt;")
    str = string_gsub(str, ">", "&gt;")
    str = string_gsub(str, '"', "&quot;")
    str = string_gsub(str, "'", "&#39;")
    return str
end

local function DecodeSSRJsonString(str)
    if not isstring(str) then return "" end
    str = string_gsub(str, '\\"', '"')
    str = string_gsub(str, "\\/", "/")
    str = string_gsub(str, "\\n", " ")
    str = string_gsub(str, "\\r", " ")
    str = string_gsub(str, "\\t", " ")
    str = string_gsub(str, "\\\\", "\\")
    str = string_gsub(str, "\\u(%x%x%x%x)", function(hex)
        local cp = tonumber(hex, 16)
        if not cp then return "" end
        if cp < 128 then
            return string.char(cp)
        elseif utf8 and utf8.char and (cp < 0xD800 or cp > 0xDFFF) then
            local ok, ch = pcall(utf8.char, cp)
            if ok and isstring(ch) then return ch end
        end
        return ""
    end)
    return CleanHTMLEntities(str)
end

local function EscapeJSStringLiteral(str)
    str = tostring(str or "")
    local out = {}
    for i = 1, #str do
        local b = string.byte(str, i)
        if b == 92 then
            out[#out + 1] = "\\\\"
        elseif b == 34 then
            out[#out + 1] = '\\"'
        elseif b == 10 then
            out[#out + 1] = "\\n"
        elseif b == 13 then
            out[#out + 1] = "\\r"
        elseif b == 60 then
            out[#out + 1] = "\\u003c"
        elseif b == 62 then
            out[#out + 1] = "\\u003e"
        elseif b == 38 then
            out[#out + 1] = "\\u0026"
        elseif b == 39 then
            out[#out + 1] = "\\u0027"
        elseif b >= 32 and b <= 126 then
            out[#out + 1] = string.char(b)
        elseif b >= 128 then
            -- Keep valid UTF-8 bytes or replace control chars cleanly
            out[#out + 1] = string.char(b)
        end
    end
    return '"' .. table.concat(out) .. '"'
end

local function EncodeFeaturedPoolJSON(items)
    local rows = {}
    for i = 1, #(items or {}) do
        local a = items[i]
        if istable(a) and TBH.IsValidWSID(a.id) then
            rows[#rows + 1] = string.format(
                '{"id":%s,"name":%s,"desc":%s}',
                EscapeJSStringLiteral(tostring(a.id)),
                EscapeJSStringLiteral(tostring(a.name or a.id)),
                EscapeJSStringLiteral(tostring(a.desc or "Workshop addon"))
            )
        end
    end
    return "[" .. table.concat(rows, ",") .. "]"
end

local function LoadFeaturedCache()
    local raw = file.Read(FEATURED_CACHE_FILE, "DATA")
    if not isstring(raw) or raw == "" then return end
    local ok, tbl = pcall(util.JSONToTable, raw)
    if not ok or not istable(tbl) then return end

    local out = {}
    for i = 1, #tbl do
        local item = tbl[i]
        if istable(item) and TBH.IsValidWSID(item.id) and isstring(item.name) and item.name ~= "" then
            out[#out + 1] = {
                id   = tostring(item.id),
                name = string_sub(item.name, 1, 80),
                desc = isstring(item.desc) and item.desc ~= "" and item.desc or "Live Steam Workshop discovery",
            }
        end
    end
    TBH.BrowserLiveFeatured = out
end

local function SaveFeaturedCache()
    local ok, json = pcall(util.TableToJSON, TBH.BrowserLiveFeatured, false)
    if ok and isstring(json) then
        file.Write(FEATURED_CACHE_FILE, json)
    end
end

LoadFeaturedCache()

local function ShuffleTableCopy(list)
    local copy = {}
    for i = 1, #list do copy[i] = list[i] end
    math.randomseed((os.time() + math.floor(SysTime() * 1000)) % 2147483647)
    for i = #copy, 2, -1 do
        local j = math.random(1, i)
        copy[i], copy[j] = copy[j], copy[i]
    end
    return copy
end

function TBH.GetMergedFeaturedPool()
    local merged = {}
    local seen = {}

    for i = 1, #(TBH.BrowserLiveFeatured or {}) do
        local item = TBH.BrowserLiveFeatured[i]
        if istable(item) and TBH.IsValidWSID(item.id) and not seen[item.id] then
            seen[item.id] = true
            merged[#merged + 1] = item
        end
    end

    for i = 1, #FALLBACK_FEATURED_POOL do
        local item = FALLBACK_FEATURED_POOL[i]
        if not seen[item.id] then
            seen[item.id] = true
            merged[#merged + 1] = item
        end
    end

    return ShuffleTableCopy(merged)
end

function TBH.BuildRandomFeaturedPicks(count)
    count = tonumber(count) or 4
    local shuffled = TBH.GetMergedFeaturedPool()
    local out = {}
    for i = 1, math.min(count, #shuffled) do
        out[#out + 1] = shuffled[i]
    end
    return out
end

function TBH.RefreshRandomFeaturedPool(force, onUpdated)
    local now = CurTime()
    if featuredFetchInFlight then return end
    if not force and lastFeaturedFetch > 0 and (now - lastFeaturedFetch) < 15 then
        return
    end

    featuredFetchInFlight = true
    lastFeaturedFetch = now

    local sorts = { "trend", "totaluniquesubscribers", "mostrecent" }
    math.randomseed((os.time() + math.floor(SysTime() * 1000)) % 2147483647)
    local sortMode = sorts[math.random(1, #sorts)]
    local pageNum = math.random(1, 20)
    local url = string.format(
        "https://steamcommunity.com/workshop/browse/?appid=4000&browsesort=%s&section=readytouseitems&p=%d",
        sortMode, pageNum
    )

    http.Fetch(url, function(body, _, _, code)
        featuredFetchInFlight = false
        if not isstring(body) or body == "" or (code and (code < 200 or code > 299)) then
            return
        end

        local existing = {}
        local pool = {}
        for i = 1, #(TBH.BrowserLiveFeatured or {}) do
            local e = TBH.BrowserLiveFeatured[i]
            if istable(e) and TBH.IsValidWSID(e.id) and not existing[e.id] then
                existing[e.id] = true
                pool[#pool + 1] = e
            end
        end

        local freshCount = 0
        local function AddDiscovery(id, rawTitle, isSSR)
            if not TBH.IsValidWSID(id) or existing[id] then return end
            local clean = isSSR and DecodeSSRJsonString(rawTitle) or CleanHTMLEntities(rawTitle)
            if clean ~= "" then
                existing[id] = true
                pool[#pool + 1] = {
                    id   = id,
                    name = string_sub(clean, 1, 80),
                    desc = "Random Workshop discovery (#" .. id .. ")",
                }
                freshCount = freshCount + 1
            end
        end

        -- 1. Parse Valve's modern React SSR hydrated JSON payload in /workshop/browse/
        for pos, id in string.gmatch(body, '()\\"publishedfileid\\":\\"(%d+)\\"') do
            local chunk = string_sub(body, pos, pos + 1100)
            local titleRaw = string_match(chunk, '\\"title\\":\\"(.-)\\",\\"[%w_]+\\":')
            if titleRaw then
                AddDiscovery(id, titleRaw, true)
            end
        end

        if freshCount == 0 then
            for pos, id in string.gmatch(body, '()"publishedfileid":"(%d+)"') do
                local chunk = string_sub(body, pos, pos + 1100)
                local titleRaw = string_match(chunk, '"title":"(.-)","[%w_]+":')
                if titleRaw then
                    AddDiscovery(id, titleRaw, true)
                end
            end
        end

        -- 2. Classic HTML fallback
        for id, titleRaw in string.gmatch(body, 'filedetails/%?id=(%d+)[^"]*"[^>]*><div class="workshopItemTitle[^"]*">(.-)</div>') do
            AddDiscovery(id, titleRaw, false)
        end

        if freshCount > 0 then
            if #pool > 150 then
                pool = ShuffleTableCopy(pool)
                local trimmed = {}
                for i = 1, 150 do trimmed[i] = pool[i] end
                pool = trimmed
            end
            TBH.BrowserLiveFeatured = pool
            SaveFeaturedCache()
            if isfunction(onUpdated) then onUpdated() end
        end
    end, function()
        featuredFetchInFlight = false
    end)
end

--------------------------------------------------------------------------------
-- Home hub HTML
--------------------------------------------------------------------------------

local HOME_HTML = [==[
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Hotloader Browser</title>
<style>
    body { background:@@BG@@; color:@@TEXT@@; font-family:"Motiva Sans",Arial,sans-serif; margin:0; }
    .hero { text-align:center; padding:34px 20px 18px; }
    .hero h1 { font-size:34px; margin:0 0 8px; color:@@BRIGHT@@; letter-spacing:3px; text-transform:uppercase; text-shadow:0 0 18px @@GLOW@@; }
    .hero p { color:@@TEXTDIM@@; margin:0; font-size:13px; }
    .search { text-align:center; margin:22px 0 10px; }
    .search input { width:440px; max-width:72%; padding:10px 14px; font-size:15px; background:@@PANEL@@; color:#fff; border:1px solid @@BORDER@@; border-radius:3px; outline:none; }
    .search input:focus { border-color:@@ACCENT@@; }
    .search button { padding:10px 18px; font-size:15px; background:linear-gradient(to bottom,@@BRIGHT@@,@@ACCENT@@); color:@@DARK@@; border:none; border-radius:3px; font-weight:bold; cursor:pointer; }
    .sec-hdr { max-width:640px; margin:22px auto 8px; display:flex; align-items:center; justify-content:space-between; }
    .sec-hdr h2 { margin:0; font-size:12px; text-transform:uppercase; letter-spacing:1.4px; color:@@TEXTDIM@@; }
    .shuffle-btn { background:@@PANEL@@; border:1px solid @@BORDER@@; color:@@BRIGHT@@; padding:4px 10px; border-radius:3px; font-size:12px; cursor:pointer; }
    .shuffle-btn:hover { background:@@HOVER@@; border-color:@@ACCENT@@; }
    .links { max-width:640px; margin:14px auto 22px; }
    .links a { display:block; background:@@PANEL@@; border:1px solid @@LBORDER@@; border-radius:4px; padding:13px 16px; text-decoration:none; margin-bottom:10px; }
    .links a:hover { border-color:@@ACCENT@@; background:@@HOVER@@; }
    .links b { color:@@TEXT@@; font-size:14px; display:block; margin-bottom:4px; }
    .links span { color:#8b978b; font-size:12px; }
    .tip { max-width:640px; margin:18px auto 40px; background:@@TIPBG@@; border:1px dashed @@MID@@; border-radius:4px; padding:14px; font-size:13px; color:@@LIGHT@@; text-align:center; line-height:1.6; }
    .bolt { color:@@BRIGHT@@; }
    a { color:@@BRIGHT@@; }
</style>
</head>
<body>
<div class="hero">
    <h1>&#9889; Hotloader Browser</h1>
    <p>Browse the Steam Workshop without leaving the game.</p>
</div>
<div class="search">
    <form onsubmit="location.href='https://steamcommunity.com/workshop/browse/?appid=4000&searchtext='+encodeURIComponent(this.q.value); return false;">
        <input name="q" placeholder="Search the Garry's Mod Workshop...">
        <button type="submit">Search</button>
    </form>
</div>
<div class="sec-hdr">
    <h2>&#127922; Random Workshop Picks</h2>
    <button type="button" id="hotloader_shuffle_btn" class="shuffle-btn" onclick="if(window.__tbhDoShuffle){window.__tbhDoShuffle();}">&#8635; Shuffle Random Picks</button>
</div>
<div id="hotloader_featured" class="links">@@FEATURED_CARDS@@</div>
<div class="links">
    <a href="https://steamcommunity.com/workshop/browse/?appid=4000"><b>&#128218; Browse the Workshop</b><span>Every Garry's Mod addon on Steam</span></a>
    <a href="https://steamcommunity.com/workshop/browse/?appid=4000&amp;browsesort=friendactivity&amp;section=readytouseitems"><b>&#129309; Friends Uploads</b><span>Addons published by your Steam friends - hotload them like any other</span></a>
    <a href="https://steamcommunity.com/workshop/browse/?appid=4000&amp;browsesort=mysubscriptions&amp;section=readytouseitems"><b>&#128276; My Subscriptions</b><span>Everything you're subscribed to - enable and hotload instantly</span></a>
    <a href="https://steamcommunity.com/workshop/browse/?appid=4000&amp;browsesort=totaluniquesubscribers&amp;section=readytouseitems"><b>&#128293; Most Popular</b><span>All-time most subscribed addons</span></a>
    <a href="https://steamcommunity.com/workshop/browse/?appid=4000&amp;section=collections"><b>&#128230; Collections</b><span>Curated addon packs - paste a collection link to hotload the WHOLE thing</span></a>
</div>
<div class="tip">
    <span class="bolt">&#9889;</span> Open any addon page (<b>steamcommunity.com/sharedfiles/filedetails/?id=...</b>)<br>
    including your <b>friends' addons</b> and whole <b>collections</b> - they all get the <b>HOTLOAD</b> button.<br>
    It appears next to Subscribe, colored to match your accent. Click it and the addon<br>
    downloads + mounts on the whole server instantly. You can also paste a URL or a raw addon ID into the address bar.<br><br>
    <span style="color:#8b978b">Need persistent Google / Steam logins or modern pages? Keep <b>Session &rarr; Keep Logins</b> enabled.<br>
    Using GMod's <b>x86-64 Chromium beta</b> (or <a href="https://github.com/solsticegamestudios/GModPatchTool" target="_self">GModPatchTool</a>) adds full modern browser &amp; HttpOnly cookie support.</span>
</div>
<script>
(function(){
    var pool = @@FEATURED_POOL_JSON@@;
    var currentIds = {};

    function shuffleArr(arr) {
        var copy = arr.slice();
        for (var i = copy.length - 1; i > 0; i--) {
            var j = Math.floor(Math.random() * (i + 1));
            var tmp = copy[i];
            copy[i] = copy[j];
            copy[j] = tmp;
        }
        return copy;
    }

    function renderPool(avoidCurrent) {
        var host = document.getElementById('hotloader_featured');
        if (!host || !pool || pool.length === 0) return;

        var candidates = pool;
        if (avoidCurrent) {
            var unseen = [];
            for (var i = 0; i < pool.length; i++) {
                if (!currentIds[pool[i].id]) { unseen.push(pool[i]); }
            }
            if (unseen.length >= 4) {
                candidates = unseen;
            }
        }

        var picked = shuffleArr(candidates).slice(0, 4);
        var nextIds = {};
        host.innerHTML = '';

        for (var k = 0; k < picked.length; k++) {
            var item = picked[k];
            nextIds[item.id] = true;
            var a = document.createElement('a');
            a.href = 'https://steamcommunity.com/sharedfiles/filedetails/?id=' + item.id;
            var b = document.createElement('b');
            b.textContent = '\u26A1 ' + (item.name || item.id);
            var sp = document.createElement('span');
            sp.textContent = item.desc || '';
            a.appendChild(b);
            a.appendChild(sp);
            host.appendChild(a);
        }
        currentIds = nextIds;
    }

    window.__tbhAddFeaturedItems = function(items) {
        if (!items || !items.length) return;
        var seen = {};
        for (var i = 0; i < pool.length; i++) { seen[pool[i].id] = true; }
        for (var j = 0; j < items.length; j++) {
            var it = items[j];
            if (it && it.id && !seen[it.id]) {
                seen[it.id] = true;
                pool.push(it);
            }
        }
    };

    window.__tbhRenderPool = function(avoidCurrent) {
        renderPool(!!avoidCurrent);
    };

    window.__tbhDoShuffle = function() {
        renderPool(true);
        try { if (window.tbh && tbh.shuffleFeatured) { tbh.shuffleFeatured(); } } catch(e) {}
    };

    renderPool(false);
})();
</script>
</body>
</html>
]==]

local function BuildFeaturedCardsHTML(picks)
    local chunks = {}
    for i = 1, #picks do
        local a = picks[i]
        chunks[#chunks + 1] = '<a href="https://steamcommunity.com/sharedfiles/filedetails/?id='
            .. tostring(a.id)
            .. '"><b>&#9889; ' .. EscapeHTMLText(a.name)
            .. '</b><span>' .. EscapeHTMLText(a.desc) .. '</span></a>'
    end
    return table.concat(chunks, "\n")
end

function TBH.HomeHTML()
    local c = TBH.Colors.accent or Color(94, 168, 62)

    local function cl(v) return math.Clamp(math.floor(v), 0, 255) end
    local function hex(t) return string.format("#%02x%02x%02x", t[1], t[2], t[3]) end
    local function rgba(t, a) return string.format("rgba(%d,%d,%d,%s)", t[1], t[2], t[3], a) end

    local bright  = { cl(c.r * 1.45), cl(c.g * 1.45), cl(c.b * 1.45) }
    local mid     = { cl(c.r * 0.67), cl(c.g * 0.67), cl(c.b * 0.67) }
    local dark    = { cl(c.r * 0.10 + 4), cl(c.g * 0.10 + 4), cl(c.b * 0.10 + 4) }
    local light   = { cl(c.r + (255 - c.r) * 0.72), cl(c.g + (255 - c.g) * 0.72), cl(c.b + (255 - c.b) * 0.72) }
    local bg      = { cl(c.r * 0.11 + 7),  cl(c.g * 0.11 + 9),  cl(c.b * 0.11 + 7) }
    local panel   = { cl(c.r * 0.14 + 12), cl(c.g * 0.14 + 14), cl(c.b * 0.14 + 12) }
    local hover   = { cl(c.r * 0.17 + 14), cl(c.g * 0.17 + 16), cl(c.b * 0.17 + 14) }
    local tipbg   = { cl(c.r * 0.12 + 9),  cl(c.g * 0.12 + 11), cl(c.b * 0.12 + 9) }
    local border  = { cl(c.r * 0.22 + 20), cl(c.g * 0.22 + 22), cl(c.b * 0.22 + 20) }
    local lborder = { cl(c.r * 0.25 + 18), cl(c.g * 0.25 + 20), cl(c.b * 0.25 + 18) }

    local merged = TBH.GetMergedFeaturedPool()
    local initialPicks = {}
    local poolSubset = {}
    for i = 1, math.min(4, #merged) do initialPicks[i] = merged[i] end
    for i = 1, math.min(60, #merged) do poolSubset[i] = merged[i] end

    local featuredHTML = BuildFeaturedCardsHTML(initialPicks)
    local poolJSON = EncodeFeaturedPoolJSON(poolSubset)

    return (string_gsub(HOME_HTML, "@@([%w_]+)@@", {
        ACCENT             = string.format("#%02x%02x%02x", cl(c.r), cl(c.g), cl(c.b)),
        BRIGHT             = hex(bright),
        MID                = hex(mid),
        DARK               = hex(dark),
        LIGHT              = hex(light),
        BG                 = hex(bg),
        PANEL              = hex(panel),
        HOVER              = hex(hover),
        TIPBG              = hex(tipbg),
        BORDER             = hex(border),
        LBORDER            = hex(lborder),
        GLOW               = rgba(bright, ".35"),
        TEXT               = "#e2eae2",
        TEXTDIM            = "#94a094",
        FEATURED_CARDS     = featuredHTML,
        FEATURED_POOL_JSON = poolJSON,
    }))
end

--------------------------------------------------------------------------------
-- Browser view panel
--------------------------------------------------------------------------------

local BrowserCount = 0
local PANEL = {}

function PANEL:Init()
    BrowserCount = BrowserCount + 1
    self.BrowserID = BrowserCount
    self.CurrentURL = ""
    self.CurrentTitle = ""
    self._restoredOrigins = {}
    self._reloadedOrigins = {}

    TBH.BrowserViews = TBH.BrowserViews or {}
    TBH.BrowserViews[self] = true

    local bar = vgui.Create("DPanel", self)
    bar:Dock(TOP)
    bar:SetTall(36)
    bar:DockPadding(4, 5, 4, 5)
    bar.Paint = function(_, w, h)
        draw.RoundedBox(0, 0, 0, w, h, TBH.Colors.bgPanel)
    end
    self.Toolbar = bar

    local function ToolButton(parent, icon, tooltip)
        local btn = vgui.Create("DButton", parent)
        btn:SetImage("icon16/" .. icon .. ".png")
        btn:Dock(LEFT)
        btn:SetWide(34)
        btn:SetTooltip(tooltip)
        btn:SetText("")
        btn:SetColor(TBH.Colors.text)
        btn.Paint = function(b, w, h)
            if b:IsHovered() then
                draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
            end
        end
        return btn
    end

    ToolButton(bar, "arrow_left", "Back").DoClick = function() self:JS("history.back()") end
    ToolButton(bar, "arrow_right", "Forward").DoClick = function() self:JS("history.forward()") end
    ToolButton(bar, "arrow_refresh", "Reload page").DoClick = function()
        if IsValid(self.HTML) then
            local ok = pcall(function() self.HTML:Refresh() end)
            if not ok then self:JS("location.reload()") end
        end
    end
    ToolButton(bar, "house", "Home (Workshop hub)").DoClick = function() self:LoadHome() end
    ToolButton(bar, "application_put", "Open in a separate window (works while the spawnmenu is closed)").DoClick = function()
        TBH.OpenBrowser(self.CurrentURL ~= "" and self.CurrentURL or nil)
    end

    local div = vgui.Create("DPanel", bar)
    div:Dock(LEFT)
    div:SetWide(9)
    div.Paint = function(_, w, h)
        draw.RoundedBox(0, 4, 4, 1, h - 8, TBH.Colors.outline)
    end

    local sessBtn = vgui.Create("DButton", bar)
    sessBtn:Dock(RIGHT)
    sessBtn:SetWide(78)
    sessBtn:DockMargin(4, 0, 0, 0)
    sessBtn:SetText("Session")
    sessBtn:SetFont("TBH.Small")
    sessBtn:SetColor(TBH.Colors.text)
    sessBtn:SetTooltip("Persistent browser login & storage settings")
    sessBtn.Paint = function(b, w, h)
        draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
        if b:IsHovered() then draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline) end
        local dotCol = IsBrowserPersistEnabled() and TBH.Colors.ok or TBH.Colors.dim
        draw.RoundedBox(3, 7, h / 2 - 3, 6, 6, dotCol)
    end
    sessBtn.DoClick = function()
        self:OpenSessionMenu()
    end

    local pinBtn = vgui.Create("DButton", bar)
    pinBtn:Dock(RIGHT)
    pinBtn:SetWide(68)
    pinBtn:DockMargin(4, 0, 0, 0)
    pinBtn:SetText("+ PIN")
    pinBtn:SetFont("TBH.Body")
    pinBtn:SetColor(TBH.Colors.text)
    pinBtn:SetTooltip("Save the addon on this page to your pinned list without hotloading it")
    pinBtn.Paint = function(b, w, h)
        draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.bgPanel2)
        if b:IsHovered() then draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.outline) end
    end
    pinBtn.DoClick = function()
        local id = TBH.ExtractWSID(self.CurrentURL or "")
        if id then
            TBH.PinAddon(id, self.CurrentTitle)
        else
            TBH.NotifyLocally("Open an addon page first, then press + PIN", 3)
        end
    end

    local hotload = vgui.Create("DButton", bar)
    hotload:Dock(RIGHT)
    hotload:SetWide(120)
    hotload:DockMargin(4, 0, 0, 0)
    hotload:SetText("HOTLOAD")
    hotload:SetTooltip("Hotload the addon currently open in this page")
    hotload:SetFont("Trebuchet18")
    hotload:SetColor(Color(14, 26, 12))
    hotload.Paint = function(b, w, h)
        draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.accent)
        if b:IsHovered() then draw.RoundedBox(4, 0, 0, w, h, TBH.Colors.tag) end
    end
    hotload.DoClick = function() self:HotloadCurrentPage() end
    hotload:SetVisible(false)
    self.HotloadBtn = hotload

    self.URL = vgui.Create("DTextEntry", bar)
    self.URL:Dock(FILL)
    self.URL:DockMargin(6, 0, 6, 0)
    self.URL:SetPlaceholderText("Paste a Workshop URL / addon ID, or type search terms and press Enter...")
    self.URL.OnEnter = function(s) self:Navigate(s:GetText()) end

    local chips = vgui.Create("DPanel", self)
    chips:Dock(TOP)
    chips:SetTall(28)
    chips:DockPadding(4, 3, 4, 3)
    chips.Paint = function(_, w, h)
        draw.RoundedBox(0, 0, 0, w, h, TBH.Colors.bg)
        draw.RoundedBox(0, 0, h - 1, w, 1, TBH.Colors.outline)
    end

    local base = "https://steamcommunity.com/workshop/browse/?appid=4000&browsesort="
    local links = {
        { "Home", nil },
        { "Trending", base .. "trend" },
        { "Most popular", base .. "totaluniquesubscribers" },
        { "Newest", base .. "mostrecent" },
        { "Collections", "https://steamcommunity.com/workshop/browse/?appid=4000&section=collections" },
        { "Maps", base .. "trend&requiredtags%5B%5D=Map" },
        { "Dupes", base .. "trend&requiredtags%5B%5D=Dupe" },
    }

    for _, link in ipairs(links) do
        local chip = vgui.Create("DButton", chips)
        chip:Dock(LEFT)
        chip:DockMargin(0, 0, 4, 0)
        chip:SetText(link[1])
        chip:SetFont("TBH.Small")
        chip:SetColor(TBH.Colors.textdim)
        surface.SetFont("TBH.Small")
        chip:SetWide(surface.GetTextSize(link[1]) + 22)
        chip.Paint = function(b, w, h)
            draw.RoundedBox(h / 2, 0, 0, w, h, b:IsHovered() and TBH.Colors.bgPanel2 or TBH.Colors.bgPanel)
        end
        chip.DoClick = function()
            if link[2] then self:Navigate(link[2]) else self:LoadHome() end
        end
    end

    self.HTML = vgui.Create("DHTML", self)
    self.HTML:Dock(FILL)
    pcall(function()
        if self.HTML.SetCookieName then
            self.HTML:SetCookieName("TBH.HotloaderBrowser")
        end
    end)

    local function BindJS()
        pcall(function()
            self.HTML:AddFunction("tbh", "url", function(url, title, isCollection)
                self:OnPageURL(url, title, isCollection)
            end)
            self.HTML:AddFunction("tbh", "hotload", function(id, title, isMap)
                self:OnHotloadID(id, title, isMap)
            end)
            self.HTML:AddFunction("tbh", "saveSession", function(origin, b64)
                self:OnSaveSession(origin, b64)
            end)
            self.HTML:AddFunction("tbh", "markReloaded", function(origin)
                if isstring(origin) and origin ~= "" then
                    self._reloadedOrigins[origin] = true
                end
            end)
            self.HTML:AddFunction("tbh", "shuffleFeatured", function()
                TBH.RefreshRandomFeaturedPool(true, function()
                    if IsValid(self) and self.CurrentURL == "" then
                        self:PushRandomFeaturedCards(false)
                    end
                end)
            end)
        end)
    end
    BindJS()

    self.HTML.OnDocumentReady = function(_, url)
        self:SetStatus("Page loaded: " .. tostring(url))
        BindJS()
        self:UpdateHotloadVisibility(url, false)
        self:JS(TBH.BrowserJS())
        self:RestoreOriginSession(url)
    end

    self.HTML.OnChangeAddressBar = function(_, url)
        if isstring(url) and string_match(url, "^https?://") then
            self.URL:SetText(url)
            self.CurrentURL = url
            self:RecordLastURL(url)
            self:UpdateHotloadVisibility(url, false)
        end
    end

    self.HTML.OnChangeTitle = function(_, title)
        if isstring(title) and title ~= "" then
            self.CurrentTitle = title
            if isfunction(self.OnTitleChange) then self:OnTitleChange(title) end
        end
    end

    self.HTML.OnFinishLoadingDocument = function(_, url)
        if isstring(url) then
            self:SetStatus("Ready - " .. url)
            self:UpdateHotloadVisibility(url, self.IsCollectionPage)
        end
    end

    local status = vgui.Create("DPanel", self)
    status:Dock(BOTTOM)
    status:SetTall(24)
    status.Paint = function(_, w, h)
        draw.RoundedBox(0, 0, 0, w, h, TBH.Colors.bgPanel)
        draw.RoundedBox(0, 0, 0, w, 1, TBH.Colors.outline)
    end

    self.StatusLabel = vgui.Create("DLabel", status)
    self.StatusLabel:Dock(FILL)
    self.StatusLabel:DockMargin(8, 0, 8, 0)
    self.StatusLabel:SetText("Ready")
    self.StatusLabel:SetColor(TBH.Colors.textdim)
    self.StatusLabel:SetFont("DermaDefault")

    self.WorkshopLabel = vgui.Create("DLabel", status)
    self.WorkshopLabel:Dock(RIGHT)
    self.WorkshopLabel:SetText("Hotloader")
    self.WorkshopLabel:SetColor(TBH.Colors.dim)
    self.WorkshopLabel:SizeToContents()
    self.WorkshopLabel:DockMargin(0, 0, 8, 0)

    timer.Create("TBH.Browser" .. self.BrowserID, 1.5, 0, function()
        if not IsValid(self) or not IsValid(self.HTML) then
            timer.Remove("TBH.Browser" .. self.BrowserID)
            return
        end
        BindJS()
        self.HTML:QueueJavascript(TBH.BrowserJS())
    end)

    self:LoadHome()
end

function PANEL:OnRemove()
    timer.Remove("TBH.Browser" .. self.BrowserID)
    if TBH.BrowserViews then TBH.BrowserViews[self] = nil end
    if IsBrowserPersistEnabled() then
        TBH.SaveBrowserSessionVault(true)
    end
end

function PANEL:RecordLastURL(url)
    if not IsBrowserPersistEnabled() then return end
    if not isstring(url) or not string_match(url, "^https?://") then return end
    local vault = LoadBrowserSessionVault()
    if vault.lastURL ~= url then
        vault.lastURL = url
        TBH.SaveBrowserSessionVault(false)
    end
end

function PANEL:RestoreOriginSession(url)
    if not IsValid(self.HTML) or not IsBrowserPersistEnabled() then return end

    local origin = GetOrigin(url)
    if not origin then return end

    local vault = LoadBrowserSessionVault()
    local entry = vault.origins[origin]
    local payload = entry and {
        ls      = entry.ls or {},
        ss      = entry.ss or {},
        cookies = entry.cookies or "",
    } or {}

    local ok, json = pcall(util.TableToJSON, payload, false)
    local b64 = ""
    if ok and isstring(json) and util.Base64Encode then
        b64 = string_gsub(util.Base64Encode(json, true) or "", "[%r%n%s]", "")
    end

    local canReload = not self._reloadedOrigins[origin]
    self._restoredOrigins[origin] = true
    self:JS(string.format(
        "if(window.__tbhRestoreSession){window.__tbhRestoreSession('%s',%s);}",
        b64,
        canReload and "true" or "false"
    ))
end

function PANEL:OnSaveSession(origin, b64)
    if not IsBrowserPersistEnabled() then return end
    if not isstring(origin) or not string_match(origin, "^https?://") then return end
    if not isstring(b64) or b64 == "" then return end

    local json = util.Base64Decode and util.Base64Decode(b64) or nil
    if not isstring(json) or json == "" then return end

    local ok, tbl = pcall(util.JSONToTable, json)
    if not ok or not istable(tbl) then return end

    local vault = LoadBrowserSessionVault()
    local existing = vault.origins[origin] or { ls = {}, ss = {}, cookies = "", updated = 0 }
    local incomingLS = SanitizeKVMap(tbl.ls)
    local incomingSS = SanitizeKVMap(tbl.ss)
    local incomingCookies = isstring(tbl.cookies) and string_sub(tbl.cookies, 1, SESSION_MAX_VAL_BYTES) or ""

    if tbl.restored == true then
        existing.ls = incomingLS
        existing.ss = incomingSS
        existing.cookies = incomingCookies
    else
        for k, v in pairs(incomingLS) do existing.ls[k] = v end
        for k, v in pairs(incomingSS) do existing.ss[k] = v end
        if incomingCookies ~= "" then
            existing.cookies = incomingCookies
        end
    end

    existing.updated = os.time()
    vault.origins[origin] = existing
    TBH.SaveBrowserSessionVault(false)
end

function PANEL:OpenSessionMenu()
    local vault = LoadBrowserSessionVault()
    local originCount = 0
    for _ in pairs(vault.origins or {}) do originCount = originCount + 1 end
    local persist = IsBrowserPersistEnabled()
    local isChromium = IsModernChromiumEngine()

    local menu = DermaMenu()

    local toggleLbl = (persist and "[ON] " or "[OFF] ") .. "Keep Logins Across Restarts"
    menu:AddOption(toggleLbl, function()
        local nextVal = persist and "0" or "1"
        if TBH.CVarBrowserPersist then
            TBH.CVarBrowserPersist:SetString(nextVal)
        else
            RunConsoleCommand("hotloader_browser_persist", nextVal)
        end
        TBH.NotifyLocally("Persistent browser logins " .. (nextVal == "1" and "ENABLED" or "DISABLED"), 1)
    end):SetIcon(persist and "icon16/accept.png" or "icon16/cross.png")

    local hasLast = isstring(vault.lastURL) and string_match(vault.lastURL, "^https?://")
    local reopenOpt = menu:AddOption("Reopen Last Visited Page", function()
        if hasLast then
            self:Navigate(vault.lastURL)
        else
            TBH.NotifyLocally("No previous browser URL saved yet.", 3)
        end
    end)
    reopenOpt:SetIcon("icon16/arrow_redo.png")

    menu:AddOption("Save Current Page Storage Now", function()
        self:JS("if(window.__tbhCaptureStorage){window.__tbhCaptureStorage(true);}")
        timer.Simple(0.2, function()
            TBH.SaveBrowserSessionVault(true)
            TBH.NotifyLocally("Browser session storage flushed to disk.", 1)
        end)
    end):SetIcon("icon16/disk.png")

    menu:AddSpacer()

    menu:AddOption("Clear Saved Logins & Browser Data (" .. originCount .. " site(s))", function()
        Derma_Query(
            "Clear all saved browser logins, cookies, localStorage, and last URL?",
            "Clear Browser Data",
            "Clear Everything", function()
                TBH.ClearBrowserSessionVault()
                TBH.NotifyLocally("Cleared saved Hotloader Browser session data.", 0)
            end,
            "Cancel", function() end
        )
    end):SetIcon("icon16/bin.png")

    menu:AddSpacer()

    local engineLbl = isChromium
        and ("Engine: Chromium/64-bit OK (" .. tostring(BRANCH) .. ")")
        or ("Engine: Legacy 32-bit (" .. tostring(BRANCH) .. ") - Click for login tip")
    menu:AddOption(engineLbl, function()
        Derma_Message(
            "How Hotloader Browser Logins Work:\n\n"
            .. "1. Cookie Profile + Session Vault: Hotloader persists browser cookies and localStorage/sessionStorage to garrysmod/data/hotloader_browser_session.json across restarts.\n"
            .. "2. Important for Google & Steam Login: Modern Google/Steam accounts use HttpOnly auth cookies managed by Chromium itself. If you are on standard 32-bit Garry's Mod instead of the x86-64 Chromium beta (or exit via task manager instead of Quit), GMod's built-in Awesomium engine drops HttpOnly cookies on restart.\n\n"
            .. "Switch Garry's Mod to the 'x86-64 - Chromium + 64-bit binaries' Steam beta + keep 'Keep Logins Across Restarts' enabled for seamless persistent logins.",
            "Browser Login Persistence",
            "OK"
        )
    end):SetIcon(isChromium and "icon16/shield.png" or "icon16/error.png")

    menu:Open()
end

function PANEL:PushRandomFeaturedCards(rerenderNow)
    if not IsValid(self.HTML) or self.CurrentURL ~= "" then return end
    local poolJSON = EncodeFeaturedPoolJSON(TBH.BuildRandomFeaturedPicks(24))
    local code = "try{if(window.__tbhAddFeaturedItems){window.__tbhAddFeaturedItems(" .. poolJSON .. ");}"
    if rerenderNow then
        code = code .. "if(window.__tbhRenderPool){window.__tbhRenderPool(true);}"
    end
    code = code .. "}catch(e){}"
    self:JS(code)
end

function PANEL:UpdateHotloadVisibility(url, isCollection)
    if not IsValid(self.HotloadBtn) then return end

    local canHotload = TBH.CanHotloadBrowserURL(url)
    local parent = self.HotloadBtn:GetParent()

    if not canHotload then
        self.IsCollectionPage = false
        if self.HotloadBtn:IsVisible() then
            self.HotloadBtn:SetVisible(false)
            if IsValid(parent) then parent:InvalidateLayout() end
        end
        return
    end

    local col = isCollection == true
    local changed = (not self.HotloadBtn:IsVisible()) or (self.IsCollectionPage ~= col)
    self.IsCollectionPage = col

    if not self.HotloadBtn:IsVisible() then
        self.HotloadBtn:SetVisible(true)
    end
    self.HotloadBtn:SetText(col and "HOTLOAD COLLECTION" or "HOTLOAD")
    self.HotloadBtn:SetWide(col and 190 or 120)
    self.HotloadBtn:SetTooltip(col
        and "Hotload every addon in this collection, one after another"
        or "Hotload the addon currently open in this page")

    if changed and IsValid(parent) then
        parent:InvalidateLayout()
    end
end

function PANEL:AcquireHTMLFocus()
    if not IsValid(self.HTML) then return end
    self._htmlHasFocus = true

    pcall(function()
        self.HTML:SetKeyboardInputEnabled(true)
        self.HTML:RequestFocus()
    end)

    local sm = TBH.GetSpawnMenuPanel and TBH.GetSpawnMenuPanel(self)
    if IsValid(sm) and self.HTML:HasParent(sm) then
        pcall(function() sm:StartKeyFocus(self.HTML) end)
    end
end

function PANEL:ReleaseHTMLFocus()
    if not self._htmlHasFocus then return end
    self._htmlHasFocus = false

    if IsValid(self.HTML) then
        pcall(function()
            if vgui.GetKeyboardFocus() == self.HTML then
                self.HTML:KillFocus()
            end
        end)
    end

    local sm = TBH.GetSpawnMenuPanel and TBH.GetSpawnMenuPanel(self)
    if IsValid(sm) and IsValid(self.HTML) and self.HTML:HasParent(sm) then
        pcall(function()
            sm:EndKeyFocus(self.HTML)
            sm:SetHangOpen(false)
        end)
    end
end

function PANEL:Think()
    if not IsValid(self.HTML) then return end

    if self._htmlHasFocus and not self:IsVisible() then
        self:ReleaseHTMLFocus()
        return
    end

    local mouseDown = input.IsMouseDown(MOUSE_LEFT)
    if mouseDown and self.HTML:IsHovered() then
        if vgui.GetKeyboardFocus() ~= self.HTML then
            self:AcquireHTMLFocus()
        end
    elseif self._htmlHasFocus and mouseDown and not self.HTML:IsHovered() then
        self:ReleaseHTMLFocus()
    end
end

function PANEL:ApplyTheme()
    if not IsValid(self.HTML) then return end

    local c = TBH.Colors.accent or Color(94, 168, 62)
    self:JS(string.format("if(window.__tbhSetAccent){window.__tbhSetAccent(%d,%d,%d);}", c.r, c.g, c.b))

    if self.CurrentURL == "" then
        self.HTML:SetHTML(TBH.HomeHTML())
    end
end

function PANEL:JS(code)
    if IsValid(self.HTML) then self.HTML:RunJavascript(code) end
end

function PANEL:SetStatus(text)
    if IsValid(self.StatusLabel) then
        self.StatusLabel:SetText(string_sub(tostring(text), 1, 120))
    end
end

function PANEL:LoadHome()
    self.CurrentURL = ""
    self:SetStatus("Home - Workshop hub")
    self:UpdateHotloadVisibility("", false)

    if isfunction(self.OnTitleChange) then self:OnTitleChange("Hotloader Browser") end
    if IsValid(self.HTML) then self.HTML:SetHTML(TBH.HomeHTML()) end
    if IsValid(self.URL) then self.URL:SetText("") end

    TBH.RefreshRandomFeaturedPool(false, function()
        if IsValid(self) and self.CurrentURL == "" then
            self:PushRandomFeaturedCards()
        end
    end)
end

function PANEL:Navigate(text)
    local url = TBH.NormalizeURL(text)

    if not url or not string_match(url, "^https?://") then
        self:SetStatus("Only http/https pages can be opened here")
        return
    end

    self.CurrentURL = url
    self:RecordLastURL(url)
    self:SetStatus("Loading " .. url .. " ...")
    self:UpdateHotloadVisibility(url, false)

    if IsValid(self.HTML) then self.HTML:OpenURL(url) end
    if IsValid(self.URL) then self.URL:SetText(url) end
end

function PANEL:OnPageURL(url, title, isCollection)
    if isstring(url) and string_match(url, "^https?://") then
        self.CurrentURL = url
        self.URL:SetText(url)
        self:RecordLastURL(url)
        self:UpdateHotloadVisibility(url, isCollection)

        if isstring(title) and title ~= "" then
            self.CurrentTitle = title
            if isfunction(self.OnTitleChange) then self:OnTitleChange(title) end
        end
    end
end

function PANEL:OnHotloadID(id, title, isMap)
    local wsid = TBH.ExtractWSID(id)
    if not wsid then
        TBH.NotifyLocally("Browser: could not find an addon id on that page", 2)
        return
    end

    local clean = TBH.CleanWorkshopTitle(title)
    TBH.RequestHotload(wsid, clean or "", isMap == true)
end

function PANEL:HotloadCurrentPage()
    if not TBH.CanHotloadBrowserURL(self.CurrentURL) then
        TBH.NotifyLocally("Open a Workshop addon or collection page first!", 2)
        return
    end

    local wsid = TBH.ExtractWSID(self.CurrentURL) or TBH.ExtractWSID(self.URL:GetText())
    if not wsid then
        TBH.NotifyLocally("Open a Workshop addon page first!", 2)
        return
    end

    local clean = TBH.CleanWorkshopTitle(self.CurrentTitle)
    TBH.RequestHotload(wsid, clean or "")
end

vgui.Register("TBH.BrowserPanel", PANEL, "EditablePanel")

--------------------------------------------------------------------------------
-- Popup browser DFrame
--------------------------------------------------------------------------------

local FRAME = {}

function FRAME:Init()
    self:SetTitle("  Hotloader Browser")
    self:SetSize(math.min(ScrW() - 60, 1060), math.min(ScrH() - 60, 700))
    self:Center()
    self:SetSizable(true)
    self:SetMinWidth(620)
    self:SetMinHeight(400)
    self:MakePopup()

    self.View = vgui.Create("TBH.BrowserPanel", self)
    self.View:Dock(FILL)

    self.View.OnTitleChange = function(_, title)
        self:SetTitle("  " .. string_sub(title, 1, 60))
    end
end

function FRAME:Navigate(text)
    if IsValid(self.View) then self.View:Navigate(text) end
end

function FRAME:OnRemove()
    if TBH.BrowserPanel == self then TBH.BrowserPanel = nil end
end

vgui.Register("TBH.Browser", FRAME, "DFrame")

function TBH.ApplyBrowserTheme()
    for view in pairs(TBH.BrowserViews or {}) do
        if IsValid(view) then
            pcall(function() view:ApplyTheme() end)
        else
            TBH.BrowserViews[view] = nil
        end
    end
end

function TBH.OpenBrowser(url)
    if IsValid(TBH.BrowserPanel) then
        TBH.BrowserPanel:SetVisible(true)
        TBH.BrowserPanel:MoveToFront()
        if url then TBH.BrowserPanel:Navigate(url) end
        return TBH.BrowserPanel
    end

    local frame = vgui.Create("TBH.Browser")
    TBH.BrowserPanel = frame
    if url then frame:Navigate(url) end
    return frame
end

function TBH.OpenBrowserFromMenu(url)
    if IsValid(TBH.HotloaderTab) then
        TBH.HotloaderTab:ShowBrowser(url)
        return TBH.HotloaderTab.Browser
    end

    gui.HideGameUI()

    local frame = TBH.OpenBrowser(url)
    if IsValid(frame) then frame:MoveToFront() end
    return frame
end

concommand.Add("hotloader_browser", function(_, _, args)
    local url = table.concat(args or {}, " ")
    TBH.OpenBrowser(url ~= "" and url or nil)
end)
