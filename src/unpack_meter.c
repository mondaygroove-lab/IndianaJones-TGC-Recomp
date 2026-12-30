// What the game unpacks (Oodle), counted: how much, for whom, at what CPU time, and how much of it is the same data as less
// than a minute ago. In log 49 the unpacker took a third of the CPU's work with the player standing still, which only makes
// sense if things are thrown out of a full pool and loaded again. Every OodleLZ_Decompress of the exe comes through here;
// the Makefile renames the DLL's own entry to fw_*.
#include "rt.h"
#include "unpack_meter.h"
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
void fw_oo2core_OodleLZ_Decompress(CPU *c);
// where the exe's helpers (F_1404b26e0, F_1404b2670, F_1404b27e0, F_140693380) are called from: the return address names the user
static const uint64_t from[] = {0x1404b31c2, 0x140696f32, 0x14086eca6, 0x140915bdc, 0x140d5362a, 0x140ddbcd1, 0x140de0aac, 0x140e01cd6, 0x140de0a84,
                                0x140e63b5f, 0x140e63d8d, 0x140e64114, 0x14069331d, 0x1406974f7, 0x140697642};
enum { USERS = sizeof from / sizeof *from + 1, SEEN = 1 << 16 };   // the last user: any other
typedef struct { _Atomic uint64_t calls, bytes, again, ns; } Count;
static Count count[USERS];
static _Atomic uint64_t seen[SEEN];   // the data's hash above, the second it was unpacked in below (16 bits)
static uint64_t hash(uint64_t at, uint64_t n, uint64_t raw) {
    uint64_t h = n * 0x9E3779B97F4A7C15ull ^ raw;
    for (int i = 0; i < 8; i++) { h ^= rd64(at + i * ((n - 8) / 7)); h *= 0xD6E8FEB86659FD93ull; h ^= h >> 32; }   // (eight words spread over it)
    return h;
}
void I_oo2core_9_win64_dll_OodleLZ_Decompress(CPU *c) {
    uint64_t in = c->rcx, n = c->rdx, raw = c->r9, sp = c->rsp; int u = USERS - 1;
    for (int i = 1; i < 64 && u == USERS - 1; i++) {
        uint64_t v = rd64(sp + 8 * i); if (v - 0x140000000ull > 0x3000000ull) continue;
        for (int k = 0; k < USERS - 1; k++) if (v == from[k]) { u = k; break; }
    }
    bool again = false;
    if (in && n >= 64 && n < 1ull << 30) {
        uint64_t h = hash(in, n, raw), s = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000000ull & 0xffff;
        uint64_t old = atomic_exchange_explicit(&seen[h >> 48], (h << 16) | s, memory_order_relaxed);
        again = old >> 16 == (h & 0xffffffffffffull) && ((s - old) & 0xffff) < 60;
    }
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    fw_oo2core_OodleLZ_Decompress(c);
    Count *k = &count[u]; uint64_t got = raw < 1ull << 30 ? raw : 0;
    atomic_fetch_add_explicit(&k->ns, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t0, memory_order_relaxed);
    atomic_fetch_add_explicit(&k->calls, 1, memory_order_relaxed); atomic_fetch_add_explicit(&k->bytes, got, memory_order_relaxed);
    if (again) atomic_fetch_add_explicit(&k->again, got, memory_order_relaxed);
}
void unpack_total(uint64_t *bytes, uint64_t *again, uint64_t *ns) {
    *bytes = *again = *ns = 0;
    for (int i = 0; i < USERS; i++) { *bytes += count[i].bytes; *again += count[i].again; *ns += count[i].ns; }
}
void unpack_line(char *out, size_t size, double seconds) {   // since the last call; one caller
    static uint64_t was[USERS][4]; size_t at = 0; out[0] = 0;
    for (int i = 0; i < USERS; i++) {
        uint64_t v[4] = {count[i].calls, count[i].bytes, count[i].again, count[i].ns}, d[4];
        for (int k = 0; k < 4; k++) { d[k] = v[k] - was[i][k]; was[i][k] = v[k]; }
        if (!d[0] || at >= size) continue;
        at += snprintf(out + at, size - at, "%s%llx: %.0f calls, %.1f MB, %.0f%% of it again, %.0f%% of a core", at ? "; " : "", i < USERS - 1 ? (unsigned long long)from[i] : 0ull,
                       d[0] / seconds, d[1] / 1048576.0 / seconds, d[1] ? 100.0 * d[2] / d[1] : 0.0, d[3] / 1e7 / seconds);
    }
    if (!out[0]) snprintf(out, size, "nothing");
}
