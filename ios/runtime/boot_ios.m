// iOS entry point, replacing boot.c: UIApplicationMain on the main thread, the guest on its own thread (from the DOOM and
// Wolfenstein iOS ports).
//
// Game files: <app Documents>/TheGreatCircle/ (the Steam or GOG folder's contents: base/, the DLLs, ...). Documents is visible in
// Finder and the Files app and to `devicectl device copy`; GREATCIRCLE_GAME_DIR overrides it. The executable is bundled in the app
// (ios/build/TheGreatCircle.exe, the exact file the build translated), so a different exe in the game folder can't be loaded
// against the translated code.
//
// Shaders: the native Metal renderer needs the game's shaders converted at build time (ios/README.md, "Shaders"). A build without
// them (no shaders/greatcircle.metallib in the app) is the capture build: the game starts once, the engine hands over every shader, they are
// written to Documents/spirv, and the app closes by itself. Those files go to the Mac, which converts them for the real build.
#import <UIKit/UIKit.h>
#import <AVFAudio/AVFAudio.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
#include "rt.h"
#include "cocoa.h"
#include "game.h"

void win32_init(int argc, char **argv);
int rt_guest_strip_claimed(void);              // rt.c (ios/patches/framework/0001-ios-claim-guest-strip.patch)
UIViewController *cocoa_ios_root(void);
void cocoa_ios_start(void);

// The game restarts itself through CreateProcess to switch renderer or mode; an iOS app cannot start another
// copy of itself.
int rt_relaunch(int nargs, char **args) {
    (void)args;
    rt_log("[boot] relaunch requested (%d game args): not possible on iOS\n", nargs);
    return 0;
}

static char g_exe[PATH_MAX], g_dir[PATH_MAX];
static int g_argc; static char **g_argv;

// The world geometry pool's default size ("Geometry pool" in Settings): r_worldGeometryManagerPoolCapacity and
// r_worldGeometryManagerPoolSize are both registered with the same text, "672", at 0x142ebec2c in the game's read-only
// data; nothing else uses it. Written before the game's startup code registers them. Checked first: another edition of
// the executable has other addresses, and is left alone.
static void geo_pool_patch(void) {
    const char *mb = getenv("RT_GEO_POOL_MB");
    if (!mb || strlen(mb) != 3) return;
    char *p = (char *)(uintptr_t)0x142ebec2cull;   // the image is loaded at its own base, writable (framework/runtime/rt.c)
    if (memcmp(p, "672\0r_worldGeometryManagerPoolCapacity", 39)) { rt_log("[boot] world geometry pool: not this edition's layout, left at 672 MB\n"); return; }
    memcpy(p, mb, 3);
    rt_log("[boot] world geometry pool %s MB (the game's default 672 changed)\n", mb);
}
static void *game_thread(void *arg) {
    (void)arg;
    pthread_setname_np("Indiana Jones and the Great Circle main");
    rt_init();
    char **gargv = g_argv; int gargc = g_argc;
    if (rt_game.extra_args) {
        int ne = 0; while (rt_game.extra_args[ne]) ne++;
        char **v = calloc((size_t)(gargc + ne + 1), sizeof *v);
        memcpy(v, gargv, (size_t)gargc * sizeof *v);
        for (int i = 0; i < ne; i++) v[gargc++] = (char *)rt_game.extra_args[i];
        gargv = v;
    }
    // Settings app > Indiana Jones and the Great Circle > "Skip intro videos" (default on): id Tech's cvar for the logo videos
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    // full quality again (IPA 38): the memory experiments' choices go back to the game's own, once
    if (![ud boolForKey:@"full_quality_reset_38"]) {
        [ud removeObjectForKey:@"geometry_capacity_mb"]; [ud removeObjectForKey:@"shadow_16bit"];
        if ([ud integerForKey:@"texture_pool_mb"] == 768) [ud removeObjectForKey:@"texture_pool_mb"];
        [ud setBool:YES forKey:@"full_quality_reset_38"];
        rt_log("[boot] settings: geometry pool, 16-bit shadow maps and a 768 MB texture pool set back to full quality (once)\n");
    }
    if (![ud objectForKey:@"skip_intro"] || [ud boolForKey:@"skip_intro"]) {
        char **v = calloc((size_t)(gargc + 3), sizeof *v);
        memcpy(v, gargv, (size_t)gargc * sizeof *v);
        v[gargc++] = "+com_skipIntroVideo"; v[gargc++] = "1";
        gargv = v;
        rt_log("[boot] skipping intro videos\n");
    }
    // Settings > "Dynamic resolution" (on unless turned off): the engine's own scaler lowers the resolution in heavy scenes
    // to hold the frame rate, and raises it again after (rs_enable 1)
    if (![ud objectForKey:@"dyn_res"] || [ud boolForKey:@"dyn_res"]) {
        char **v = calloc((size_t)(gargc + 3), sizeof *v);
        memcpy(v, gargv, (size_t)gargc * sizeof *v);
        v[gargc++] = "+rs_enable"; v[gargc++] = "1";
        gargv = v;
        rt_log("[boot] dynamic resolution on (+rs_enable 1)\n");
    } else rt_log("[boot] dynamic resolution: the game's own setting\n");
    {   // Settings > Indiana Jones and the Great Circle > Graphics > "Texture pool": id Tech's texture streaming pool (is_poolSize, MB). The game
        // otherwise sizes it from its own texture quality setting, and the pool is the largest part of its GPU memory.
        long pool = [ud integerForKey:@"texture_pool_mb"]; if (pool != 768 && pool < 1024) pool = 1024;   // unset until the Settings page is opened, or 512 from an older build (fonts went missing); 768: experimental
        static char ps[16]; snprintf(ps, sizeof ps, "%ld", pool);
        char **v = calloc((size_t)(gargc + 3), sizeof *v);
        memcpy(v, gargv, (size_t)gargc * sizeof *v);
        v[gargc++] = "+is_poolSize"; v[gargc++] = ps;
        gargv = v;
        rt_log("[boot] texture streaming pool %s MB (+is_poolSize)\n", ps);
        // Settings > "Geometry pool" (the game's 672 MB unless chosen): the world geometry pool, one GPU buffer the renderer
        // allocates as it starts. Its size can't be set at launch (+r_worldGeometryManagerPoolCapacity was ignored), so
        // the game's own default, the text "672" both pool settings start from, is changed in memory before the game runs
        // (geo_pool_patch, after the image is loaded)
        long geo = [ud integerForKey:@"geometry_capacity_mb"];
        if (geo >= 256 && geo < 672) { static char gs[8]; snprintf(gs, sizeof gs, "%ld", geo); setenv("RT_GEO_POOL_MB", gs, 1); }
        // Settings > "16-bit shadow maps" (off unless turned on): the renderer's depth-only images, the shadow maps, in
        // 16-bit depth (src/render: rn_format.m, rn_engine.m)
        // 16-bit by default (IPA 83): about 15% cheaper shadow passes, measured with GPU timing; the switch off is full quality
        if (![ud objectForKey:@"shadow_16bit"] || [ud boolForKey:@"shadow_16bit"]) { setenv("RT_SHADOW16", "1", 1); rt_log("[boot] shadow maps 16-bit\n"); }
        else rt_log("[boot] shadow maps 32-bit\n");
        setenv("RT_POOL_MB", ps, 1);   // and the most the texture quality setting may make it (memcaps_ios.c)
        // The video menu refuses settings it estimates won't fit the GPU memory we report (2 GB on iOS): "There is
        // insufficient video memory for the selected settings". The game's own advanced option "Ignore VRAM limits for
        // settings" lifts that check; the real allocations are still governed by the cap and the texture pool.
        char **w = calloc((size_t)(gargc + 3), sizeof *w);
        memcpy(w, gargv, (size_t)gargc * sizeof *w);
        w[gargc++] = "+menu_advanced_ignoreVRAMAmount"; w[gargc++] = "1";
        gargv = w;
        rt_log("[boot] video menu: VRAM limit check off (+menu_advanced_ignoreVRAMAmount 1)\n");
        // GPU memory: the engine's allocator gives back a 16 MB block as soon as it is empty (its default, 1, only on an
        // explicit FreeBlocks), and the shadow map atlas is at most 4096x4096 (the saved shadow quality makes it 8192)
        char **x = calloc((size_t)(gargc + 7), sizeof *x);
        memcpy(x, gargv, (size_t)gargc * sizeof *x);
        x[gargc++] = "+vulkan_VRAMAllocatorFreeEmptyBlocks"; x[gargc++] = "2";
        x[gargc++] = "+r_shadowAtlasWidth"; x[gargc++] = "4096";
        x[gargc++] = "+r_shadowAtlasHeight"; x[gargc++] = "4096";
        gargv = x;
        rt_log("[boot] memory: empty GPU blocks freed at once (+vulkan_VRAMAllocatorFreeEmptyBlocks 2), shadow map at most 4096\n");
    }
    rt_log("[boot] game folder %s\n", g_dir);
    rt_log("[boot] image %s\n", g_exe);
    rt_load_image(g_exe);
    geo_pool_patch();
    if (chdir(g_dir)) { perror(g_dir); return NULL; }
    win32_init(gargc, gargv);
    CPU *c = cpu_new(8u << 20);
    rt_set_cur(c);
    rt_log("[boot] image at 0x%llx, entry 0x%llx, %d functions\n", (unsigned long long)gimage_base, (unsigned long long)gentry, ngfuncs);
    uint64_t r = guest_call(c, gentry, 0, NULL);
    rt_log("[boot] entry returned %llu\n", (unsigned long long)r);
    exit(0);
}



// Resident+swapped (dirty) memory by VM tag, largest first: what is growing.
void rt_ios_vm_stats(int *n, unsigned long long *bytes);
static void vm_tag_summary(char *out, size_t n) {
    static uint64_t bytes[256]; memset(bytes, 0, sizeof bytes);
    vm_address_t a = 0; natural_t depth = 0;
    for (;;) {
        vm_size_t sz = 0; vm_region_submap_info_data_64_t info; mach_msg_type_number_t c = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&info, &c) != KERN_SUCCESS) break;
        if (info.is_submap) { depth++; continue; }
        bytes[info.user_tag & 255] += (uint64_t)(info.pages_dirtied + info.pages_swapped_out) * vm_page_size;
        a += sz;
    }
    int o = snprintf(out, n, "[vmtags]");
    for (int k = 0; k < 5; k++) {
        int best = -1; for (int t = 0; t < 256; t++) if (bytes[t] > (best < 0 ? 64u << 20 : bytes[best])) best = t;
        if (best < 0) break;
        o += snprintf(out + o, n - (size_t)o, " tag%d=%.0fMB", best, bytes[best] / 1048576.0); bytes[best] = 0;
    }
}

// Performance log (every 5 s into the log, with RT_FPS): CPU use per thread, to see what limits the frame rate.
#include <mach/mach.h>
#include <os/proc.h>
// Diagnostics (Settings > Debug > CPU sampler): where the game's threads spend their time. Every 5 ms each thread's
// program counter is read (the thread is paused for that instant) and counted, by its offset in the app's executable;
// every 30 s the 40 commonest are logged with their threads' names ([cpu] lines), for symbolizing on the Mac (atos).
#include <mach-o/loader.h>
#include <dlfcn.h>
typedef struct { uint64_t pc, lr; uint32_t n; char who[24]; } CpuHit;
#define CPU_SLOTS 65536
static CpuHit *cpu_hits;
uint64_t cpu_exe_size = 0x10000000;   // offsets below it are in the executable
static void *cpu_sampler(void *arg) {
    pthread_setname_np("cpu sampler");
    cpu_hits = calloc(CPU_SLOTS, sizeof *cpu_hits);
    const struct mach_header *mh = _dyld_get_image_header(0);
    uintptr_t lo = (uintptr_t)mh; intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    rt_log("[cpu] sampler on: executable at 0x%lx (slide 0x%lx); [cpu] lines give offsets from it\n", (unsigned long)lo, (long)slide);
    thread_act_t self = mach_thread_self();
    uint64_t total = 0, last = CFAbsoluteTimeGetCurrent(), idle = 0;
    for (;;) {
        usleep(5000);
        thread_act_array_t th; mach_msg_type_number_t n;
        if (task_threads(mach_task_self(), &th, &n) != KERN_SUCCESS) continue;
        for (mach_msg_type_number_t i = 0; i < n; i++) {
            if (th[i] == self) { mach_port_deallocate(mach_task_self(), th[i]); continue; }
            thread_basic_info_data_t bi; mach_msg_type_number_t bc = THREAD_BASIC_INFO_COUNT;
            if (thread_info(th[i], THREAD_BASIC_INFO, (thread_info_t)&bi, &bc) == KERN_SUCCESS && bi.run_state == TH_STATE_RUNNING) {
                arm_thread_state64_t st; mach_msg_type_number_t sc = ARM_THREAD_STATE64_COUNT;
                if (thread_suspend(th[i]) == KERN_SUCCESS) {
                    kern_return_t k = thread_get_state(th[i], ARM_THREAD_STATE64, (thread_state_t)&st, &sc);
                    thread_resume(th[i]);
                    if (k == KERN_SUCCESS) {
                        uint64_t pc = (uint64_t)arm_thread_state64_get_pc(st) - lo, lr = (uint64_t)arm_thread_state64_get_lr(st) - lo;
                        // in a system library: the first caller inside the executable, by the frame pointer chain (the
                        // thread is paused; its stack is this process's memory)
                        if (pc > 0x10000000) {
                            extern uint64_t cpu_exe_size; uint64_t fp = (uint64_t)arm_thread_state64_get_fp(st);
                            uint64_t cand = lr;
                            for (int d = 0; d < 12 && cand > cpu_exe_size && fp && !(fp & 7); d++) {
                                vm_size_t got = 0; uint64_t fr[2];
                                if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof fr, (vm_address_t)fr, &got) != KERN_SUCCESS || got != sizeof fr) break;
                                cand = (fr[1] & 0x0000000fffffffffull) - lo; fp = fr[0];
                            }
                            lr = cand;
                        }
                        uint32_t h = (uint32_t)(((pc >> 2) ^ (lr * 31)) * 2654435761u) % CPU_SLOTS;
                        for (int probe = 0; probe < 64; probe++, h = (h + 1) % CPU_SLOTS) {
                            if (cpu_hits[h].n && (cpu_hits[h].pc != pc || cpu_hits[h].lr != lr)) continue;
                            if (!cpu_hits[h].n) {
                                cpu_hits[h].pc = pc; cpu_hits[h].lr = lr;
                                pthread_t pt = pthread_from_mach_thread_np(th[i]);
                                if (!pt || pthread_getname_np(pt, cpu_hits[h].who, sizeof cpu_hits[h].who) || !cpu_hits[h].who[0]) strcpy(cpu_hits[h].who, "?");
                            }
                            cpu_hits[h].n++; total++; break;
                        }
                    }
                }
            } else idle++;
            mach_port_deallocate(mach_task_self(), th[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th);
        double now = CFAbsoluteTimeGetCurrent();
        if (now - last >= 30) {
            last = now;
            CpuHit top[40] = {0};
            for (uint32_t h = 0; h < CPU_SLOTS; h++) {
                if (!cpu_hits[h].n) continue;
                int k = 39; if (cpu_hits[h].n <= top[k].n) continue;
                while (k > 0 && top[k - 1].n < cpu_hits[h].n) { top[k] = top[k - 1]; k--; }
                top[k] = cpu_hits[h];
            }
            rt_log("[cpu] %llu samples of running threads in 30 s; top program counters:\n", (unsigned long long)total);
            for (int k = 0; k < 40 && top[k].n; k++) {
                // outside the executable: the system library function's name (dladdr), and the caller (lr) either way
                char nm[160] = ""; Dl_info di;
                if (top[k].pc > 0x10000000 && dladdr((void *)(uintptr_t)(top[k].pc + lo), &di) && di.dli_sname)
                    snprintf(nm, sizeof nm, " %s+%ld (%s)", di.dli_sname, (long)((uintptr_t)(top[k].pc + lo) - (uintptr_t)di.dli_saddr), di.dli_fname ? strrchr(di.dli_fname, '/') + 1 : "?");
                rt_log("[cpu] 0x%llx %u %.1f%% %s%s, called from 0x%llx\n", (unsigned long long)top[k].pc, top[k].n, 100.0 * top[k].n / (total ? total : 1), top[k].who, nm, (unsigned long long)top[k].lr);
            }
            memset(cpu_hits, 0, CPU_SLOTS * sizeof *cpu_hits); total = 0;
        }
    }
    return NULL;
}
static void *perf_thread(void *arg) {
    pthread_setname_np("perf monitor");
    // every 1 s for the first 120 s (launch and the first level load, where the capture build was closing), then every 5 s
    for (int elapsed = 0;;) {
        int step = elapsed < 120 ? 1 : 5;
        sleep((unsigned)step); elapsed += step;
        thread_act_array_t th; mach_msg_type_number_t n = 0;
        if (task_threads(mach_task_self(), &th, &n)) continue;
        char line[1024]; int o = snprintf(line, sizeof line, "[perf]");
        for (mach_msg_type_number_t i = 0; i < n; i++) {
            thread_basic_info_data_t bi; mach_msg_type_number_t c = THREAD_BASIC_INFO_COUNT;
            if (thread_info(th[i], THREAD_BASIC_INFO, (thread_info_t)&bi, &c)) continue;
            double cpu = bi.cpu_usage / 10.0;
            if (cpu < 3.0) continue;
            char name[64] = "?"; pthread_t pt = pthread_from_mach_thread_np(th[i]);
            if (pt) pthread_getname_np(pt, name, sizeof name);
            if (o < 900) o += snprintf(line + o, sizeof line - (size_t)o, " %s=%.0f%%", name[0] ? name : "?", cpu);
        }
        for (mach_msg_type_number_t i = 0; i < n; i++) mach_port_deallocate(mach_task_self(), th[i]);
        vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th);
        { task_vm_info_data_t vi; mach_msg_type_number_t vc = TASK_VM_INFO_COUNT;
          if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vc) == KERN_SUCCESS)
              o += snprintf(line + o, sizeof line - (size_t)o, " | footprint=%.0fMB avail=%.0fMB", vi.phys_footprint / 1048576.0, os_proc_available_memory() / 1048576.0); }
        NSProcessInfo *pi = NSProcessInfo.processInfo;
        { extern _Atomic int rn_fps_cap;
          o += snprintf(line + o, sizeof line - (size_t)o, " | lowPower=%d thermal=%ld cap=%d", pi.lowPowerModeEnabled, (long)pi.thermalState, (int)rn_fps_cap); }
        {   // GPU busy share of the interval (src/render/rn_mtl.m): near 100% means the GPU limits the frame rate
            extern double rn_gpu_busy_take(void) __attribute__((weak));
            if (rn_gpu_busy_take) o += snprintf(line + o, sizeof line - (size_t)o, " gpu=%.0f%%", rn_gpu_busy_take() * 100.0 / step); }
        { extern double cocoa_dl_interval_ms; extern int cocoa_dl_count;
          if (cocoa_dl_count) { o += snprintf(line + o, sizeof line - (size_t)o, " displayLink=%.2fms", cocoa_dl_interval_ms / cocoa_dl_count); cocoa_dl_interval_ms = 0; cocoa_dl_count = 0; } }
        {   // the engine's wait loops (kernel32.c): yields and Sleep(0)s per second, and the share of a core spent napping in them
            extern void rt_ios_yield_take(unsigned long long *, unsigned long long *, unsigned long long *);
            unsigned long long y, z, nap; rt_ios_yield_take(&y, &z, &nap);
            o += snprintf(line + o, sizeof line - (size_t)o, " | waits: yield=%llu/s sleep0=%llu/s napping=%.0f%%", y / (unsigned)step, z / (unsigned)step, nap / 10000.0 / step); }
        rt_log("[perf] t=%ds%s\n", elapsed, line + 6);
        { if (elapsed == 10 || elapsed == 20 || elapsed % 30 == 0) { int rn; unsigned long long rb; rt_ios_vm_stats(&rn, &rb); rt_log("[vm] guest regions=%d (limit 65536) mapped=%lluMB\n", rn, rb >> 20); char vl[400]; vm_tag_summary(vl, sizeof vl); rt_log("%s\n", vl); } }
    }
    return NULL;
}

static void start_game(void) {
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setstacksize(&at, 64u << 20);
    pthread_t t;
    pthread_t pm; pthread_create(&pm, NULL, perf_thread, NULL); pthread_detach(pm);
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"debug_cpu_sampler"]) { pthread_t ps; pthread_create(&ps, NULL, cpu_sampler, NULL); pthread_detach(ps); }
    if (pthread_create(&t, &at, game_thread, NULL)) rt_log("[boot] cannot start the game thread\n");
    pthread_detach(t);
}

static void fatal(UIViewController *root, NSString *title, NSString *msg) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Quit" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { exit(0); }]];
    [root presentViewController:a animated:YES completion:nil];
}

static int is_game_dir(const char *d) {   // the game's data folder
    char p[PATH_MAX]; struct stat st;
    snprintf(p, sizeof p, "%s/base", d);
    return stat(p, &st) == 0 && S_ISDIR(st.st_mode);
}

// ---- frame rate cap (src/render rn_fps_cap; 0 = none). Main thread.
extern _Atomic int rn_fps_cap;
static int fps_user_cap;          // Settings > "Frame rate cap": 60/40/30, 0 = the game's rate
static int fps_game_hz = 60;      // the refresh rate the game picked in its video menu (display_ios.c), 60 until then
static int fps_hot;               // the phone is hot: the heat cap, 30 at serious, 24 at critical (0 = not hot)
static int fps_screen_hz = 120;   // the screen's top rate: the game at that rate means no cap
static int fps_button;            // the FPS button on the key row: 0 = off (the game's rate and Settings decide), else 120/60/40/30
static int fps_screen_denied;     // a cap the screen ran slower than (cocoa_ios.m measures it): 30 instead
static void fps_apply(const char *why) {
    int cap = fps_game_hz > 0 && fps_game_hz < fps_screen_hz ? fps_game_hz : 0;
    if (fps_user_cap && (!cap || fps_user_cap < cap)) cap = fps_user_cap;
    if (fps_button) cap = fps_button < fps_screen_hz ? fps_button : 0;
    if (fps_hot && (!cap || cap > fps_hot)) cap = fps_hot;
    if (NSProcessInfo.processInfo.lowPowerModeEnabled && (!cap || cap > 30)) cap = 30;   // Low Power Mode: 30 fps
    if (cap && cap == fps_screen_denied) cap = 30;   // the screen would not run at this rate: frames past 30 would be drawn and never shown
    if (cap != rn_fps_cap) { rn_fps_cap = cap; rt_log("[fps] %s -> cap %s\n", why, cap ? [NSString stringWithFormat:@"%d fps", cap].UTF8String : "none"); }
}
// cocoa_ios.m: with this cap asked for, the screen kept running at only `hz`. Main thread.
void cocoa_ios_fps_screen_denied(int cap, int hz) {
    if (fps_screen_denied == cap) return;
    fps_screen_denied = cap; char why[64]; snprintf(why, sizeof why, "the screen ran at %d Hz for a %d fps cap", hz, cap); fps_apply(why);
}
// the FPS button (cocoa_ios.m): next choice, Auto -> 60 -> 40 -> 30 -> 120 -> Auto; returns it (0 = Auto). Main thread.
int cocoa_ios_fps_button(int next) {
    static const int order[] = {0, 60, 40, 30, 120};
    static int loaded;
    if (!loaded) { loaded = 1; long b = [NSUserDefaults.standardUserDefaults integerForKey:@"fps_button"]; fps_button = b == 120 || b == 60 || b == 40 || b == 30 ? (int)b : 0; }
    if (next) {
        int i = 0; while (i < 5 && order[i] != fps_button) i++;
        fps_button = order[(i + 1) % 5];
        [NSUserDefaults.standardUserDefaults setInteger:fps_button forKey:@"fps_button"];
        char why[32]; snprintf(why, sizeof why, "FPS button %d", fps_button); fps_apply(why);
    }
    return fps_button;
}
// display_ios.c: the game set a display mode with this refresh rate (its video menu's Refresh Rate)
void cocoa_ios_game_hz(unsigned hz) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ((int)hz == fps_game_hz) return;
        fps_game_hz = (int)hz; char why[48]; snprintf(why, sizeof why, "game refresh rate %u Hz", hz); fps_apply(why);
    });
}
@interface RTSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(strong) UIWindow *window;
@end
// An external display (cable or AirPlay) gets its own scene: the game picture goes there, the touch controls stay on the
// phone (cocoa_ios.m; from the DOOM 2016 port). Without this scene iOS mirrors the phone screen.
void cocoa_ios_external_connect(UIWindowScene *scene);
void cocoa_ios_when_display_ready(void (^go)(void));
void cocoa_ios_external_disconnect(UIWindowScene *scene);
@interface RTExternalSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(strong) UIWindow *window;
@end
@implementation RTExternalSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)opts {
    rt_log("[scene] external display scene connecting\n");
    cocoa_ios_external_connect((UIWindowScene *)scene);
}
- (void)sceneDidDisconnect:(UIScene *)scene { cocoa_ios_external_disconnect((UIWindowScene *)scene); }
@end
@interface RTiOSDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation RTiOSDelegate
- (UISceneConfiguration *)application:(UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)s options:(UISceneConnectionOptions *)o {
    rt_log("[scene] configuration for session role %s\n", s.role.UTF8String);
    if ([s.role isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive]) {
        UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"External" sessionRole:s.role];
        c.delegateClass = [RTExternalSceneDelegate class];
        return c;
    }
    UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:s.role];
    c.delegateClass = [RTSceneDelegate class];
    return c;
}
- (UIInterfaceOrientationMask)application:(UIApplication *)a supportedInterfaceOrientationsForWindow:(UIWindow *)w { return UIInterfaceOrientationMaskLandscape; }
@end
@implementation RTSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)opts {
    UIApplication *app = UIApplication.sharedApplication;
    static int started; static __weak UIWindowScene *main_scene;
    if (started++) {
        if (main_scene && main_scene != scene && main_scene.activationState != UISceneActivationStateUnattached) {
            // a second app window (possible on iPad, for external displays): close it
            [app requestSceneSessionDestruction:session options:nil errorHandler:nil];
            return;
        }
        // the system dropped the phone's scene and made a new one: put the running game back in it
        main_scene = (UIWindowScene *)scene;
        self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
        self.window.rootViewController = cocoa_ios_root();
        [self.window makeKeyAndVisible];
        rt_log("[app] reattached to a new phone scene\n");
        return;
    }
    main_scene = (UIWindowScene *)scene;
    setvbuf(stderr, NULL, _IONBF, 0);
    NSString *logName = [NSString stringWithUTF8String:rt_game.log_name];   // GreatCircle-recomp(.log, .prev.log, ...)
    { NSString *d0 = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject; NSString *lf = [d0 stringByAppendingPathComponent:[logName stringByAppendingString:@".log"]];
      // keep the earlier sessions: relaunching after a crash must not erase its log (.prev is the last one, .prev2/3 before it)
      for (int k = 3; k >= 1; k--) {
          NSString *from = k == 1 ? lf : [d0 stringByAppendingPathComponent:[logName stringByAppendingString:k == 2 ? @".prev.log" : @".prev2.log"]];
          NSString *to = [d0 stringByAppendingPathComponent:k == 1 ? [logName stringByAppendingString:@".prev.log"] : [NSString stringWithFormat:@"%@.prev%d.log", logName, k]];
          rename(from.fileSystemRepresentation, to.fileSystemRepresentation);
      }
      freopen(lf.fileSystemRepresentation, "w", stderr); setvbuf(stderr, NULL, _IONBF, 0); fprintf(stderr, "[boot] launched, strip claimed: %d\n", rt_guest_strip_claimed()); }
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UIViewController *root = cocoa_ios_root();
    self.window.rootViewController = root;
    [self.window makeKeyAndVisible];
    cocoa_ios_start();
    app.idleTimerDisabled = YES;
    setenv("RT_FPS", "1", 0);
    { NSInteger t = [NSUserDefaults.standardUserDefaults integerForKey:@"debug_present_test"]; if (t > 0) { char v[8]; snprintf(v, sizeof v, "%ld", (long)t); setenv("RT_RN_PRESENT_TEST", v, 0); } }
    { id v = [NSUserDefaults.standardUserDefaults objectForKey:@"rt_skip"]; if (v && ![v boolValue]) setenv("RT_RN_NO_SKIP", "1", 0); }   // Settings > Debug: moving objects rebuilt every other frame (on unless switched off)
    { id v = [NSUserDefaults.standardUserDefaults objectForKey:@"rt_refit"]; if (v && ![v boolValue]) setenv("RT_RN_NO_REFIT", "1", 0); }   // Settings > Debug: ray tracing cheap updates (on unless switched off)
    {   // diagnostics: what the game reads for the Debug switches, from its defaults and from the file the Settings app writes
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"?";
        NSString *pf = [NSString stringWithFormat:@"%@/Library/Preferences/%@.plist", NSHomeDirectory(), bid];
        NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:pf];
        NSString *(^show)(id) = ^NSString *(id v) { return v ? [v description] : @"(not set)"; };
        for (NSString *k in @[ @"debug_frame_stamp", @"debug_present_test", @"rt_refit", @"rt_skip", @"debug_metal3" ])
            rt_log("[settings] %s: defaults %s, file %s\n", k.UTF8String, show([ud objectForKey:k]).UTF8String, show(file[k]).UTF8String);
        rt_log("[settings] app id %s, file %s (%s)\n", bid.UTF8String, pf.UTF8String, file ? "read" : "missing");
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            static double last; double now = CFAbsoluteTimeGetCurrent(); if (now - last < 1) return; last = now;
            rt_log("[settings] changed: frame stamp %s, present test %s\n", show([ud objectForKey:@"debug_frame_stamp"]).UTF8String,
                   show([ud objectForKey:@"debug_present_test"]).UTF8String);
        }];
    }
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"debug_cpu_sampler"]) setenv("RT_WAIT_STATS", "1", 0);
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"debug_gpu_times"]) { setenv("RT_RN_GPUPROF", "1", 0); rt_log("[boot] GPU timing on (Settings > Debug)\n"); }   // [wait] lines (handles_stats_ios.inc)
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"debug_frame_stamp"]) { setenv("RT_RN_FRAME_STAMP", "1", 0); rt_log("[boot] frame number stamp on (Settings > Debug)\n"); }
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"debug_metal3"]) { setenv("RT_RN_METAL3", "1", 0); rt_log("[boot] Metal 3 (Settings > Debug): frame dumps on, hold MEM\n"); }
    if (!getenv("GREATCIRCLE_ONLINE_LOGIN")) setenv("RT_NO_HTTP", "1", 0);
    setenv("GREATCIRCLE_STEAM_OFFLINE", "1", 0);   // no Steam client on iOS: saves go to Documents/SteamCloud (ios/runtime/steam_storage_ios.inc)
    // Settings > Indiana Jones and the Great Circle > Graphics (an environment variable set in Xcode still wins: overwrite 0)
    { NSUserDefaults *g = NSUserDefaults.standardUserDefaults;
      long vram = [g integerForKey:@"vram_mb"]; if (vram <= 0) vram = 2048;   // unset until the Settings page is opened: the default
      char vs[16]; snprintf(vs, sizeof vs, "%ld", vram); setenv("RT_VRAM_MB", vs, 0);
      BOOL rt = [g objectForKey:@"ray_tracing"] == nil || [g boolForKey:@"ray_tracing"];   // on unless turned off
      if (!rt) setenv("RT_RN_NO_RT", "1", 0);
      [g removeObjectForKey:@"gpu_limit_mb"];   // "GPU memory hard limit": no longer offered (a test cap; a saved choice is cleared)
      {   // The frame rate cap: the lowest of the game's refresh rate (its video menu: 30/40/60/120 Hz, display_ios.c; 60 until
          // it picks one), Settings > "Frame rate cap" (the game's rate unless 60, 40 or 30 is chosen), and 30 fps while
          // iOS reports the phone serious hot (24 at critical) (back after 30 s at fair/nominal). The resolution is not changed.
          long v = [g integerForKey:@"fps_cap"];
          fps_user_cap = v > 0 && v < 120 ? (int)v : 0;
          { long b = [g integerForKey:@"fps_button"]; fps_button = b == 120 || b == 60 || b == 40 || b == 30 ? (int)b : 0; }   // unset, 0, or the earlier "120 fps" choice: the game's rate decides
          static NSTimer *cool_timer;
          void (^check)(void) = ^{
              NSProcessInfoThermalState s = NSProcessInfo.processInfo.thermalState;
              static const char *names[] = {"nominal", "fair", "serious", "critical"};
              char why[64]; snprintf(why, sizeof why, "state %s", s <= 3 ? names[s] : "?");
              if (s >= NSProcessInfoThermalStateSerious) { [cool_timer invalidate]; cool_timer = nil; fps_hot = s >= NSProcessInfoThermalStateCritical ? 24 : 30; fps_apply(why); }
              else if (fps_hot && !cool_timer) {
                  rt_log("[thermal] %s: the cap stays 30 s more\n", why);
                  cool_timer = [NSTimer scheduledTimerWithTimeInterval:30 repeats:NO block:^(NSTimer *t) {
                      cool_timer = nil;
                      if (NSProcessInfo.processInfo.thermalState < NSProcessInfoThermalStateSerious) { fps_hot = 0; fps_apply("cooled for 30 s"); }
                  }];
              }
          };
          dispatch_async(dispatch_get_main_queue(), ^{
              fps_screen_hz = (int)UIScreen.mainScreen.maximumFramesPerSecond;
              fps_apply("start");
              check();
              [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil
                  queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { check(); }];
              [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoPowerStateDidChangeNotification object:nil
                  queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                      fps_apply(NSProcessInfo.processInfo.lowPowerModeEnabled ? "Low Power Mode on" : "Low Power Mode off"); }];
          });
          rt_log("[boot] frame rate: the game's refresh rate (60 Hz until it picks one)%s, 40 fps while the phone is hot, 30 fps in Low Power Mode\n",
                 fps_user_cap ? [NSString stringWithFormat:@", at most %d fps (Settings)", fps_user_cap].UTF8String : "");
      }
      {   // "Always report a controller" (on unless turned off; devnotify_ios.c): the game stops reading XInput slot 0
          // once it reports no controller and doesn't look again, so a controller connected later did nothing.
          // (playable-3..9: the same switch, "Keep controller slot 1 connected", key pad_always, off by default)
          BOOL on = [g objectForKey:@"pad_report_always"] ? [g boolForKey:@"pad_report_always"] : YES;
          if (on) setenv("RT_PAD_ALWAYS", "1", 0);
          rt_log("[boot] always report a controller: %s\n", on ? "on" : "off");
      }
      rt_log("[boot] graphics: GPU memory for the game %s MB, ray tracing %s\n", getenv("RT_VRAM_MB"), getenv("RT_RN_NO_RT") ? "off" : "on"); }

    AVAudioSession *as = AVAudioSession.sharedInstance;
    [as setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:nil];
    [as setPreferredSampleRate:48000 error:nil];
    [as setActive:YES error:nil];

    if (!rt_guest_strip_claimed()) {
        rt_log("[boot] the guest address range 0x140000000 was not available in this launch\n");
        dispatch_async(dispatch_get_main_queue(), ^{
            fatal(root, @"Couldn't reserve memory",
                  @"iOS placed something in the address range the game needs. This happens on some launches. Quit and open the app again.");
        });
        return;
    }
    const char *env = rt_game_env("GAME_DIR");
    snprintf(g_dir, sizeof g_dir, "%s", env && *env ? env : [docs stringByAppendingPathComponent:@"TheGreatCircle"].fileSystemRepresentation);
    mkdir([docs stringByAppendingPathComponent:@"TheGreatCircle"].fileSystemRepresentation, 0755);   // so the folder shows in the Files app
    if (!is_game_dir(g_dir)) {
        NSString *msg = @"Copy the contents of your Indiana Jones and the Great Circle folder (the one with the base folder and TheGreatCircle.exe in it) to the "
                        @"app's TheGreatCircle folder (Finder > this iPhone > Files > Indiana Jones and the Great Circle, or the Files app), then reopen the app.";
        dispatch_async(dispatch_get_main_queue(), ^{ fatal(root, @"Game files not found", msg); });
        return;
    }
    // the DRM-free executable bundled at build time (ios/BUILDING.md)
    NSString *img = rt_game.image ? [NSBundle.mainBundle pathForResource:[NSString stringWithUTF8String:rt_game.image] ofType:nil] : nil;
    if (!img) {
        dispatch_async(dispatch_get_main_queue(), ^{ fatal(root, @"App is incomplete", @"TheGreatCircle.exe was not built into the app. Rebuild it following ios/BUILDING.md."); });
        return;
    }
    snprintf(g_exe, sizeof g_exe, "%s", img.fileSystemRepresentation);
    static char *argv0[] = { "TheGreatCircle.exe", NULL };
    g_argc = 1; g_argv = argv0;
    // The capture build (no converted shaders in the app): say what happens, then start the game to collect them.
    NSString *lib = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"shaders/greatcircle.metallib"];
    BOOL recapture = [NSUserDefaults.standardUserDefaults boolForKey:@"recapture_shaders"];
    if (![NSFileManager.defaultManager fileExistsAtPath:lib] || recapture) {
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"recapture_shaders"];
        NSString *spirv = [docs stringByAppendingPathComponent:@"spirv"];
        mkdir(spirv.fileSystemRepresentation, 0755);
        setenv("RT_RN_SHADER_CAPTURE", spirv.fileSystemRepresentation, 1);
        rt_log("[boot] shader capture run into %s\n", spirv.fileSystemRepresentation);
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Collecting shaders"
            message:@"This build has no shaders yet. The game starts once with a black screen (up to a few minutes), collects them into the "
                    @"app's spirv folder and closes by itself. Then copy that folder to your Mac to make the playable build (ios/BUILDING.md)."
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"Start" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { start_game(); }]];
        dispatch_async(dispatch_get_main_queue(), ^{ [root presentViewController:a animated:YES completion:nil]; });
        return;
    }
    cocoa_ios_when_display_ready(^{ start_game(); });   // with a display plugged in, after its scene connects
}
@end

int main(int argc, char **argv) {
    // before UIKit or Metal start: Metal reads it once
    @autoreleasepool { [NSUserDefaults.standardUserDefaults removeObjectForKey:@"metal_hud"]; }   // (the HUD button is gone: a choice left on is cleared)
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([RTiOSDelegate class])); }
}
