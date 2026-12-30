// Indy's MOTOR (id Tech 7) reaches command buffers, submission, the swap chain and render passes through vulkan-1.dll
// itself, where DOOM The Dark Ages' renderer patches id Tech 8's call sites (patches.txt there). So the same functions
// are answered here at the Vulkan entry points:
//
//   vkBeginCommandBuffer / vkEndCommandBuffer   rn_cmd_open / rn_cmd_close (rn_frame.m)
//   vkQueueSubmit                               rn_engine_submit (rn_frame.m)
//   vkAcquireNextImageKHR / vkQueuePresentKHR   rn_swapchain_acquire / rn_swapchain_present (rn_swap.m)
//
// id Tech 8 renders with dynamic rendering (VkRenderingInfo, rn_begin_rendering in rn_pass.m). MOTOR still uses render
// pass objects: a VkRenderPass keeps its attachments' formats and load / store ops, a VkFramebuffer its image views
// (or none, when it is imageless: the views then come with vkCmdBeginRenderPass), and vkCmdBeginRenderPass turns the
// two into the VkRenderingInfo rn_begin_rendering takes. Only the first subpass is drawn: vkCmdNextSubpass logs.
#import <Metal/Metal.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/param.h>
#include <os/proc.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_pipeline.h"
#include "rn_vk_indy.h"
#include <stdatomic.h>

uint64_t rn_engine_submit(uint32_t count, uint64_t submits, uint64_t fence);
uint64_t rn_swapchain_acquire(uint64_t swapchain, uint64_t semaphore, uint64_t fence, uint64_t index);
uint64_t rn_swapchain_present(uint64_t queue, uint64_t info);
void rn_cmd_open(uint64_t token);
void rn_cmd_close(uint64_t token);
void rn_begin_rendering(uint64_t token, uint64_t info);
void rn_end_rendering(uint64_t token);

// ---------------- the engine's memory pools on iOS ----------------
// An iPhone's GPU and CPU memory count against one limit for the app (8 GB on an A19 Pro, with the increased memory
// limit), and the first phone run passed 7.8 GB two seconds in. The game has settings for a machine that shares its
// memory: on a Steam Deck, F_140cb20a0 sets the texture pool to 1024 MB and the world geometry's capacity (one buffer,
// made whole) to 768 MB. The same two here, not the whole of its Deck mode, which also picks XeSS. Written into the
// settings' values as the engine reads them (an idCVar's int, at its internal pointer + 8): the launch line's +set may not
// change the second (a cheat setting). RT_RN_DECK_POOLS=0 / 1: off / on, also on a Mac.
enum { CV_POOL_SIZE = 0x1444fb990, CV_POOL_OVERRIDE = 0x1444fb4b0, CV_POOL_HEADROOM = 0x1444fa830, CV_GEO_CAPACITY = 0x1444f8b60, CV_GEO_SIZE = 0x1444f7150,
       CV_STREAM_CACHE = 0x143eb64c0, CV_ATLAS_W = 0x1444ccb20, CV_ATLAS_H = 0x1444ccbb0,
       CV_ATLAS_TILE = 0x1444ccc40, CV_TERRAIN = 0x1444f4ad0, CV_JOINTS = 0x1444f76b0 };
static int32_t cvar_int(uint64_t cv) { uint64_t in = rd64(cv); return in ? (int32_t)rd32(in + 8) : 0; }
static void cvar_cap(uint64_t cv, int32_t most) { uint64_t in = rd64(cv); if (in && (int32_t)rd32(in + 8) > most) wr32(in + 8, (uint32_t)most); }
void ind_pools_log(const char *when) {
    RN_LOG("pools (%s): textures %d MB (forced to %d, up to %d kept free), geometry %d of %d MB, file cache %d MB, shadow atlas %dx%d (tiles %d), terrain cache %d, joints %d\n", when, cvar_int(CV_POOL_SIZE),
           cvar_int(CV_POOL_OVERRIDE), cvar_int(CV_POOL_HEADROOM), cvar_int(CV_GEO_SIZE), cvar_int(CV_GEO_CAPACITY), cvar_int(CV_STREAM_CACHE), cvar_int(CV_ATLAS_W), cvar_int(CV_ATLAS_H),
           cvar_int(CV_ATLAS_TILE), cvar_int(CV_TERRAIN), cvar_int(CV_JOINTS));
}
// The shadow maps' atlas at 4096x4096 in tiles of 1024, the size the game uses beside ray traced shadows (pt_shadowAtlas*),
// instead of 8192x8192 in tiles of 2048. The video settings may write it again, so it is held at each present: the engine
// compares its atlas with the settings every frame (F_140c1e0f0) and makes both anew on a difference or a changed tile size
// (0x40000 in the setting's flags, + 0x40).
// The render scale and the frame rate limit, chosen on the phone (src/ios/touch_controls.m). rs_forceResolution holds the
// engine's scale (F_140cdca20 reads it each frame, over its dynamic resolution, 0 for none); the engine's own table of
// scales ends at 0.5. The video settings write it too (F_141ed0e10), so it is written again at each present.
_Atomic int ind_render_pct, ind_fps_cap, ind_cool_on, ind_cool_pct, ind_cool_fps;
_Atomic uint32_t ind_menu_w;
_Atomic uint64_t ind_screen_want; _Atomic int ind_screen_said;
static _Atomic uint32_t shown_w, shown_h;
void ind_render_now(int *w, int *h, int *pct) {
    uint64_t rs = shown_w ? rd64(0x1449c1340) : 0; float f = 0; uint32_t bits = rs ? rd32(rs + 0x24) : 0; memcpy(&f, &bits, 4);
    *w = (int)shown_w; *h = (int)shown_h; *pct = f > 0 && f <= 1 ? (int)(f * 100 + 0.5f) : 0;
}
// The game remakes its render targets when their sizes aren't those the window asks for, after a wait for the whole GPU.
// Under a height of 360 / r_augmentAuraBlurRadiusScale (0.5: 720 lines) it makes the two for the glow around marked things
// two thirds as high (F_140cb97d0, at 140cbc8c4), but expects them at full height (F_140cb7670, at 140cb8d42): on a screen
// size of 1368x630 it found them wrong and waited at every frame. The setting is raised until the height isn't under it.
enum { CV_AURA_SCALE = 0x1444e0cf0 };
static void aura_scale(uint32_t h) {
    uint64_t in = rd64(CV_AURA_SCALE); if (!in || h < 200) return;
    uint32_t drawn = rd32(0x1444df5d0); if (drawn >= 200 && drawn < h) h = drawn;   // (the render size's height)
    float f = h < 720 ? 360.0f / (float)h * 1.001f : 0.5f; uint32_t bits; memcpy(&bits, &f, 4);
    if (rd32(in + 0xc) != bits) { wr32(in + 0xc, bits); RN_LOG("render targets: glow scale %.3f for %u lines\n", f, h); }
}
// Textures arriving late. Two causes on a phone: a pool of 512 MB throws out what is needed again a turn of the head later
// (pool_policy.h gives it a second heap where there is room), and the game lets textures in by the frame, at a rate meant
// for 60 frames a second: at 25 they took more than twice as long. Its own limits while a level is loaded in advance are 512
// at a time, and its request list has room for that (F_140d75270). What is on its way at once is held to 160 MB (was 512).
#if TARGET_OS_IPHONE
#include "../ios/pool_policy.h"
enum { CV_READ_AHEAD = 0x1444fac50, CV_READ_AHEAD_MB = 0x1444fad70, CV_ALLOCS = 0x1444fab30, CV_DEFICIT = 0x1444fb040, CV_TEXTURE_MOST = 0x1444faaa0 };
static _Atomic uint64_t pool_give_until;   // the SCREEN button waits for the room (screen_change)
static _Atomic int pool_now;
static bool rays_room;
static void cvar_set(uint64_t cv, int32_t v) { uint64_t in = rd64(cv); if (in && (int32_t)rd32(in + 8) != v) wr32(in + 8, (uint32_t)v); }
// How full the shadow atlas is (its allocator, F_140cef550: a list of tiles, 0xe0 each, the least recently used first, those of
// this frame from +0x28 on; a tile's size is the atlas's tile size >> its byte +0xc0). With no tile left even at the smallest
// size, F_140cf03b0 leaves out a light that has no shadow yet, and it comes on once there is one. The most of 10 looks, in %.
static void atlas_look(bool say) {
    static uint32_t most_now, most_all, most_tiles; uint64_t a = rd64(0x144a71b98);
    if (a > 0x10000) {
        uint64_t list = rd64(a + 0x78); uint32_t w = rd32(a), h = rd32(a + 4), size = rd32(a + 8), first = rd32(a + 0x28), cap = rd32(a + 0x10);
        uint64_t all = 0, now = 0; uint32_t n = 0; bool in = false;
        if (list > 0x10000 && w && h && size && cap <= 4096)
            for (uint32_t i = rd32(a + 0x20); i < cap && n < cap; n++) {
                uint64_t t = list + i * 0xe0ull; uint32_t mip = rd32(t + 0xc0) & 0xff, side = mip < 8 ? size >> mip : 0;
                in |= i == first; all += (uint64_t)side * side; if (in) now += (uint64_t)side * side;
                i = rd32(t + 0xa4) & 0xffff;
            }
        if (n) {
            uint32_t pa = (uint32_t)(all * 100 / ((uint64_t)w * h)), pn = (uint32_t)(now * 100 / ((uint64_t)w * h));
            most_all = MAX(most_all, pa); most_now = MAX(most_now, pn); most_tiles = MAX(most_tiles, n);
        }
    }
    if (say) { RN_LOG("shadow atlas: at most %u%% used by one frame, %u%% with the shadows it keeps, %u tiles\n", most_now, most_all, most_tiles); most_now = most_all = most_tiles = 0; }
}
// The light in fog as on Low while COOL is on: 3 ms of GPU time a frame on an iPhone Duo (log 38). The game's own value comes
// back with COOL off. (MEASURE changes it itself)
enum { CV_FOG = 0x1444d01f0 };   // r_lightScatteringQuality
static void fog_hold(void) {
#if TARGET_OS_IPHONE
    extern _Atomic int ind_measure; static int32_t own = -1; if (ind_measure == 2 || rd32(0x144c6c514) != 2) return;
    int32_t v = cvar_int(CV_FOG);
    if (ind_cool_on && v > 0 && v < 8) { own = v; cvar_set(CV_FOG, 0); static int said; if (said++ < 10) RN_LOG("light in fog: as on Low (the game's: %d)\n", v); }
    else if (!ind_cool_on && own > 0) { if (!v) cvar_set(CV_FOG, own); own = -1; RN_LOG("light in fog: the game's own again\n"); }
#endif
}
// The texture memory is always full on a phone, and then a longer queue can also mean the same textures thrown out and loaded
// again sooner. So while most of what is unpacked is what was unpacked less than a minute ago, the queues are the game's own
// (calm); once most of it is new (another room), the long ones again.
static _Atomic int stream_test;   // MEASURE: 1 the long queues whatever is unpacked
static bool stream_calm(uint64_t now) {
    extern void unpack_total(uint64_t *, uint64_t *, uint64_t *);
    static uint64_t t0, b0, a0, since; static bool calm; static int said; uint64_t b, a, ns; unpack_total(&b, &a, &ns);
    if (rd32(0x144c6c514) != 2) { t0 = 0; calm = false; return false; }
    if (!t0) { t0 = since = now; b0 = b; a0 = a; }
    double s = (now - t0) / 1e9, mb = (b - b0) / 1048576.0, again = b > b0 ? (double)(a - a0) / (b - b0) : 0;
    if (s >= 2 && mb >= 4) {
        bool want = calm ? again > 0.3 : again > 0.6 && mb / s > 8 && now - since > 10000000000ull;
        if (want != calm) { calm = want; since = now; if (said++ < 60) RN_LOG("textures: %.0f MB a second unpacked, %.0f%% of it again: %s\n", mb / s, again * 100, calm ? "the game's own pace" : "the fast pace"); }
        t0 = now; b0 = b; a0 = a;
    }
    return calm && stream_test != 1;
}
static void textures_hold(void) {
    static uint64_t next; static PoolPolicy p; uint64_t now = rn_now(); if (!pool_now || now < next) return;
    next = now + 500000000ull;
    fog_hold();
    static const uint64_t cv[4] = {CV_READ_AHEAD, CV_READ_AHEAD_MB, CV_ALLOCS, CV_DEFICIT}; static const int32_t fast[4] = {160, 160, 80, 128};
    static int32_t own[4]; static bool have;
    if (!have) { have = true; for (int i = 0; i < 4; i++) own[i] = cvar_int(cv[i]); RN_LOG("textures: the game's own queue %d (%d MB), %d new a frame, %d wanted looked at\n", own[0], own[1], own[2], own[3]); }
    bool calm = stream_calm(now);
    for (int i = 0; i < 4; i++) cvar_set(cv[i], calm && own[i] > 0 && own[i] < fast[i] ? own[i] : fast[i]);
    cvar_set(0x143f04370, 90);   // r_staticShadowsMaxFramesWaitForGeometry: 180 frames, 3 s at the 60 a second it is meant for; the same at 30
    uint32_t left = (uint32_t)(os_proc_available_memory() >> 20);
    int size = pool_policy(&p, (int)rd32(0x144c6c514), left, now < pool_give_until || rays_room);   // (rays need the room the second heap takes)
    if (size != pool_now) { RN_LOG("textures: memory for them %d -> %d MB (%u MB left before iOS's limit)\n", pool_now, size, left); pool_now = size; }
    cvar_set(CV_POOL_OVERRIDE, size);
    // How full it is, every 5 s in a level: the streamer's own counts (F_140d79a80 throws textures out once what is in use,
    // the new one and the part kept free pass the size)
    static int n; enum { STREAMER = 0x144a7a2f0 };
    if (rd32(0x144c6c514) == 2) atlas_look(n % 10 == 9);
    if (rd32(0x144c6c514) == 2 && ++n % 10 == 0)
        RN_LOG("textures: %d of %d MB in use, %d kept free, blocks up to %d%s\n", (int)(rd64(STREAMER + 0x2a488) >> 20), (int)(rd64(STREAMER + 0x2a480) >> 20),
               (int)(rd32(STREAMER + 0x2a46c) >> 20), (int)(rd32(STREAMER + 0x2a468) >> 20), rd32(STREAMER + 0x2a458) == 5 ? ", being made smaller" : "");
}
// the RAYS button (rn_rt.m)
static void rays(void) {
    enum { CV_RAYS_FLUSH = 0x144465d30 };   // r_accelerationStructurePoolFlush: 0 but while a switch lets go of what there is
    extern int rn_rays_tick(int state, uint32_t left); extern _Atomic int ind_rays_on, ind_rays_state;
    rays_room = ind_rays_on && ind_rays_state >= 0;
    static bool held; int f = rn_rays_tick((int)rd32(0x144c6c514), (uint32_t)(os_proc_available_memory() >> 20));
    if (f || held) cvar_set(CV_RAYS_FLUSH, f);
    held = f;
}
// The game keeps its picture 16:9 with black bars (r_letterBoxType 1, its video setting), a quarter of a Duo's screen, folded
// or open. On a picture less wide than that its own override says no bars (0; -1 none), read for every view (at 140b87aaf).
// Cutscenes write it back to -1, so it is held. A wider screen (an iPhone Air) keeps the game's setting.
static void no_bars(uint32_t w, uint32_t h) {
    enum { CV_BARS = 0x1444e1070 };   // r_letterBoxTypeOverride
    static int was = -1; int want = w && h && (uint64_t)w * 9 < (uint64_t)h * 16 - 16 ? 0 : -1;
    if (want != was) RN_LOG("black bars: %s (%ux%u)\n", want ? "as the game sets them" : "none, the picture is less wide than 16:9", w, h);
    if (!want || want != was) cvar_set(CV_BARS, want);
    was = want;
}
// the GPU stalled (rn_swap.m): the second heap goes back, for good. False: there is none
bool ind_textures_give(void) { if (pool_now <= POOL_ONE) return false; pool_give_until = UINT64_MAX; return true; }
#else
#define textures_hold() ((void)0)
#define rays() ((void)0)
#define no_bars(w, h) ((void)0)
bool ind_textures_give(void) { return false; }
#endif
// RENDER auto, with a frame rate limit: a frame the GPU doesn't finish in time is shown a refresh or more late, and a level
// where it needs 32 of the 33 ms of 30 a second does that all the time (a Duo's log: 24 to 26 frames a second, uneven). So the
// 3D is drawn at 90, then 80 % of the size while the GPU is over 92 % of the time, and larger again after 10 s under what the
// larger size would need. Few steps: the engine makes its render targets anew for each. 0: the full size.
static _Atomic int cap_now;   // the limit in force
double ind_present_hold(void) { int c = cap_now; return c > 0 && c <= 40 ? 0.97 / c : 0; }   // rn_swap.m: how long a picture stays up at least
static int steady_scale(void) {
#if TARGET_OS_IPHONE
    extern _Atomic uint64_t rn_gpu_all_ns;
    static const int scale[3] = {0, 90, 80};
    static uint64_t t0, busy0; static uint32_t frames; static int step, over, under;
    uint64_t now = rn_now(), busy = rn_gpu_all_ns; int cap = cap_now;
    extern _Atomic int ind_measure;
    if (ind_measure == 1 || ind_measure == 2) { t0 = 0; return scale[step]; }
    if (rd32(0x144c6c514) != 2 || cap <= 0) { t0 = 0; over = under = 0; return cap > 0 ? scale[step] : (step = 0); }
    if (!t0 || now - t0 > 3000000000ull) { t0 = now; busy0 = busy; frames = 0; return scale[step]; }
    frames++;
    if (now - t0 < 1000000000ull) return scale[step];
    double ms = (double)(busy - busy0) / 1e6 / frames, room = 1000.0 / cap;
    t0 = now; busy0 = busy; frames = 0;
    over = ms > room * 0.92 ? over + 1 : 0; under = ms < room * 0.72 ? under + 1 : 0;
    int was = step;
    if (over >= 10 && step < 2) step++;   // (10 s without a break: the size is the last thing to go)
    else if (under >= 10 && step) step--;
    if (step != was) { over = under = 0; static int said; if (said++ < 40) RN_LOG("steady: the GPU needs %.1f of %.1f ms a frame: the 3D at %d%%\n", ms, room, step ? scale[step] : 100); }
    return scale[step];
#else
    return 0;
#endif
}
// The MEASURE button (src/ios/touch_controls.m): what each effect costs, on this phone and in this place. One is left out at a
// time, normal pictures before and after it to compare with (a warming GPU gets slower), without a frame rate limit (a GPU
// that has time runs at a lower clock) and with the 3D's size held. The log gets the milliseconds a frame each one saves.
_Atomic int ind_measure;   // 0 no, 1 asked for, 2 running, 3 done
const char *_Atomic ind_measure_name;   // what is left out now, for the screen
#if TARGET_OS_IPHONE
#include <sys/resource.h>
_Atomic uint64_t ind_frames;   // (for the log)
static int measure_pct;   // the render scale held meanwhile
// The energy the CPU took for this app so far, in joules (0: iOS does not say), and the fast cores' part of it
int proc_pid_rusage(int pid, int flavor, void *buffer);
double ind_cpu_joules(double *fast) {
    struct rusage_info_v6 r; memset(&r, 0, sizeof r); if (proc_pid_rusage(getpid(), RUSAGE_INFO_V6, &r)) return 0;
    if (fast) *fast = r.ri_penergy_nj / 1e9; return r.ri_energy_nj / 1e9;
}
static double cpu_ms(void) { struct rusage u; getrusage(RUSAGE_SELF, &u); return (u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1e3 + (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e3; }
// The SHADOWS button: how often a lamp's shadow with something moving in it is drawn again. The engine lets it wait so many
// frames by its size (r_shadowMaxStaleFrames: 0,0,1,2,2, read at 140ce4509); 1 and 2 frames more each here. Not the sun's and
// the moon's: nothing was found that reads their table (0x1444ea198).
_Atomic int ind_shadows;        // 0 as the game has it, 1 half as often, 2 a third
static int shadows_test = -1;   // MEASURE's own, -1 none
static void shadows_hold(void) {
    enum { TABLE = 0x143f03f68, N = 5 };
    static uint32_t was[N]; static int now; int want = shadows_test >= 0 ? shadows_test : ind_shadows;
    if (want == now) return;
    for (int i = 0; i < N; i++) {
        if (!now) was[i] = rd32(TABLE + 4 * i);
        if (was[i] <= 60) wr32(TABLE + 4 * i, was[i] + (uint32_t)want);
    }
    static int said; if (said++ < 40) RN_LOG("shadows: may wait %u,%u,%u,%u,%u frames (%s)\n", rd32(TABLE), rd32(TABLE + 4), rd32(TABLE + 8), rd32(TABLE + 12), rd32(TABLE + 16),
                             want == 2 ? "a third as often" : want ? "half as often" : "as the game has it");
    now = want;
}
// The workers go first in line in a level, until iOS calls the phone's heat serious: then it saves nothing and only adds to it
#include "../frame_deadline.h"
extern _Atomic int ind_surfaces_ask; bool rn_surfaces_ready(int kind); void rn_surfaces_tick(void);   // rn_pipeline.m
static _Atomic int workers_test = -1, deadline_test = -1;   // MEASURE's own, -1 none
// Around the engine's present (rn_vk.m): its waits are not the frame's work. 28 ms for the work: some room under 33.3
void ind_present_begin(void) { if (deadline_test != 2) frame_deadline_end(); }
void ind_present_end(void) { if (rd32(0x144c6c514) == 2 || frame_deadline_threads()) frame_deadline_begin(deadline_test == 2 ? 33333333 : 28000000); }
static void *workers_first(void *arg) {
    (void)arg; pthread_setname_np("workers first"); void rn_workers_sync(bool on); bool on = false; uint64_t last = 0;
    for (;; usleep(250000)) { @autoreleasepool {
        int test = workers_test; uint64_t now = rn_now();
        bool want = rd32(0x144c6c514) == 2 && (test >= 0 ? test : NSProcessInfo.processInfo.thermalState < NSProcessInfoThermalStateSerious);
        // (the deadline on until iOS calls the heat critical: without it the game falls to half its speed)
        int due = deadline_test; frame_deadline_set(rd32(0x144c6c514) == 2 && (due >= 0 ? due : NSProcessInfo.processInfo.thermalState < NSProcessInfoThermalStateCritical));
        if (want == on && (!want || now - last < 3000000000ull)) continue;
        rn_workers_sync(want); on = want; last = now;
    } }
    return NULL;
}
enum { SHADOW_STEP = 1, WORKER_STEP = 2, DEADLINE_STEP = 3, SURFACE_STEP = 4, STREAM_STEP = 5 };   // in place of a setting's address: the button's steps
// a setting's value: its int, or its bits as a decimal
static int32_t setting(uint64_t at, bool real) { if (at == SHADOW_STEP) return shadows_test; if (at == WORKER_STEP) return workers_test; if (at == DEADLINE_STEP) return deadline_test; if (at == SURFACE_STEP) return ind_surfaces_ask; if (at == STREAM_STEP) return stream_test; uint64_t in = rd64(at); return in ? (int32_t)rd32(in + (real ? 0xc : 8)) : 0; }
static void setting_put(uint64_t at, bool real, int32_t v) { if (at == SHADOW_STEP) { shadows_test = v; shadows_hold(); return; } if (at == WORKER_STEP) { workers_test = v; return; } if (at == DEADLINE_STEP) { deadline_test = v; return; } if (at == SURFACE_STEP) { ind_surfaces_ask = v; return; } if (at == STREAM_STEP) { stream_test = v; return; } uint64_t in = rd64(at); if (in && (int32_t)rd32(in + (real ? 0xc : 8)) != v) wr32(in + (real ? 0xc : 8), (uint32_t)v); }
static bool measure(int pct) {   // true: running
    extern void rn_prof_live(bool on); static uint64_t prof_until;
    extern _Atomic uint64_t rn_gpu_all_ns;
    static const struct { const char *name; uint64_t at; int32_t v; float f; bool real; } what[] = {   // real: a decimal setting, f
        {"no textures loaded", 0x1444faa10, 0},   // is_update: the streamer's own switch
        {"textures loaded as in IPA 63", STREAM_STEP, 1},
        {"no textures loaded, once more", 0x1444faa10, 0} };
    enum { N = sizeof what / sizeof *what };
    static int part; static bool on; static int32_t was; static uint64_t t0, gpu0; static double cpu0, joules0, base[N + 1][3], with[N][3]; static uint32_t frames; static int full;
    uint64_t now = rn_now(); int k = part / 2; bool test = part & 1;   // parts: normal, 0, normal, 1, ... normal
    static uint64_t level; if (rd32(0x144c6c514) != 2) level = 0; else if (!level) level = now;
    if (ind_measure == 1) {
        if (!level) { ind_measure = 0; ind_measure_name = NULL; return false; }
        if (now - level < 20000000000ull) { ind_measure_name = "waiting for the level to settle"; return false; }   // (its first seconds are the fullest, and not what play is like)
        ind_measure = 2; part = 0; shadows_test = 0; shadows_hold(); on = false; prof_until = 0; ind_measure_name = "normal picture"; t0 = now; frames = 0; gpu0 = 0; full = pct; measure_pct = pct;
        RN_LOG("measure: started, the 3D at %d%% (0: the full size)\n", pct); return true;
    }
    if (ind_measure != 2) return false;
    if (rd32(0x144c6c514) != 2) {   // left the level: everything back
        if (on && what[k].at) setting_put(what[k].at, what[k].real, was);
        if (prof_until) rn_prof_live(false);
        on = false; shadows_test = -1; ind_surfaces_ask = 0; ind_measure = 0; RN_LOG("measure: stopped, not in a level\n"); return false;
    }
    if (prof_until) {   // last: what each pass costs and where the CPU is, for 12 seconds of normal pictures (slower ones: not measured)
        if (now < prof_until) return true;
        rn_prof_live(false); prof_until = 0; shadows_test = -1; ind_measure = 3; return false;
    }
    if (test && !on) {
        on = true;
        ind_measure_name = what[k].name;
        if (what[k].at) {
            was = setting(what[k].at, what[k].real); float f; memcpy(&f, &was, 4);
            if (what[k].real) RN_LOG("measure: now %s (%.2f -> %.2f)\n", what[k].name, f, what[k].f); else RN_LOG("measure: now %s (%d -> %d)\n", what[k].name, was, what[k].v);
        }
        else { measure_pct = what[k].v; RN_LOG("measure: now %s\n", what[k].name); }
    }
    if (on && what[k].at) { int32_t v = what[k].v; if (what[k].real) memcpy(&v, &what[k].f, 4); setting_put(what[k].at, what[k].real, v); }
    const uint64_t settle = 7000000000ull;   // (iOS takes seconds to move threads between the fast and the slow cores)
    if (now - t0 < settle) return true;
    if (!gpu0) { extern void rn_cores_line(int, char *, size_t); char c[200]; rn_cores_line(1, c, sizeof c); gpu0 = rn_gpu_all_ns; cpu0 = cpu_ms(); joules0 = ind_cpu_joules(NULL); frames = 0; t0 = now - settle; return true; }
    frames++;
    if (now - t0 < settle + 4000000000ull) return true;
    double *r = test ? with[k] : base[k];
    r[0] = (rn_gpu_all_ns - gpu0) / 1e6 / frames; r[1] = (cpu_ms() - cpu0) / frames; r[2] = (now - t0 - settle) / 1e6 / frames;
    { extern void rn_cores_line(int, char *, size_t); char c[200]; rn_cores_line(1, c, sizeof c); if (c[0]) RN_LOG("measure: cores busy in the %s part: %s; %.1f ms a frame\n", test ? "test" : "normal", c, r[2]);
      RN_LOG("measure: the CPU took %.2f W\n", (ind_cpu_joules(NULL) - joules0) * 1e9 / (now - t0 - settle)); }
    if (on) { if (what[k].at) setting_put(what[k].at, what[k].real, was); else measure_pct = full; on = false; ind_measure_name = "normal picture"; }
    t0 = now; gpu0 = 0; frames = 0;
    if (++part <= 2 * N) return true;
    for (int i = 0; i < N; i++) {
        double g = (base[i][0] + base[i + 1][0]) / 2, c = (base[i][1] + base[i + 1][1]) / 2, f = (base[i][2] + base[i + 1][2]) / 2;
        RN_LOG("measure: %s: GPU %.1f -> %.1f ms (saves %.1f), CPU %.1f -> %.1f, a frame %.1f -> %.1f\n", what[i].name, g, with[i][0], g - with[i][0], c, with[i][1], f, with[i][2]);
    }
    RN_LOG("measure: normal pictures, first and last: GPU %.1f and %.1f ms\n", base[0][0], base[N][0]);
    ind_surfaces_ask = 0; ind_measure_name = "looking closer"; prof_until = now + 12000000000ull; rn_prof_live(true); return true;
}
#endif
void ind_present_options(uint32_t w, uint32_t h) {
    shown_w = w; shown_h = h; aura_scale(h); no_bars(w, h); rays(); textures_hold();
    {   // a size picked in the game's Resolution menu (its render size, F_140c9b155): kept as the next launch's screen size.
        // Not in the first 300 frames, while the game applies its settings
        static uint32_t last, frames; uint32_t rw = rd32(0x1444df5cc), rh = rd32(0x1444df5d0);
        if (frames < 300) frames++;
        if (rw != last) { RN_LOG("the game's resolution: %ux%u%s\n", rw, rh, frames < 300 ? "" : ", picked in its menu"); last = rw; if (frames >= 300) ind_menu_w = rw; }
    }
    static int held; int pct = ind_render_pct, cool = ind_cool_on ? ind_cool_pct : 0;
    if (cool && (!pct || pct > cool)) pct = cool;
    if (!pct) pct = steady_scale();
    bool measuring = false;
#if TARGET_OS_IPHONE
    { static dispatch_once_t once; dispatch_once(&once, ^{ pthread_t t; if (!pthread_create(&t, NULL, workers_first, NULL)) pthread_detach(t); }); }
    ind_frames++; rn_surfaces_tick();
    measuring = measure(pct); if (rd32(0x144c6c514) == 2) shadows_hold();
    if (measuring) pct = measure_pct;
#endif
    if (pct || held) {
        uint64_t in = rd64(0x1444e89b0); float f = pct / 100.0f; uint32_t bits; memcpy(&bits, &f, 4);
        if (!pct) {   // back to the game's own setting: its fixed scale if it has one, as F_141ed0e10 writes it
            uint64_t mode = rd64(0x144581cb0), fixed = rd64(0x144581d40);
            if (mode && fixed && rd32(mode + 8) == 1 && rd32(fixed + 0xc) != 0x3f800000) bits = rd32(fixed + 0xc);
        }
        if (in && rd32(in + 0xc) != bits) wr32(in + 0xc, bits);
        if (pct != held) { RN_LOG("render scale: %d%% of %ux%u (0: the game's own)\n", pct, w, h); held = pct; }
    }
    static int last; static uint64_t next; int cap = ind_fps_cap;   // (the wait: before the frame takes a drawable)
    if (ind_cool_on) {
        int most = ind_cool_fps;
        // FPS auto: 30 from the start, not only once the phone is hot. A choice made with FPS stands until then. Loading: 60,
        // the textures a level starts with come in by the frame
        if (!most && !cap) most = rd32(0x144c6c514) == 1 ? 60 : 30;
        if (rd32(0x144c6c514) == 0 && (!most || most > 30)) most = 30;   // the game's state (F_140f1e590): 0 main menu, 1 loading, 2 in the game
        if (most && (!cap || cap > most)) cap = most;
    }
    if (measuring) cap = 0;
    if (cap != last) { last = cap; next = 0; RN_LOG("frame rate limit: %d (0: none)\n", cap); }
    cap_now = cap;
    if (cap <= 0) return;
    uint64_t iv = 1000000000ull / (uint64_t)cap + (cap <= 40 ? 50000ull : -1000000ull), now = rn_now();   // (60: a millisecond under, a refresh early is a refresh late. Up to 40 each picture has its time on the screen, ind_present_hold: no faster than that, or they queue up)
    if (next > now && next - now <= iv) { struct timespec ts = {0, (long)(next - now)}; nanosleep(&ts, NULL); now = next; }
    next = next && now - next < iv ? next + iv : now + iv;
}
// The SCREEN button without starting the game again: what the Resolution menu does (F_141fd0c40), from the thread that
// presents. The settings and the command queue have their own locks; the game's main thread runs the command. The monitor's
// sizes are a list (0x1444df5e0: width and height at + 0x10, the list at + 0x28, each width << 16 | height), r_mode an
// index into it. Exclusive full screen changes the display's mode itself; borderless follows the desktop's size.
#if TARGET_OS_IPHONE
void display_set_desktop(uint32_t w, uint32_t h);
static void screen_change(CPU *c) {
    uint64_t want = ind_screen_want; if (!want) return;
    ind_screen_want = 0;
    uint32_t w = (uint32_t)(want >> 32), h = (uint32_t)want, now = rd32(0x1444df5cc);
    static uint64_t since;   // the textures' second heap goes first: its frames in flight have to end, so ask again until it has
    if (w == now) { since = 0; return; }
    uint64_t mon = rd64(0x1444df5e0), list = mon ? rd64(mon + 0x28) : 0, cmd = rd64(0x144a1dcf8), full = rd64(0x1444df6e0); int n = list ? (int)rd32(mon + 0x30) : 0, at = -1;
    for (int i = 0; i < n; i++) if (rd32(list + 4 * (uint64_t)i) == (w << 16 | h)) at = i;
    size_t left = os_proc_available_memory() >> 20, need = w > now ? 700 : 400;   // (the old targets may go only after the new are made)
    if (at < 0 || !cmd || !full) { ind_screen_said = -2; RN_LOG("screen: %ux%u isn't one of the game's %d sizes\n", w, h, n); return; }
    if (left < need && pool_now > POOL_ONE && !since) { since = rn_now(); if (pool_give_until != UINT64_MAX) pool_give_until = since + 6000000000ull; }
    if (left < need && since && rn_now() - since < 5000000000ull) { uint64_t none = 0; atomic_compare_exchange_strong(&ind_screen_want, &none, want); return; }
    since = 0;
    if (left < need) { ind_screen_said = -1; RN_LOG("screen: %ux%u needs %zu MB free, %zu left: at the next launch\n", w, h, need, left); return; }
    int mode = (int)rd32(full + 8);
    RN_LOG("screen: changing to %ux%u, size %d of %d, full screen mode %d, %zu MB left\n", w, h, at, n, mode, left);
    ind_screen_said = 1; aura_scale(h);
    if (mode != 1) { display_set_desktop(w, h); wr32(mon + 0x10, w); wr32(mon + 0x14, h); }
    const uint64_t set[][2] = { {0x1444df770, (uint64_t)at}, {0x1444deeb0, 0}, {0x1444def40, 0} };   // r_mode, r_renderWidth, r_renderHeight
    for (int i = 0; i < 3; i++) guest_call(c, 0x1404be7a0, 2, set[i]);
    guest_call(c, rd64(rd64(cmd) + 0x48), 2, (uint64_t[]){ cmd, 0x1438531c0 });   // "vid_restart\n"
}
#else
static void screen_change(CPU *c) { (void)c; }
#endif
static bool pools_on;
// The atlas: a light's shadow gets a tile by its distance, the tile size halved up to four times, so tiles of 1024 are half as
// sharp as the game's at every distance (64 pixels for a far window: its light can be shut out until the next step nearer).
// Tiles of 2048 in 8192x4096, half the game's atlas, twice the one before: a level used 45 % of that one, so a busy frame
// fills this one, and the game then takes the next smaller tile, the size it had. Beside rays, which need the memory: as before.
static void atlas_want(int32_t v[3]) {
    int32_t big = 0;
#if TARGET_OS_IPHONE
    extern _Atomic int ind_rays_on; big = !ind_rays_on;
#endif
    v[0] = big ? 2048 : 1024; v[1] = big ? 8192 : 4096; v[2] = 4096;
}
static void atlas_set(void) {
    static const uint64_t cv[3] = {CV_ATLAS_TILE, CV_ATLAS_W, CV_ATLAS_H}; int32_t v[3]; atlas_want(v);
    for (int i = 0; i < 3; i++) { uint64_t in = rd64(cv[i]); if (in) wr32(in + 8, (uint32_t)v[i]); }
}
void ind_pools_hold(void) {
    int32_t v[3]; atlas_want(v);
    if (!pools_on || (cvar_int(CV_ATLAS_W) == v[1] && cvar_int(CV_ATLAS_H) == v[2] && cvar_int(CV_ATLAS_TILE) == v[0])) return;
    atlas_set();
    uint64_t tile = rd64(CV_ATLAS_TILE); if (tile) wr32(tile + 0x40, rd32(tile + 0x40) | 0x40000);
    static _Atomic int said; if (said++ < 8) RN_LOG("pools: the shadow atlas is set to %dx%d, tiles %d\n", cvar_int(CV_ATLAS_W), cvar_int(CV_ATLAS_H), cvar_int(CV_ATLAS_TILE));
}
void ind_pools(void) {   // vkCreateInstance: before the engine makes either pool
    const char *e = getenv("RT_RN_DECK_POOLS");
#if TARGET_OS_IPHONE
    if (e && *e == '0') return;
#else
    if (!e || *e != '1') return;
#endif
    ind_pools_log("the game's");
    uint64_t over = rd64(CV_POOL_OVERRIDE);
#if TARGET_OS_IPHONE
    // One of the pool's 512 MB heaps (F_140dd83f0 makes whole ones, so 768 would save nothing). With two, the first level
    // had 260 MB left as it started and 61 MB a minute later, with its characters loaded, and iOS closed the app.
    // The part it keeps free to move textures about grows up to is_defragMaxHeadroom while it is short (F_140d69182),
    // 512 MB for a pool of 2048. Textures never get that part: at 128 they had 384 MB of the 512. 64 here, enough because the
    // largest block is 16 MB, not 32: a texture over that (4096x4096 at a byte a pixel is 21 MB) starts one size down, a
    // quarter of the memory and of the loading. Read once, as the streamer starts (F_140d6cf70), and it must be a power of
    // two: it is also the size of the ring that blocks are moved through (F_140d68e40).
    if (over) wr32(over + 8, 512);   // (is_poolSize itself follows the video settings; this wins over it)
    pool_now = 512;   // (a second one later, where there is room: textures_hold)
    cvar_cap(CV_POOL_HEADROOM, 64); cvar_cap(CV_TEXTURE_MOST, 16384);
#else
    if (over) wr32(over + 8, 1024);
#endif
    cvar_cap(CV_GEO_CAPACITY, 768);
    // The terrain's five page caches, 8192x8192 each (288 MB): 4096x4096, 72 MB. Read once, as the renderer starts
    cvar_cap(CV_TERRAIN, 4096);
    // Room for 3,000,000 joints of 48 bytes, twice (a buffer to write, one on the GPU): 275 MB. Half of that; the game
    // stops with "Joints buffer full" or "Skinning instance data buffer full" in the log if a scene ever needs more
    cvar_cap(CV_JOINTS, 1500000);
    atlas_set();
    pools_on = true;
    ind_pools_log("set");
}

// ---------------- command buffers, submission, swap chain ----------------

// vkBeginCommandBuffer(commandBuffer, beginInfo)
RN_POOLED(I_vulkan_1_dll_vkBeginCommandBuffer) {
    rn_cmd_open(A0);
    RnCmd *cmd = PTR(A0);
    if (cmd && cmd->vk) memset(cmd->vk, 0, sizeof(RnVkState));   // a recording starts with no state bound
    RET(VK_SUCCESS);
}
// vkEndCommandBuffer(commandBuffer)
RN_POOLED(I_vulkan_1_dll_vkEndCommandBuffer) { rn_cmd_close(A0); RET(VK_SUCCESS); }
// vkQueueSubmit(queue, submitCount, pSubmits, fence)
RN_POOLED(I_vulkan_1_dll_vkQueueSubmit) { RET(rn_engine_submit((uint32_t)A1, A2, A3)); }
// vkAcquireNextImageKHR(device, swapchain, timeout, semaphore, fence, pImageIndex)
void I_vulkan_1_dll_vkAcquireNextImageKHR(CPU *c) { RET(rn_swapchain_acquire(A1, A3, AN(4), AN(5))); }
// vkQueuePresentKHR(queue, pPresentInfo)
void I_vulkan_1_dll_vkQueuePresentKHR(CPU *c) {
    uint64_t a0 = A0, a1 = A1; screen_change(c);   // (a call into the game uses the same registers, and is not made inside a pool)
    @autoreleasepool {
    extern void rn_frame_at_present(void);
#if TARGET_OS_IPHONE
    ind_present_begin();
#endif
    rn_frame_at_present();   // (the frame's submits are over: rn_frame.m counts it)
    uint64_t r = rn_swapchain_present(a0, a1);
#if TARGET_OS_IPHONE
    ind_present_end();
#endif
    RET(r);
    }
}
// vkResetCommandPool(device, commandPool, flags): rn_cmd_open starts each command buffer afresh
void I_vulkan_1_dll_vkResetCommandPool(CPU *c) { RET(VK_SUCCESS); }

// ---------------- render passes and framebuffers ----------------

enum { RP_MAX_ATTACHMENTS = 9 };   // 8 colour and a depth / stencil
typedef struct RnAttachment {
    VkFormat format;
    VkAttachmentLoadOp load, stencil_load;
    VkAttachmentStoreOp store, stencil_store;
} RnAttachment;
typedef struct RnRenderPass {
    // first, so that a pipeline's renderPass reads as the target formats (rn_pipeline.m, graphics())
    RnPassInfo targets;
    uint32_t attachment_count;
    RnAttachment attachments[RP_MAX_ATTACHMENTS];
    // the first subpass: which attachments it draws to (VK_ATTACHMENT_UNUSED where none)
    uint32_t color_count;
    uint32_t color[8], resolve[8];
    uint32_t depth;
} RnRenderPass;
typedef struct RnFramebuffer {
    uint32_t width, height, layers;
    uint32_t view_count;            // 0: imageless (the views come with vkCmdBeginRenderPass)
    uint64_t views[RP_MAX_ATTACHMENTS];
} RnFramebuffer;

static uint32_t ref_index(const VkAttachmentReference *r) { return r ? r->attachment : VK_ATTACHMENT_UNUSED; }

// vkCreateRenderPass(device, pCreateInfo, pAllocator, pRenderPass)
void I_vulkan_1_dll_vkCreateRenderPass(CPU *c) {
    const VkRenderPassCreateInfo *ci = PTR(A1);
    RnRenderPass *rp = calloc(1, sizeof *rp);
    rp->attachment_count = MIN(ci->attachmentCount, (uint32_t)RP_MAX_ATTACHMENTS);
    for (uint32_t i = 0; i < rp->attachment_count; i++) {
        const VkAttachmentDescription *a = &ci->pAttachments[i];
        rp->attachments[i] = (RnAttachment){ a->format, a->loadOp, a->stencilLoadOp, a->storeOp, a->stencilStoreOp };
    }
    rp->depth = VK_ATTACHMENT_UNUSED;
    if (ci->subpassCount) {
        const VkSubpassDescription *s = &ci->pSubpasses[0];
        rp->color_count = MIN(s->colorAttachmentCount, 8u);
        for (uint32_t i = 0; i < rp->color_count; i++) {
            rp->color[i] = ref_index(&s->pColorAttachments[i]);
            rp->resolve[i] = s->pResolveAttachments ? ref_index(&s->pResolveAttachments[i]) : VK_ATTACHMENT_UNUSED;
        }
        rp->depth = ref_index(s->pDepthStencilAttachment);
        rp->targets.ncolor = rp->color_count;
        for (uint32_t i = 0; i < rp->color_count; i++)
            rp->targets.color[i] = rp->color[i] < rp->attachment_count ? rn_mtl_format(rp->attachments[rp->color[i]].format) : 0;
        if (rp->depth < rp->attachment_count) rp->targets.depth = rn_mtl_format(rp->attachments[rp->depth].format);
    }
    if (ci->subpassCount > 1) RN_LOG("vkCreateRenderPass: %u subpasses; only the first is drawn\n", ci->subpassCount);
    *(uint64_t *)PTR(A3) = RN_TOKEN(rp);
    RET(VK_SUCCESS);
}
// vkDestroyRenderPass(device, renderPass, pAllocator)
void I_vulkan_1_dll_vkDestroyRenderPass(CPU *c) { free(PTR(A1)); }

// vkCreateFramebuffer(device, pCreateInfo, pAllocator, pFramebuffer)
void I_vulkan_1_dll_vkCreateFramebuffer(CPU *c) {
    const VkFramebufferCreateInfo *ci = PTR(A1);
    RnFramebuffer *fb = calloc(1, sizeof *fb);
    fb->width = ci->width;
    fb->height = ci->height;
    fb->layers = ci->layers;
    if (!(ci->flags & VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT)) {
        fb->view_count = MIN(ci->attachmentCount, (uint32_t)RP_MAX_ATTACHMENTS);
        for (uint32_t i = 0; i < fb->view_count; i++) fb->views[i] = (uint64_t)(uintptr_t)ci->pAttachments[i];
    }
    *(uint64_t *)PTR(A3) = RN_TOKEN(fb);
    RET(VK_SUCCESS);
}
// vkDestroyFramebuffer(device, framebuffer, pAllocator)
void I_vulkan_1_dll_vkDestroyFramebuffer(CPU *c) { free(PTR(A1)); }

// the views of an imageless framebuffer: VkRenderPassAttachmentBeginInfo in the begin info's chain
static const VkImageView *begin_views(const VkRenderPassBeginInfo *bi) {
    for (const VkBaseInStructure *s = bi->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_RENDER_PASS_ATTACHMENT_BEGIN_INFO)
            return ((const VkRenderPassAttachmentBeginInfo *)s)->pAttachments;
    return NULL;
}

// vkCmdBeginRenderPass(commandBuffer, pRenderPassBegin, contents)
void I_vulkan_1_dll_vkCmdBeginRenderPass(CPU *c) {
    const VkRenderPassBeginInfo *bi = PTR(A1);
    const RnRenderPass *rp = PTR((uint64_t)(uintptr_t)bi->renderPass);
    const RnFramebuffer *fb = PTR((uint64_t)(uintptr_t)bi->framebuffer);
    if (!rp || !fb) return;
    const VkImageView *imageless = fb->view_count ? NULL : begin_views(bi);
    uint64_t views[RP_MAX_ATTACHMENTS] = {0};
    for (uint32_t i = 0; i < rp->attachment_count; i++)
        views[i] = imageless ? (uint64_t)(uintptr_t)imageless[i] : i < fb->view_count ? fb->views[i] : 0;

    VkRenderingAttachmentInfo color[8] = {0}, depth = {0}, stencil = {0};
    for (uint32_t i = 0; i < rp->color_count; i++) {
        uint32_t a = rp->color[i];
        color[i].sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
        if (a == VK_ATTACHMENT_UNUSED || a >= rp->attachment_count) continue;
        color[i].imageView = (VkImageView)(uintptr_t)views[a];
        color[i].loadOp = rp->attachments[a].load;
        color[i].storeOp = rp->attachments[a].store;
        if (a < bi->clearValueCount) color[i].clearValue = bi->pClearValues[a];
        uint32_t r = rp->resolve[i];
        if (r != VK_ATTACHMENT_UNUSED && r < rp->attachment_count) {
            color[i].resolveMode = VK_RESOLVE_MODE_AVERAGE_BIT;
            color[i].resolveImageView = (VkImageView)(uintptr_t)views[r];
        }
    }
    uint32_t d = rp->depth;
    bool has_depth = d != VK_ATTACHMENT_UNUSED && d < rp->attachment_count;
    if (has_depth) {
        VkClearValue clear = d < bi->clearValueCount ? bi->pClearValues[d] : (VkClearValue){0};
        depth = (VkRenderingAttachmentInfo){ .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = (VkImageView)(uintptr_t)views[d], .loadOp = rp->attachments[d].load,
            .storeOp = rp->attachments[d].store, .clearValue = clear };
        stencil = depth;   // rn_begin_rendering uses it only when the texture has a stencil
        stencil.loadOp = rp->attachments[d].stencil_load;
        stencil.storeOp = rp->attachments[d].stencil_store;
    }
    VkRenderingInfo ri = {
        .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
        .renderArea = bi->renderArea,
        .layerCount = fb->layers ? fb->layers : 1,
        .colorAttachmentCount = rp->color_count,
        .pColorAttachments = color,
        .pDepthAttachment = has_depth ? &depth : NULL,
        .pStencilAttachment = has_depth ? &stencil : NULL,
    };
    rn_begin_rendering(A0, (uint64_t)(uintptr_t)&ri);
}
// vkCmdEndRenderPass(commandBuffer)
void I_vulkan_1_dll_vkCmdEndRenderPass(CPU *c) { rn_end_rendering(A0); }

// ---------------- shaders, pipelines, uploads ----------------
void rn_shader_module(const void *code, size_t size, uint64_t out);   // rn_shader.m
void rn_pipeline_create(uint32_t count, uint64_t infos, uint64_t out);
void rn_compute_create_n(uint32_t count, uint64_t infos, uint64_t out);
void rn_copy_buffer_to_image(uint64_t cmdh, uint64_t buf, uint64_t img, uint32_t count, uint64_t regions);

// vkCreateShaderModule(device, pCreateInfo, pAllocator, pShaderModule): the SPIR-V, kept for Metal (rn_shader.m)
void I_vulkan_1_dll_vkCreateShaderModule(CPU *c) {
    const VkShaderModuleCreateInfo *ci = PTR(A1);
    rn_shader_module(ci->pCode, ci->codeSize, A3);
    RET(VK_SUCCESS);
}
// vkCreatePipelineCache(device, pCreateInfo, pAllocator, pPipelineCache): Metal caches compiled pipelines itself
void I_vulkan_1_dll_vkCreatePipelineCache(CPU *c) {
    static uint64_t cache_token = 1;
    *(uint64_t *)PTR(A3) = RN_TOKEN(&cache_token);
    RET(VK_SUCCESS);
}
// vkCreateGraphicsPipelines(device, pipelineCache, createInfoCount, pCreateInfos, pAllocator, pPipelines)
RN_POOLED(I_vulkan_1_dll_vkCreateGraphicsPipelines) { rn_pipeline_create((uint32_t)A2, A3, AN(5)); RET(VK_SUCCESS); }
// vkCreateComputePipelines(device, pipelineCache, createInfoCount, pCreateInfos, pAllocator, pPipelines)
RN_POOLED(I_vulkan_1_dll_vkCreateComputePipelines) { rn_compute_create_n((uint32_t)A2, A3, AN(5)); RET(VK_SUCCESS); }
// vkCmdCopyBufferToImage(commandBuffer, srcBuffer, dstImage, dstImageLayout, regionCount, pRegions)
void I_vulkan_1_dll_vkCmdCopyBufferToImage(CPU *c) { rn_copy_buffer_to_image(A0, A1, A2, (uint32_t)AN(4), AN(5)); }
// vkFlushMappedMemoryRanges(device, memoryRangeCount, pMemoryRanges): unified memory, always coherent
void I_vulkan_1_dll_vkFlushMappedMemoryRanges(CPU *c) { RET(VK_SUCCESS); }

// ---------------- graphics state ----------------
// MOTOR binds and sets state with ordinary Vulkan commands; they are kept per command buffer and read at the draw
// (rn_vk_draw_indexed in rn_draw.m). The pipeline and descriptor set binds are in rn_rt.m, with the ray tracing ones.
RnVkState *rn_vk_state(RnCmd *cmd) {
    if (!cmd->vk) cmd->vk = calloc(1, sizeof(RnVkState));
    return cmd->vk;
}
static RnVkState *state_of(CPU *c) { RnCmd *cmd = PTR(A0); return cmd ? rn_vk_state(cmd) : NULL; }

// vkCmdBindVertexBuffers(commandBuffer, firstBinding, bindingCount, pBuffers, pOffsets)
void I_vulkan_1_dll_vkCmdBindVertexBuffers(CPU *c) {
    RnVkState *vk = state_of(c); if (!vk) return;
    uint32_t first = (uint32_t)A1, n = (uint32_t)A2;
    const uint64_t *bufs = PTR(A3), *offs = PTR(AN(4));
    for (uint32_t i = 0; i < n && first + i < 16; i++) { vk->vb[first + i] = PTR(bufs[i]); vk->vb_offset[first + i] = offs[i]; }
}
// vkCmdBindIndexBuffer(commandBuffer, buffer, offset, indexType)
void I_vulkan_1_dll_vkCmdBindIndexBuffer(CPU *c) {
    RnVkState *vk = state_of(c); if (!vk) return;
    vk->ib = PTR(A1); vk->ib_offset = A2; vk->index32 = (uint32_t)A3 == VK_INDEX_TYPE_UINT32;
}
// vkCmdSetViewport(commandBuffer, firstViewport, viewportCount, pViewports): viewport 0. draw() takes whole pixels
// and depth 0..1, as id Tech 8 hands them; anything else is logged once.
void I_vulkan_1_dll_vkCmdSetViewport(CPU *c) {
    RnVkState *vk = state_of(c); if (!vk || (uint32_t)A1 != 0 || !(uint32_t)A2) return;
    const VkViewport *v = PTR(A3);
    vk->viewport[0] = (int32_t)v->x; vk->viewport[1] = (int32_t)v->y; vk->viewport[2] = (int32_t)v->width; vk->viewport[3] = (int32_t)v->height;
    static int said;
    if ((v->height < 0 || v->minDepth != 0 || v->maxDepth != 1) && said++ < 4)
        RN_LOG("vk: viewport %g %g %g %g depth %g..%g (draw() takes 0..1 and a positive height)\n", v->x, v->y, v->width, v->height, v->minDepth, v->maxDepth);
}
// vkCmdSetScissor(commandBuffer, firstScissor, scissorCount, pScissors)
void I_vulkan_1_dll_vkCmdSetScissor(CPU *c) {
    RnVkState *vk = state_of(c); if (!vk || (uint32_t)A1 != 0 || !(uint32_t)A2) return;
    const VkRect2D *r = PTR(A3);
    vk->scissor[0] = r->offset.x; vk->scissor[1] = r->offset.y; vk->scissor[2] = (int32_t)r->extent.width; vk->scissor[3] = (int32_t)r->extent.height;
}
// vkCmdSetStencilCompareMask / WriteMask / Reference(commandBuffer, faceMask, value): one value for both faces
void I_vulkan_1_dll_vkCmdSetStencilCompareMask(CPU *c) { RnVkState *vk = state_of(c); if (vk) vk->stencil_compare_mask = (uint32_t)A2; }
void I_vulkan_1_dll_vkCmdSetStencilWriteMask(CPU *c) { RnVkState *vk = state_of(c); if (vk) vk->stencil_write_mask = (uint32_t)A2; }
void I_vulkan_1_dll_vkCmdSetStencilReference(CPU *c) { RnVkState *vk = state_of(c); if (vk) vk->stencil_reference = (uint32_t)A2; }
// vkCmdSetLineWidth: Metal draws 1-pixel lines only
void I_vulkan_1_dll_vkCmdSetLineWidth(CPU *c) { (void)c; }
// vkCmdSetCullModeEXT(commandBuffer, cullMode) / vkCmdSetFrontFaceEXT(commandBuffer, frontFace)
void I_vulkan_1_dll_vkCmdSetCullModeEXT(CPU *c) {
    RnVkState *vk = state_of(c); if (!vk) return;
    uint32_t m = (uint32_t)A1;
    vk->cull = m == VK_CULL_MODE_FRONT_BIT ? MTLCullModeFront : m == VK_CULL_MODE_BACK_BIT ? MTLCullModeBack : MTLCullModeNone;
    vk->dyn_raster = true;
}
void I_vulkan_1_dll_vkCmdSetFrontFaceEXT(CPU *c) {
    RnVkState *vk = state_of(c); if (!vk) return;
    vk->ccw = (uint32_t)A1 == VK_FRONT_FACE_COUNTER_CLOCKWISE;
    vk->dyn_raster = true;
}
// vkCmdPushConstants(commandBuffer, layout, stageFlags, offset, size, pValues)
void I_vulkan_1_dll_vkCmdPushConstants(CPU *c) {
    RnVkState *vk = state_of(c); if (!vk) return;
    uint32_t off = (uint32_t)A3, size = (uint32_t)AN(4);
    if (off + size > sizeof vk->push) { static int said; if (said++ < 4) RN_LOG("vk: push constants %u+%u past 256 bytes\n", off, size); return; }
    memcpy((uint8_t *)vk->push + off, PTR(AN(5)), size);
    vk->push_dwords = MAX(vk->push_dwords, (off + size + 3) / 4);
}
// vkCmdDrawIndexed(commandBuffer, indexCount, instanceCount, firstIndex, vertexOffset, firstInstance)
void I_vulkan_1_dll_vkCmdDrawIndexed(CPU *c) {
    RnCmd *cmd = PTR(A0); if (!cmd) return;
    rn_vk_draw_indexed(cmd, rn_vk_state(cmd), (uint32_t)A1, (uint32_t)A2, (uint32_t)A3, (int32_t)AN(4), (uint32_t)AN(5));
}
// vkCmdDispatch(commandBuffer, groupCountX, groupCountY, groupCountZ)
void I_vulkan_1_dll_vkCmdDispatch(CPU *c) {
    RnCmd *cmd = PTR(A0); if (!cmd) return;
    rn_vk_dispatch(cmd, rn_vk_state(cmd), NULL, 0, (uint32_t)A1, (uint32_t)A2, (uint32_t)A3);
}
// vkCmdDispatchIndirect(commandBuffer, buffer, offset)
void I_vulkan_1_dll_vkCmdDispatchIndirect(CPU *c) {
    RnCmd *cmd = PTR(A0); if (!cmd || !A1) return;
    rn_vk_dispatch(cmd, rn_vk_state(cmd), PTR(A1), A2, 0, 0, 0);
}
// vkCmdDrawIndexedIndirect(commandBuffer, buffer, offset, drawCount, stride)
void I_vulkan_1_dll_vkCmdDrawIndexedIndirect(CPU *c) {
    RnCmd *cmd = PTR(A0); if (!cmd) return;
    rn_vk_draw_indexed_indirect(cmd, rn_vk_state(cmd), PTR(A1), A2, NULL, 0, (uint32_t)A3, (uint32_t)AN(4));
}
// vkCmdDrawIndexedIndirectCount(KHR)(commandBuffer, buffer, offset, countBuffer, countBufferOffset, maxDrawCount, stride)
void I_vulkan_1_dll_vkCmdDrawIndexedIndirectCountKHR(CPU *c) {
    RnCmd *cmd = PTR(A0); if (!cmd) return;
    rn_vk_draw_indexed_indirect(cmd, rn_vk_state(cmd), PTR(A1), A2, PTR(A3), AN(4), (uint32_t)AN(5), (uint32_t)AN(6));
}
void I_vulkan_1_dll_vkCmdDrawIndexedIndirectCount(CPU *c) { I_vulkan_1_dll_vkCmdDrawIndexedIndirectCountKHR(c); }
// vkCmdSetDepthBias(commandBuffer, constantFactor, clamp, slopeFactor): floats, in xmm1..xmm3
void I_vulkan_1_dll_vkCmdSetDepthBias(CPU *c) {
    RnVkState *vk = state_of(c); if (!vk) return;
    float constant = AF(1), slope = AF(3);
    vk->depth_bias_constant = constant; vk->depth_bias_slope = slope;
    vk->depth_bias = constant != 0 || slope != 0;
}

// ---------------- the vegetation LOD lists' counts (patches.txt 140ccb940) ----------------
// n: the four lists' counts as read back from the GPU at p (five words a list, the count second); views: 4096 entries
// of room each. A count over the room is garbage: the lists are taken as empty for the frame, as when nothing was gathered.
void ind_lod_counts(uint64_t p, uint32_t views, uint64_t *n) {
    static _Atomic uint64_t calls, bad; static uint32_t most;
    uint64_t room = (uint64_t)views << 12; bool over = false;
    for (int i = 0; i < 4; i++) { if (n[i] > room) over = true; else if (n[i] > most) most = (uint32_t)n[i]; }
    uint64_t c = ++calls;
    if (c == 1 || c % 3600 == 0) RN_LOG("vegetation lists: %llu read back, %llu with counts over their room (%llu); the most entries in one %u\n",
                                        (unsigned long long)c, (unsigned long long)bad, (unsigned long long)room, most);
    if (!over) return;
    uint64_t b = ++bad;
    if (b <= 20) { const uint32_t *w = (const uint32_t *)p;
        RN_LOG("vegetation lists: t=%.2f counts %lld %lld %lld %lld over their room (%u views): %x %x %x %x %x | %x %x %x %x %x | %x %x %x %x %x | %x %x %x %x %x\n", rn_now() / 1e9,
               (long long)n[0], (long long)n[1], (long long)n[2], (long long)n[3], views, w[0],w[1],w[2],w[3],w[4],w[5],w[6],w[7],w[8],w[9],w[10],w[11],w[12],w[13],w[14],w[15],w[16],w[17],w[18],w[19]); }
    n[0] = n[1] = n[2] = n[3] = 0;
}
// ---------------- a model instance's list, by its object's place in the scene (patches.txt 140894699) ----------------
// view: the frame's view, the scene first; inst: the instance + 0xe0; table: the scene's lists {pointer, count}, as the
// game read it for the whole loop. Returns the count of the instance's list, 0 for an entry that can't be one.
uint32_t ind_instance_list(uint64_t view, uint64_t inst, uint64_t table) {
    static _Atomic uint64_t calls, outside, broken;
    int32_t at = (int32_t)rd32(inst + 0x108); uint64_t scene = rd64(view); int32_t num = (int32_t)rd32(scene + 0x248);
    uint64_t c = ++calls;
    static uint64_t seen;
    if (__atomic_exchange_n(&seen, table, __ATOMIC_RELAXED) != table) {   // a new table: entries that hold a count and no usable pointer are leftovers
        uint32_t used = 0, junk = 0;
        for (int32_t i = 0; i < num; i++) { uint64_t l = rd64(table + 16ull * i); uint32_t k = rd32(table + 16ull * i + 8); used += l || k; junk += k && (l < 0x10000 || l >> 47); }
        RN_LOG("instance lists: table %llx of %d: %u entries not zero, %u of them junk\n", (unsigned long long)table, num, used, junk);
    }
    if (c == 1 || c % 1000000 == 0) RN_LOG("instance lists: %llu read, %llu outside the table (%d), %llu without a pointer\n",
                                           (unsigned long long)c, (unsigned long long)outside, num, (unsigned long long)broken);
    if (at < 0 || at >= num) {
        uint64_t b = ++outside;
        if (b <= 40 || b % 1000 == 0) RN_LOG("instance lists: t=%.2f place %d outside the table (%d), model %llx, instance %llx of %d (%llu so far)\n", rn_now() / 1e9,
                                             at, num, (unsigned long long)rd64(inst + 0xa8), (unsigned long long)(inst - 0xe0), (int)rd32(view + 0x148), (unsigned long long)b);
        return 0;
    }
    uint32_t n = rd32(table + 16ull * (uint32_t)at + 8); uint64_t list = n ? rd64(table + 16ull * (uint32_t)at) : 0;
    if (n && (list < 0x10000 || list >> 47)) {
        uint64_t b = ++broken;
        if (b <= 40) RN_LOG("instance lists: t=%.2f place %d of %d: count %u at %llx; table %llx, now %llx\n", rn_now() / 1e9, at, num, n, (unsigned long long)list,
                            (unsigned long long)table, (unsigned long long)rd64(scene + 0x240));
        return 0;
    }
    return n;
}
// (debugging, patches.txt 140c73b1a) a render model's instance count: the largest so far, and any over 20000
void ind_inst_count(uint32_t n, uint64_t param, uint64_t rsp) {
    static _Atomic uint32_t most; static _Atomic int said; uint32_t was = most;
    if (n > was && n <= 20000 && n > 1000) { most = n; RN_LOG("instances: a model with %u (the most so far), set from %llx\n", n, (unsigned long long)*(uint64_t *)(rsp + 0x48)); }
    if (n <= 20000 || said++ >= 40) return;
    { extern void rn_list_hunt(uint32_t, uint32_t); rn_list_hunt(n, *(const uint32_t *)param); }
    const uint32_t *w = (const uint32_t *)param; char s[400]; int k = 0;
    for (int i = 0; i < 0x30; i++) k += snprintf(s + k, sizeof s - k, "%x ", w[i]);
    RN_LOG("instances: t=%.2f a model with %u, set from %llx: %s\n", rn_now() / 1e9, n, (unsigned long long)*(uint64_t *)(rsp + 0x48), s);
}
