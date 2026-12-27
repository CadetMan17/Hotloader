/*
 * gmaunmount_core.h - engine discovery for gmaunmount (no OS headers, testable offline)
 *
 * Works on a *mapped* filesystem_stdio image (32-bit or 64-bit, same bitness as
 * the process).  Nothing here is hardcoded to a vtable index or an RVA:
 *
 *   1. find the RTTI type descriptor ".?AVFileSystem@Addon@@"
 *   2. -> Complete Object Locator -> vtable of Addon::FileSystem
 *   3. detect the Unmount slot: the slot whose code references the engine's
 *      "Unmounting (%s) '%s'\n" format string
 *
 * If ANY step does not match what we expect, discovery fails with a message and
 * the module refuses to call into the engine (it never guesses).
 */
#ifndef GMAUNMOUNT_CORE_H
#define GMAUNMOUNT_CORE_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdio.h>

#define GM_PTRSZ ((int)sizeof(void *))

#if UINTPTR_MAX == 0xFFFFFFFFu
  /* 32-bit Addon::FileSystem / node layout (verified from filesystem_stdio, x86) */
  #define GM_OFF_LIST    0x0C   /* std::list sentinel ptr inside Addon::FileSystem */
  #define GM_NODE_NAME   0x08   /* std::string inside node                          */
  #define GM_NODE_HANDLE 0x38
  #define GM_NODE_ID     0x40   /* uint64 workshop id                               */
  #define GM_NODE_MINSZ  0x50
#else
  /* 64-bit layout (verified from filesystem_stdio, x64) */
  #define GM_OFF_LIST    0x18
  #define GM_NODE_NAME   0x10
  #define GM_NODE_HANDLE 0x50
  #define GM_NODE_ID     0x58
  #define GM_NODE_MINSZ  0x68
#endif

typedef int (*GM_Readable)(const void *p, size_t n);

typedef struct {
    const uint8_t *start;
    size_t         size;
    uint32_t       chars;
    char           name[9];
} GM_Sec;

typedef struct {
    const uint8_t *base;
    size_t         imgsize;
    GM_Sec         sec[24];
    int            nsec;
    uintptr_t      typedesc;
    uintptr_t      col;
    uintptr_t      vtable;
    int            nslots;
    int            unmount_slot;
    uintptr_t      unmount_fn;
    uintptr_t      instance;
    int            instance_how;   /* 1 = inside IFileSystem object, 2 = static/global */
    size_t         instance_off;
} GM_Engine;

#define GM_SCN_EXEC  0x20000000u
#define GM_SCN_READ  0x40000000u
#define GM_SCN_WRITE 0x80000000u
#define GM_SCN_DISC  0x02000000u

static uint32_t gm_rd32(const void *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t gm_rd64(const void *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static uintptr_t gm_rdp(const void *p) { uintptr_t v; memcpy(&v, p, sizeof v); return v; }

static const uint8_t *gm_find(const uint8_t *h, size_t hl, const void *n, size_t nl)
{
    const uint8_t *nn = (const uint8_t *)n;
    size_t i;
    if (nl == 0 || hl < nl) return NULL;
    for (i = 0; i + nl <= hl; i++) {
        if (h[i] == nn[0] && memcmp(h + i, nn, nl) == 0) return h + i;
    }
    return NULL;
}

static int gm_parse_pe(GM_Engine *e, char *err, size_t en)
{
    const uint8_t *b = e->base;
    uint32_t nt, i;
    uint16_t nsec, optsz, magic;
    const uint8_t *sh;

    if (b[0] != 'M' || b[1] != 'Z') { snprintf(err, en, "not a PE image"); return 0; }
    nt = gm_rd32(b + 0x3C);
    if (gm_rd32(b + nt) != 0x00004550u) { snprintf(err, en, "bad PE signature"); return 0; }
    nsec  = (uint16_t)(b[nt + 6] | (b[nt + 7] << 8));
    optsz = (uint16_t)(b[nt + 20] | (b[nt + 21] << 8));
    magic = (uint16_t)(b[nt + 24] | (b[nt + 25] << 8));
    if ((magic == 0x20B) != (GM_PTRSZ == 8)) {
        snprintf(err, en, "filesystem_stdio is %s but this module is %s-bit",
                 magic == 0x20B ? "64-bit" : "32-bit", GM_PTRSZ == 8 ? "64" : "32");
        return 0;
    }
    e->imgsize = gm_rd32(b + nt + 24 + 56);
    sh = b + nt + 24 + optsz;
    if (nsec > 24) nsec = 24;
    for (i = 0; i < nsec; i++) {
        const uint8_t *s = sh + i * 40;
        GM_Sec *o = &e->sec[i];
        uint32_t vsz = gm_rd32(s + 8), va = gm_rd32(s + 12), raw = gm_rd32(s + 16);
        memcpy(o->name, s, 8); o->name[8] = 0;
        o->size  = vsz ? vsz : raw;
        o->start = b + va;
        o->chars = gm_rd32(s + 36);
    }
    e->nsec = nsec;
    return 1;
}

static int gm_in_exec(const GM_Engine *e, uintptr_t p)
{
    int i;
    for (i = 0; i < e->nsec; i++) {
        const GM_Sec *s = &e->sec[i];
        if ((s->chars & GM_SCN_EXEC) && p >= (uintptr_t)s->start && p < (uintptr_t)s->start + s->size)
            return 1;
    }
    return 0;
}

/* search non-executable, readable, non-discardable sections */
#define GM_FOR_DATA_SECS(e, s, i) \
    for ((i) = 0; (i) < (e)->nsec; (i)++) \
        if (!(((s) = &(e)->sec[i])->chars & (GM_SCN_EXEC | GM_SCN_DISC)) && ((s)->chars & GM_SCN_READ))

static int gm_discover(GM_Engine *e, const uint8_t *base, char *err, size_t en)
{
    static const char RTTI[] = ".?AVFileSystem@Addon@@";
    static const char UNMF[] = "Unmounting (%s) '%s'\n";
    const GM_Sec *s;
    int i, k;
    uintptr_t strva = 0;

    memset(e, 0, sizeof *e);
    e->base = base;
    e->unmount_slot = -1;
    if (!gm_parse_pe(e, err, en)) return 0;

    /* 1. RTTI type descriptor */
    GM_FOR_DATA_SECS(e, s, i) {
        const uint8_t *p = gm_find(s->start, s->size, RTTI, sizeof RTTI);
        if (p) { e->typedesc = (uintptr_t)p - 2 * GM_PTRSZ; break; }
    }
    if (!e->typedesc) { snprintf(err, en, "RTTI for Addon::FileSystem not found"); return 0; }

    /* 2. Complete Object Locator that points at that type descriptor */
    {
        uint32_t key = (GM_PTRSZ == 8) ? (uint32_t)(e->typedesc - (uintptr_t)base) : (uint32_t)e->typedesc;
        uint32_t sig = (GM_PTRSZ == 8) ? 1u : 0u;
        GM_FOR_DATA_SECS(e, s, i) {
            size_t o;
            for (o = 0; o + 16 <= s->size; o += 4) {
                const uint8_t *q = s->start + o;
                if (gm_rd32(q) == sig && gm_rd32(q + 4) == 0 && gm_rd32(q + 12) == key) { e->col = (uintptr_t)q; break; }
            }
            if (e->col) break;
        }
    }
    if (!e->col) { snprintf(err, en, "RTTI locator for Addon::FileSystem not found"); return 0; }

    /* 3. vtable = word after the slot that holds the locator pointer */
    GM_FOR_DATA_SECS(e, s, i) {
        size_t o;
        for (o = 0; o + GM_PTRSZ <= s->size; o += GM_PTRSZ) {
            if (gm_rdp(s->start + o) == e->col) { e->vtable = (uintptr_t)s->start + o + GM_PTRSZ; break; }
        }
        if (e->vtable) break;
    }
    if (!e->vtable) { snprintf(err, en, "vtable for Addon::FileSystem not found"); return 0; }

    while (e->nslots < 128 && gm_in_exec(e, gm_rdp((const void *)(e->vtable + (size_t)e->nslots * GM_PTRSZ))))
        e->nslots++;
    if (e->nslots < 20) { snprintf(err, en, "vtable has only %d slots (unexpected layout)", e->nslots); return 0; }

    /* 4. engine's own unmount log string */
    GM_FOR_DATA_SECS(e, s, i) {
        const uint8_t *p = gm_find(s->start, s->size, UNMF, sizeof UNMF);
        if (p) { strva = (uintptr_t)p; break; }
    }
    if (!strva) { snprintf(err, en, "unmount marker string not found (engine changed?)"); return 0; }

    /* 5. which slot's code references that string? */
    for (k = 0; k < e->nslots; k++) {
        const uint8_t *fn = (const uint8_t *)gm_rdp((const void *)(e->vtable + (size_t)k * GM_PTRSZ));
        size_t o;
        for (o = 0; o < 0x140; o++) {
            int hit = 0;
            if (o >= 4 && fn[o] == 0xCC && fn[o + 1] == 0xCC) break;       /* padding = end of function */
            if (GM_PTRSZ == 4) hit = (gm_rd32(fn + o) == (uint32_t)strva);
            else {
                int32_t disp = (int32_t)gm_rd32(fn + o);
                hit = ((uintptr_t)(fn + o + 4 + disp) == strva);
            }
            if (hit) { e->unmount_slot = k; e->unmount_fn = (uintptr_t)fn; break; }
        }
        if (e->unmount_slot >= 0) break;
    }
    if (e->unmount_slot < 0) { snprintf(err, en, "Unmount slot not identified (engine changed?)"); return 0; }
    return 1;
}

/* locate the live Addon::FileSystem object.  obj = IFileSystem* from CreateInterface. */
static int gm_find_instance(GM_Engine *e, const uint8_t *obj, size_t span, GM_Readable rd)
{
    size_t o;
    const GM_Sec *s;
    int i;

    if (obj) {
        for (o = 0; o < span; o += GM_PTRSZ) {
            if (!rd(obj + o, GM_PTRSZ)) continue;
            if (gm_rdp(obj + o) == e->vtable) {
                e->instance = (uintptr_t)obj + o; e->instance_how = 1; e->instance_off = o;
                return 1;
            }
        }
    }
    /* fallback: static object or global pointer in the module's own data */
    for (i = 0; i < e->nsec; i++) {
        s = &e->sec[i];
        if ((s->chars & (GM_SCN_EXEC | GM_SCN_DISC)) || !(s->chars & GM_SCN_WRITE)) continue;
        for (o = 0; o + GM_PTRSZ <= s->size; o += GM_PTRSZ) {
            uintptr_t v = gm_rdp(s->start + o);
            if (v == e->vtable) { e->instance = (uintptr_t)s->start + o; e->instance_how = 2; e->instance_off = 0; return 1; }
            if (v > 0x10000 && rd((const void *)v, GM_PTRSZ) && gm_rdp((const void *)v) == e->vtable) {
                e->instance = v; e->instance_how = 2; e->instance_off = 0; return 1;
            }
        }
    }
    return 0;
}

/* ---- mounted-addon list ------------------------------------------------ */

typedef struct {
    uintptr_t node;
    uint64_t  id;
    uintptr_t handle;
    char      name[260];
} GM_Node;

/* returns count, or -1 if the list does not look sane (layout mismatch) */
static int gm_collect(const GM_Engine *e, GM_Node *out, int max, GM_Readable rd)
{
    uintptr_t head, node;
    int n = 0, guard = 0;

    if (!rd((const void *)(e->instance + GM_OFF_LIST), GM_PTRSZ)) return -1;
    head = gm_rdp((const void *)(e->instance + GM_OFF_LIST));
    if (!head || !rd((const void *)head, GM_PTRSZ)) return -1;
    node = gm_rdp((const void *)head);

    while (node != head) {
        const uint8_t *nb = (const uint8_t *)node;
        const uint8_t *nm;
        size_t sz, cap, cp;
        if (++guard > 20000 || !node || !rd(nb, GM_NODE_MINSZ)) return -1;
        if (n < max) {
            GM_Node *o = &out[n];
            o->node = node;
            o->id = gm_rd64(nb + GM_NODE_ID);
            o->handle = gm_rdp(nb + GM_NODE_HANDLE);
            sz  = (size_t)gm_rdp(nb + GM_NODE_NAME + 16);
            cap = (size_t)gm_rdp(nb + GM_NODE_NAME + 16 + GM_PTRSZ);
            nm = (cap >= 16) ? (const uint8_t *)gm_rdp(nb + GM_NODE_NAME) : nb + GM_NODE_NAME;
            o->name[0] = 0;
            if (sz < 4096 && cap >= sz && rd(nm, sz + 1)) {
                cp = sz < sizeof o->name - 1 ? sz : sizeof o->name - 1;
                memcpy(o->name, nm, cp); o->name[cp] = 0;
            }
        }
        n++;
        node = gm_rdp(nb);
    }
    return n;
}

/* case-insensitive, slash-insensitive "a ends with b or b ends with a" */
static void gm_norm(const char *in, char *out, size_t on)
{
    size_t i = 0;
    for (; in[i] && i + 1 < on; i++) {
        char c = in[i];
        if (c == '\\') c = '/';
        if (c >= 'A' && c <= 'Z') c = (char)(c + 32);
        out[i] = c;
    }
    out[i] = 0;
}

static int gm_path_match(const char *a, const char *b)
{
    char na[300], nb[300];
    size_t la, lb;
    gm_norm(a, na, sizeof na); gm_norm(b, nb, sizeof nb);
    la = strlen(na); lb = strlen(nb);
    if (!la || !lb) return 0;
    if (la >= lb) return memcmp(na + la - lb, nb, lb) == 0;
    return memcmp(nb + lb - la, na, la) == 0;
}

#endif
