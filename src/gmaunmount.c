/*
 * gmaunmount - unmount Workshop/GMA addons at runtime for Garry's Mod (Hotloader)
 *
 * Builds as gmsv_gmaunmount_<win32|win64>.dll and gmcl_gmaunmount_<win32|win64>.dll
 * (identical binaries, the file name decides the realm).
 *
 * Lua API (all functions return plain values, nothing throws):
 *   gmaunmount.Unmount(wsid | "wsid" | "path/to/addon.gma")  -> dispatched:boolean, detail:string
 *   gmaunmount.List()                                        -> string (engine's mounted GMA list)
 *   gmaunmount.Diag()                                        -> string
 *   gmaunmount.Version()                                     -> string
 */
#define WIN32_LEAN_AND_MEAN
#define __USE_MINGW_ANSI_STDIO 1
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "gmaunmount_core.h"

#define GMU_VERSION "3.0.0"

/* ---- minimal Lua 5.1 / LuaJIT C API, resolved from lua_shared at load ---- */
typedef struct lua_State lua_State;
typedef int (*lua_CFunction)(lua_State *);
#define LUA_GLOBALSINDEX (-10002)
#define LUA_TNUMBER 3
#define LUA_TSTRING 4

static void        (*p_pushboolean)(lua_State *, int);
static void        (*p_pushstring)(lua_State *, const char *);
static void        (*p_pushcclosure)(lua_State *, lua_CFunction, int);
static void        (*p_setfield)(lua_State *, int, const char *);
static void        (*p_createtable)(lua_State *, int, int);
static int         (*p_type)(lua_State *, int);
static double      (*p_tonumber)(lua_State *, int);
static const char *(*p_tolstring)(lua_State *, int, size_t *);

static int load_lua_api(void)
{
    HMODULE m = GetModuleHandleA("lua_shared.dll");
    if (!m) m = GetModuleHandleA("lua_shared_srv.dll");
    if (!m) return 0;
#define LOAD(var, name) { FARPROC f_ = GetProcAddress(m, name); memcpy(&var, &f_, sizeof f_); } if (!var) return 0
    LOAD(p_pushboolean, "lua_pushboolean");
    LOAD(p_pushstring, "lua_pushstring");
    LOAD(p_pushcclosure, "lua_pushcclosure");
    LOAD(p_setfield, "lua_setfield");
    LOAD(p_createtable, "lua_createtable");
    LOAD(p_type, "lua_type");
    LOAD(p_tonumber, "lua_tonumber");
    LOAD(p_tolstring, "lua_tolstring");
#undef LOAD
    return 1;
}

/* ---- safe memory probing -------------------------------------------------- */
static int is_readable(const void *p, size_t n)
{
    MEMORY_BASIC_INFORMATION mbi;
    const uint8_t *a = (const uint8_t *)p;
    const uint8_t *end = a + n;
    if (!p) return 0;
    while (a < end) {
        if (!VirtualQuery(a, &mbi, sizeof mbi)) return 0;
        if (mbi.State != MEM_COMMIT) return 0;
        if (mbi.Protect & (PAGE_NOACCESS | PAGE_GUARD)) return 0;
        a = (const uint8_t *)mbi.BaseAddress + mbi.RegionSize;
    }
    return 1;
}

/* ---- engine state --------------------------------------------------------- */
#ifdef _WIN64
typedef void (*UnmountFn)(void *self, uint64_t id, const char *kind);
#else
typedef void (__attribute__((thiscall)) *UnmountFn)(void *self, uint64_t id, const char *kind);
#endif

typedef void *(*CreateInterfaceFn)(const char *name, int *rc);

static GM_Engine g_eng;
static int       g_ready = 0;
static char      g_err[256] = "not initialised";

static int engine_init(void)
{
    HMODULE fs;
    CreateInterfaceFn ci;
    void *iface;

    if (g_ready) return 1;
    fs = GetModuleHandleA("filesystem_stdio.dll");
    if (!fs) { snprintf(g_err, sizeof g_err, "filesystem_stdio.dll is not loaded"); return 0; }
    if (!gm_discover(&g_eng, (const uint8_t *)fs, g_err, sizeof g_err)) return 0;

    { FARPROC f_ = GetProcAddress(fs, "CreateInterface"); memcpy(&ci, &f_, sizeof f_); }
    iface = ci ? ci("VFileSystem022", NULL) : NULL;
    if (!gm_find_instance(&g_eng, (const uint8_t *)iface, iface ? 0x2000 : 0, is_readable)) {
        snprintf(g_err, sizeof g_err, "Addon::FileSystem instance not found");
        return 0;
    }
    g_ready = 1;
    snprintf(g_err, sizeof g_err, "ok");
    return 1;
}

/* ---- Lua helpers --------------------------------------------------------- */
static int ret2(lua_State *L, int ok, const char *msg)
{
    p_pushboolean(L, ok);
    p_pushstring(L, msg);
    return 2;
}

static int all_digits(const char *s)
{
    size_t i, n = strlen(s);
    if (!n) return 0;
    for (i = 0; i < n; i++) if (s[i] < '0' || s[i] > '9') return 0;
    return 1;
}

/* digits directly before ".gma" in a file name, e.g. cache/workshop/123456.gma */
static uint64_t id_from_filename(const char *path)
{
    const char *dot = strrchr(path, '.');
    const char *p;
    if (!dot || _stricmp(dot, ".gma") != 0) return 0;
    p = dot;
    while (p > path && p[-1] >= '0' && p[-1] <= '9') p--;
    if (p == dot) return 0;
    return strtoull(p, NULL, 10);
}

#define MAXN 4096
static GM_Node g_nodes[MAXN];

static int l_unmount(lua_State *L)
{
    char msg[400];
    int n, i, found = -1;
    uint64_t id = 0;
    const char *path = NULL;
    int t = p_type(L, 1);

    if (!engine_init()) { snprintf(msg, sizeof msg, "engine not ready: %s", g_err); return ret2(L, 0, msg); }

    if (t == LUA_TNUMBER) {
        id = (uint64_t)p_tonumber(L, 1);
    } else if (t == LUA_TSTRING) {
        const char *s = p_tolstring(L, 1, NULL);
        if (s && all_digits(s)) id = strtoull(s, NULL, 10); else path = s;
    }
    if (!id && !path) return ret2(L, 0, "expected a workshop id or a .gma path");

    n = gm_collect(&g_eng, g_nodes, MAXN, is_readable);
    if (n < 0) return ret2(L, 0, "engine addon list unreadable (layout mismatch) - refusing to touch it");

    if (path) {
        for (i = 0; i < n && i < MAXN; i++)
            if (g_nodes[i].name[0] && gm_path_match(g_nodes[i].name, path)) { found = i; break; }
        if (found < 0) {
            id = id_from_filename(path);
        } else {
            id = g_nodes[found].id;
            if (!id) {
                snprintf(msg, sizeof msg, "'%s' is mounted but has no workshop id; the engine cannot unmount it by id", g_nodes[found].name);
                return ret2(L, 0, msg);
            }
        }
    }
    if (id && found < 0) {
        for (i = 0; i < n && i < MAXN; i++) if (g_nodes[i].id == id) { found = i; break; }
    }
    if (found < 0) {
        snprintf(msg, sizeof msg, "not in the engine's mounted addon list (%d entries)", n);
        return ret2(L, 0, msg);
    }

    ((UnmountFn)g_eng.unmount_fn)((void *)g_eng.instance, id, "hotloader");

    n = gm_collect(&g_eng, g_nodes, MAXN, is_readable);
    if (n >= 0) {
        for (i = 0; i < n && i < MAXN; i++) {
            if (g_nodes[i].id == id) {
                snprintf(msg, sizeof msg, "engine kept wsid %llu mounted", (unsigned long long)id);
                return ret2(L, 0, msg);
            }
        }
    }
    snprintf(msg, sizeof msg, "unmounted wsid %llu", (unsigned long long)id);
    return ret2(L, 1, msg);
}

static int l_list(lua_State *L)
{
    static char buf[MAXN > 64 ? 32768 : 4096];
    size_t len = 0;
    int n, i;
    if (!engine_init()) { snprintf(buf, sizeof buf, "engine not ready: %s", g_err); p_pushstring(L, buf); return 1; }
    n = gm_collect(&g_eng, g_nodes, MAXN, is_readable);
    if (n < 0) { p_pushstring(L, "list unreadable (layout mismatch)"); return 1; }
    len += snprintf(buf + len, sizeof buf - len, "%d mounted addon file(s)\n", n);
    for (i = 0; i < n && i < MAXN && len + 400 < sizeof buf; i++)
        len += snprintf(buf + len, sizeof buf - len, "  id=%llu handle=%llx  %s\n",
                        (unsigned long long)g_nodes[i].id, (unsigned long long)g_nodes[i].handle, g_nodes[i].name);
    p_pushstring(L, buf);
    return 1;
}

static int l_diag(lua_State *L)
{
    static char buf[1024];
    if (!engine_init()) {
        snprintf(buf, sizeof buf, "gmaunmount %s (%d-bit): NOT READY - %s", GMU_VERSION, GM_PTRSZ * 8, g_err);
    } else {
        int n = gm_collect(&g_eng, g_nodes, MAXN, is_readable);
        snprintf(buf, sizeof buf,
                 "gmaunmount %s (%d-bit): ready\n  filesystem_stdio base=%p  Addon::FileSystem vtable=+0x%llx (%d slots)\n"
                 "  Unmount = slot %d (auto-detected)  instance=%s+0x%llx  mounted files in list=%d",
                 GMU_VERSION, GM_PTRSZ * 8, (void *)g_eng.base,
                 (unsigned long long)(g_eng.vtable - (uintptr_t)g_eng.base), g_eng.nslots, g_eng.unmount_slot,
                 g_eng.instance_how == 1 ? "IFileSystem" : "module-data", (unsigned long long)g_eng.instance_off, n);
    }
    p_pushstring(L, buf);
    return 1;
}

static int l_version(lua_State *L) { p_pushstring(L, GMU_VERSION); return 1; }

static void reg(lua_State *L, const char *name, lua_CFunction f)
{
    p_pushcclosure(L, f, 0);
    p_setfield(L, -2, name);
}

__declspec(dllexport) int gmod13_open(lua_State *L)
{
    if (!load_lua_api()) return 0;   /* never raise from here; Lua just sees no module */
    p_createtable(L, 0, 4);
    reg(L, "Unmount", l_unmount);
    reg(L, "List", l_list);
    reg(L, "Diag", l_diag);
    reg(L, "Version", l_version);
    p_setfield(L, LUA_GLOBALSINDEX, "gmaunmount");
    return 0;
}

__declspec(dllexport) int gmod13_close(lua_State *L)
{
    (void)L;
    return 0;
}
