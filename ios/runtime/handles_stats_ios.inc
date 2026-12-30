// Appended to handles.c by ios/Makefile (h_wait is renamed h_wait_inner there). Diagnostics, on with RT_WAIT_STATS
// (Settings > Debug > CPU sampler): every Windows wait (WaitForSingleObject/MultipleObjects) and QueryPerformanceCounter
// call, counted by the game code that made it (its return address) and the timeout it asked for; every 30 s the
// commonest are logged as [wait] lines: calls a second, how many found the object ready at once, timed out, and the
// average time spent in the call.
#include <os/lock.h>
typedef struct { uint64_t ret; uint32_t ms, nh; uint64_t calls, ready, timeouts, ns; } WStat;
#define WSTAT_N 1024
static WStat wstat[WSTAT_N];
static os_unfair_lock wstat_mu = OS_UNFAIR_LOCK_INIT;
static uint64_t wstat_t0;
static int wstat_on(void) { static int on = -1; if (on < 0) on = getenv("RT_WAIT_STATS") != NULL; return on; }
static void wstat_add(uint64_t ret, uint32_t ms, uint32_t nh, int ready, int timeout, uint64_t ns, uint64_t now) {
    WStat top[24]; int nt = 0; uint64_t span = 0;
    os_unfair_lock_lock(&wstat_mu);
    uint32_t h = (uint32_t)(((ret * 0x9E3779B97F4A7C15ull) ^ ms) >> 44) % WSTAT_N;
    for (int p = 0; p < 64; p++, h = (h + 1) % WSTAT_N) {
        WStat *s = &wstat[h];
        if (s->calls && (s->ret != ret || s->ms != ms)) continue;
        if (!s->calls) { s->ret = ret; s->ms = ms; s->nh = nh; }
        s->calls++; s->ready += ready; s->timeouts += timeout; s->ns += ns; break;
    }
    if (!wstat_t0) wstat_t0 = now;
    if (now - wstat_t0 >= 30000000000ull) {
        span = now - wstat_t0; wstat_t0 = now;
        for (int i = 0; i < WSTAT_N; i++) {
            if (!wstat[i].calls) continue;
            int k;
            if (nt < 24) k = nt++;
            else if (wstat[i].calls > top[23].calls) k = 23;
            else continue;
            while (k > 0 && top[k - 1].calls < wstat[i].calls) { top[k] = top[k - 1]; k--; }
            top[k] = wstat[i];
        }
        memset(wstat, 0, sizeof wstat);
    }
    os_unfair_lock_unlock(&wstat_mu);
    if (span) {
        double sec = (double)span / 1e9;
        rt_log("[wait] the commonest waits and clock reads over %.0f s (by the game code's return address):\n", sec);
        for (int k = 0; k < nt; k++) {
            WStat *s = &top[k];
            if (s->ms == 0xFFFFFFFEu) { rt_log("[wait] 0x%llx clock read (QueryPerformanceCounter) %.0f/s\n", (unsigned long long)s->ret, s->calls / sec); continue; }
            char t[16]; if (s->ms == 0xFFFFFFFFu) snprintf(t, sizeof t, "forever"); else snprintf(t, sizeof t, "%u ms", s->ms);
            rt_log("[wait] 0x%llx wait on %u, timeout %s: %.0f/s, %.0f%% ready at once, %.0f%% timed out, %.0f us each\n",
                   (unsigned long long)s->ret, s->nh, t, s->calls / sec, 100.0 * s->ready / s->calls, 100.0 * s->timeouts / s->calls, s->ns / 1000.0 / s->calls);
        }
    }
}
uint32_t h_wait(int n, const uint64_t *hs, int all, uint32_t ms) {
    if (!wstat_on()) return h_wait_inner(n, hs, all, ms);
    uint64_t ret = hw_ret; hw_ret = 0;
    uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint32_t r = h_wait_inner(n, hs, all, ms);
    uint64_t e = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    wstat_add(ret, ms, (uint32_t)n, e - t < 20000, r == 0x102, e - t, e);
    return r;
}
void ios_qpc_note(uint64_t ret) {
    if (!wstat_on()) return;
    wstat_add(ret, 0xFFFFFFFEu, 0, 1, 0, 0, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
}
