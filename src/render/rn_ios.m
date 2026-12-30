// The renderer's iPhone and iPad side (nothing of it is in a Mac build).
//
//   the capture build   an app with no shader library in it collects the game's shaders: rn_shader.m's capture run,
//                       into Documents/spirv, which the Files app and the Finder show. Copied to a Mac,
//                       `make shaders PLATFORM=ios` converts them, and the next app built carries the library.
//   the background      iOS refuses GPU work from an app that is not in front, and what follows a refused command
//                       buffer can hang: commits wait until the app is back.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#include <pthread.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <unistd.h>
#include <signal.h>
#include <setjmp.h>
#include <fcntl.h>
#include <execinfo.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <os/proc.h>
#include <malloc/malloc.h>
#include <dlfcn.h>
#include "rn.h"
#include <time.h>
static uint64_t rn_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
#include "cocoa.h"

// ---------------- the app isn't in front: GPU work is paused, and its memory saved to a file (rn_swapout.m) ----------------
// RN_IOS_GATE (rn_objects.h) is held around everything that gives the GPU work or changes the engine's heaps. Closed, it
// lets no thread in; those inside finish, and the save waits for them (gate_empty).
static pthread_mutex_t gate_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gate_cv = PTHREAD_COND_INITIALIZER;
static bool gate_closed; static int gate_in; static uint64_t gate_opened;
static _Atomic bool front = true;   // the app is in front, or on its way there
static __thread int gate_depth;
void rn_ios_enter(void) {
    if (gate_depth++) return;
    pthread_mutex_lock(&gate_mu);
    while (gate_closed) pthread_cond_wait(&gate_cv, &gate_mu);
    gate_in++;
    pthread_mutex_unlock(&gate_mu);
}
void rn_ios_leave(int *unused) {
    if (--gate_depth) return;
    pthread_mutex_lock(&gate_mu);
    if (!--gate_in && gate_closed) pthread_cond_broadcast(&gate_cv);
    pthread_mutex_unlock(&gate_mu);
}
static bool gate_empty(void) {   // within 2 s
    uint64_t end = rn_now() + 2000000000ull;
    pthread_mutex_lock(&gate_mu);
    while (gate_in && rn_now() < end) { struct timespec t = { 0, 100000000 }; pthread_cond_timedwait_relative_np(&gate_cv, &gate_mu, &t); }
    bool empty = !gate_in;
    pthread_mutex_unlock(&gate_mu);
    return empty;
}
// rn_debug.m's freeze recorder: a frame that began at t has been held up by the pause
bool rn_ios_paused_since(uint64_t t) { pthread_mutex_lock(&gate_mu); bool p = gate_closed || gate_opened > t; pthread_mutex_unlock(&gate_mu); return p; }

void rn_swap_save(bool (*stop)(void)); bool rn_swap_restore(bool (*stop)(void)); uint64_t rn_swap_pending(void); void rn_swap_clean(void);   // rn_swapout.m
static bool is_front(void) { return front; }
static bool is_away(void) { return !front; }
static dispatch_queue_t swap_q(void) {   // every save and restore, one after the other
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("gpu swap", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)); });
    return q;
}
static double footprint(void) {
    task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS ? vi.phys_footprint / 1048576.0 : 0;
}
static uint64_t back_since;   // swap_q: when the app was first wanted again (0: it isn't waiting)
// swap_q. The memory is taken back once iOS allows it: for a moment after "foreground" the app is still held to the
// background's limit (about 6 GB), and going over it there gets it closed (seen in the DOOM Eternal port).
static void resume_step(void) {
    if (!front) { back_since = 0; return; }
    if (!back_since) back_since = rn_now();
    uint64_t need = rn_swap_pending(), room = os_proc_available_memory(); double waited = (rn_now() - back_since) / 1e9;
    bool ready = !need || room >= need + (512ull << 20) || waited > 20;
    if (!ready || !rn_swap_restore(is_away)) {
        static int said; if (said++ % 10 == 0) RN_LOG("app: %.0f MB of GPU memory to copy back, %.0f MB free after %.1f s: waiting\n", need / 1048576.0, room / 1048576.0, waited);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), swap_q(), ^{ resume_step(); });
        return;
    }
    pthread_mutex_lock(&gate_mu);
    bool open = front && gate_closed;   // (not when it has just gone away again)
    if (open) { gate_closed = false; gate_opened = rn_now(); pthread_cond_broadcast(&gate_cv); }
    pthread_mutex_unlock(&gate_mu);
    if (open) RN_LOG("GPU work resumed %.1f s after the app came back; %.0f MB used\n", (rn_now() - back_since) / 1e9, footprint());
    back_since = 0;
}
static void app_back(void) {   // main thread
    pthread_mutex_lock(&gate_mu); front = true; bool closed = gate_closed; pthread_mutex_unlock(&gate_mu);
    if (closed) dispatch_async(swap_q(), ^{ if (!back_since) resume_step(); });   // (one that waits goes on by itself)
}
static void app_away(void) {   // main thread
    pthread_mutex_lock(&gate_mu); front = false; bool was = gate_closed; gate_closed = true; pthread_mutex_unlock(&gate_mu);
    if (!was) RN_LOG("GPU work paused: the app isn't in front; %.0f MB used\n", footprint());
    UIApplication *app = UIApplication.sharedApplication;   // time to finish the save after the app has gone
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    void (^end)(void) = ^{ if (task != UIBackgroundTaskInvalid) { [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; } };
    task = [app beginBackgroundTaskWithName:@"save GPU memory" expirationHandler:end];
    dispatch_async(swap_q(), ^{
        if (!front) { if (gate_empty()) rn_swap_save(is_front); else RN_LOG("gpu swap: the game was still busy with the GPU after 2 s: nothing saved\n"); }
        dispatch_async(dispatch_get_main_queue(), end);
    });
}
static void app_gone(void) {   // main thread, in the background
    app_away();   // (once more: what a save stopped by a short return left)
    dispatch_async(swap_q(), ^{
        if (front) return;
        double a = footprint(); malloc_zone_pressure_relief(NULL, 0);
        RN_LOG("app: in the background with %.0f MB (%.0f before unused memory was given back)\n", footprint(), a);
    });
}

// rn_shader.m: the capture run is over. The app closes itself, so it says what to do next first. A run that gave up
// waiting has still saved every shader the engine made, and a second run adds what is missing.
void rn_ios_capture_done(unsigned shaders, bool complete) {
    char text[700];
    snprintf(text, sizeof text, "%u shaders were made by the game and saved to this app's spirv folder (Files app, On My iPhone).%s\n\n"
             "%s The app closes now.", shaders,
             rn_rt_enabled() ? "" : " This device has no hardware ray tracing, so the ray tracing ones are missing.",
             complete ? "Copy that folder to the Mac to make the build that plays."
                      : "The game didn't settle within 5 minutes, so some may be missing. Keep the folder: opening the app again adds "
                        "to it. The log is in the logs folder.");
    cocoa_alert(complete ? "Shaders collected" : "Shaders may be incomplete", text);
}

// The framework writes its logs to Library/Logs, which nothing on the phone shows: that name is made a link to
// Documents/logs, which the Files app and the Finder do. (Relative: the container's path changes with an update.)
static void show_logs(const char *home) {
    char logs[1100], link_path[1100];
    snprintf(logs, sizeof logs, "%s/Documents/logs", home);
    snprintf(link_path, sizeof link_path, "%s/Library/Logs", home);
    mkdir(logs, 0755);
    symlink("../Documents/logs", link_path);   // (fails, and leaves it alone, when there is one)
}

// What ends the app without the runtime's crash handler (rt.c) seeing it. A trap instruction (SIGTRAP) is how Apple's
// malloc, dispatch and Metal checks stop a program. Addresses are as linked: `atos -o build-ios/boot -arch arm64 <address>`.
static void on_trap(int sig, siginfo_t *info, void *context) {
    ucontext_t *u = context;
    uint64_t slide = (uint64_t)_dyld_get_image_vmaddr_slide(0), pc = u->uc_mcontext->__ss.__pc, lr = u->uc_mcontext->__ss.__lr;
    RN_LOG("signal %d: pc 0x%llx, lr 0x%llx (as linked), app loaded at +0x%llx\n", sig, pc - slide, lr - slide, slide);
    void *at[48]; int n = backtrace(at, 48);
    backtrace_symbols_fd(at, n, STDERR_FILENO);
    for (int i = 0; i < n; i++) RN_LOG("  0x%llx\n", (uint64_t)(uintptr_t)at[i] - slide);
    signal(sig, SIG_DFL);   // (back to the instruction: iOS writes its own report too)
}
// A fault: which library and where, down the native stack. The runtime's own handler (rt.c) then logs the guest's side.
static struct sigaction runtime_action[32];
// Metal opening the shader archive (rn_pipeline.m) or taking a pipeline from it: a fault in there must not end the game.
// It is left where it was, and a file says not to use this archive again: the phone compiles its shaders instead.
static __thread sigjmp_buf guard_back; static __thread volatile sig_atomic_t guarded;
static char guard_file[1100];
static void watch_faults(void);
bool rn_ios_guard(void (^work)(void)) {   // false: it faulted
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu); watch_faults(); pthread_mutex_unlock(&mu);
    if (sigsetjmp(guard_back, 1)) return false;
    guarded = 1; work(); guarded = 0;
    return true;
}
// name: of this very archive (its size and date). false: it crashed the app before
bool rn_ios_archive_ok(const char *name) {
    snprintf(guard_file, sizeof guard_file, "%s/Library/Caches/%s.crashed", getenv("HOME") ?: "", name);
    return access(guard_file, F_OK) != 0;
}
static void on_fault(int sig, siginfo_t *info, void *context) {
    extern __thread const char *rn_step; extern __thread void *rn_step_obj;
    ucontext_t *u = context;
    static _Atomic int in, in_guard;
    bool was_guarded = guarded; guarded = 0;
    if (was_guarded && guard_file[0]) { int fd = open(guard_file, O_CREAT | O_WRONLY, 0644); if (fd >= 0) close(fd); }
    if (was_guarded ? !in_guard++ : !in++) {
        void *at[42]; at[0] = (void *)u->uc_mcontext->__ss.__pc; at[1] = (void *)u->uc_mcontext->__ss.__lr;
        int n = 2 + backtrace(at + 2, 40);
        RN_LOG("fault: signal %d at %p, last step in Metal: %s (%p)\n", sig, info->si_addr, rn_step ? rn_step : "none", rn_step_obj);
        for (int i = 0; i < n; i++) {
            Dl_info d;
            if (!dladdr(at[i], &d) || !d.dli_fname) { RN_LOG("  %s %p\n", i == 0 ? "pc" : i == 1 ? "lr" : "  ", at[i]); continue; }
            const char *file = strrchr(d.dli_fname, '/');
            RN_LOG("  %s %s +0x%llx  %s\n", i == 0 ? "pc" : i == 1 ? "lr" : "  ", file ? file + 1 : d.dli_fname,
                   (unsigned long long)((uint64_t)at[i] - (uint64_t)d.dli_fbase), d.dli_sname ? d.dli_sname : "");
        }
        RN_LOG("  x0 %llx x1 %llx x2 %llx x8 %llx x19 %llx x20 %llx x21 %llx\n", u->uc_mcontext->__ss.__x[0], u->uc_mcontext->__ss.__x[1],
               u->uc_mcontext->__ss.__x[2], u->uc_mcontext->__ss.__x[8], u->uc_mcontext->__ss.__x[19], u->uc_mcontext->__ss.__x[20], u->uc_mcontext->__ss.__x[21]);
    }
    if (was_guarded) siglongjmp(guard_back, 1);
    struct sigaction *r = &runtime_action[sig & 31];
    if (r->sa_flags & SA_SIGINFO && r->sa_sigaction) r->sa_sigaction(sig, info, context);
}
static void watch_faults(void) {   // (from the memory log's loop: the runtime installs its handlers when the game starts)
    static const int sigs[] = {SIGSEGV, SIGBUS, SIGILL, SIGABRT};
    for (int i = 0; i < 4; i++) {
        struct sigaction now;
        if (sigaction(sigs[i], NULL, &now) || !(now.sa_flags & SA_SIGINFO) || now.sa_sigaction == on_fault || !now.sa_sigaction) continue;
        runtime_action[sigs[i]] = now;
        now.sa_sigaction = on_fault;
        sigaction(sigs[i], &now, NULL);
    }
}

// Where the game is before its menu: idShellState::UpdatePreMapLoadState (140f63ac0), a state machine in gameLocal
// (144c6c4c0 + 0x3810). State 5 waits for the background pipelines ("Building shaders": 1445112fc of 1445112f8, and the
// ray tracing pipeline's state 144511180 at 3), then for the save game tasks (144c6e240); 7 is done.
static uint64_t peek(uint64_t at, int size) {
    uint64_t v = 0; vm_size_t got = 0;
    if (at < 0x10000 || vm_read_overwrite(mach_task_self(), at, size, (vm_address_t)&v, &got) != KERN_SUCCESS) return ~0ull;
    return v;
}
bool rn_ios_pipelines_done(void) {
    uint32_t total = (uint32_t)peek(0x1445112f8, 4), done = (uint32_t)peek(0x1445112fc, 4);
    return total && total != ~0u && done >= total;
}
static uint64_t task_at(uint64_t object, int field) {   // an async task: 0 none or finished
    uint64_t t = object && object != ~0ull ? peek(object + field, 8) : 0;
    return t && t != ~0ull ? peek(t + 8, 8) : 0;
}
static void startup_log(void) {
    extern void rn_compile_status(char *, size_t);
    static uint64_t last; static uint32_t was = ~0u; static bool over;
    uint64_t now = rn_now(); uint32_t state = (uint32_t)peek(0x144c6fcdc, 4);
    if (over || (state == was && now - last < 5000000000ull)) return;
    was = state; last = now;
    char c[300]; rn_compile_status(c, sizeof c);
    uint64_t saves = peek(0x144c6e240, 8), user = peek(0x144a1dc50, 8);
    RN_LOG("start-up: state %u; pipelines %u of %u, ray tracing %u; saves %llx: %llx %llx %llx; user %llx: %llx %llx %llx; map loading %llu\n", state,
           (uint32_t)peek(0x1445112fc, 4), (uint32_t)peek(0x1445112f8, 4), (uint32_t)peek(0x144511180, 4),
           saves, task_at(saves, 0x50), task_at(saves, 0x58), task_at(saves, 0x60),
           user, task_at(user, 0x18), task_at(user, 0x88), task_at(user, 0x90), peek(0x144c6c648, 1));
    RN_LOG("start-up: %s\n", c);
    // What state 1 waits for: a player, the sign-in lock free, and the sign-in task finished (its result at +0x20: 0 pending)
    uint64_t lock = task_at(user, 0x88), task = task_at(user, 0x90);
    RN_LOG("start-up: sign-in: lock taken %lld, task result %lld (class %llx); backend offline %lld\n",
           lock ? (long long)peek(lock + 4, 1) : -1, task ? (long long)peek(task + 0x20, 8) : -1,
           task ? peek(task, 8) : 0, (long long)(uint32_t)peek(peek(0x143eb1160, 8) + 8, 4));
    if (state == 7) over = true;
}

static void on_exit_log(void) { RN_LOG("the app is exiting normally (exit)\n"); }
// The game has to sit at 0x140000000. The runtime maps that range as the app starts, but the system's own libraries start
// first, and in some launches their memory was already there: the app closed at once. So the app's file asks for the
// range itself: a segment with nothing in it, from the end of the app's data (0x10cef4000 + the random slide) to well
// past the game's end, mapped before any code runs. It takes addresses, no memory. +load comes before the runtime's
// constructor: it gives the range back for that one to map.
#define HOLD_SIZE 0x40000000
__asm__(".zerofill __HOLD,__hold,_rn_hold,0x40000000,14");
extern char rn_hold[];
extern const uint64_t gimage_base, gimage_size;
static uint64_t hold_at; static bool hold_ok;
@interface RnHold : NSObject
@end
@implementation RnHold
+ (void)load {
    uint64_t at = hold_at = (uint64_t)(uintptr_t)rn_hold, want = gimage_base, end = want + ((gimage_size + 0x3fff) & ~0x3fffull);
    hold_ok = at <= want && at + HOLD_SIZE >= end;
    if (hold_ok) munmap((void *)(uintptr_t)want, end - want);
    else munmap((void *)(uintptr_t)at, HOLD_SIZE);   // (not where it helps: out of the way, as if it had not been there)
}
@end
// iOS kills an app over its memory limit with no signal: how close it was is in the log. A line at each 256 MB of change,
// and every 30 s; four looks a second until the game is in its menu, then one. The map of the footprint walks thousands of
// mappings, and holds up every thread that needs a new page meanwhile: only as the game starts and loads (once in a
// level too until 60: on a busy phone that took 21 and 54 seconds of play).
// What the footprint is made of: written (or compressed) pages by the kernel's tag for each mapping (vm_statistics.h: 0 the
// runtime's own mappings, the game's VirtualAlloc among them; 1 to 12 malloc; 30 stacks; 33 app data; 88, 100 GPU), and the
// largest mappings.
static void memory_map(void) {
    static uint64_t tag[256]; struct { uint64_t at, size, used; unsigned tag; } big[8] = {{0}};
    memset(tag, 0, sizeof tag);
    vm_address_t at = 0; vm_size_t size = 0; natural_t depth = 0; unsigned regions = 0;
    for (;;) {
        vm_region_submap_info_data_64_t r; mach_msg_type_number_t n = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &at, &size, &depth, (vm_region_recurse_info_t)&r, &n) != KERN_SUCCESS) break;
        if (r.is_submap) { depth++; continue; }
        uint64_t used = ((uint64_t)r.pages_dirtied + r.pages_swapped_out) * vm_kernel_page_size;
        tag[r.user_tag & 255] += used; regions++;
        int low = 0; for (int i = 1; i < 8; i++) if (big[i].used < big[low].used) low = i;
        if (used > big[low].used) { big[low].at = at; big[low].size = size; big[low].used = used; big[low].tag = r.user_tag; }
        at += size;
    }
    char s[900] = ""; int k = 0;
    for (int i = 0; i < 256; i++) if (tag[i] >> 24 && k < 800) k += snprintf(s + k, sizeof s - k, " %d: %llu", i, tag[i] >> 20);
    RN_LOG("memory by tag (MB, %u mappings):%s\n", regions, s);
    for (k = 0, s[0] = 0; k < 780;) {
        int top = -1; for (int i = 0; i < 8; i++) if (big[i].used && (top < 0 || big[i].used > big[top].used)) top = i;
        if (top < 0) break;
        k += snprintf(s + k, sizeof s - k, " %llx+%llu: %llu (%u)", big[top].at, big[top].size >> 20, big[top].used >> 20, big[top].tag);
        big[top].used = 0;
    }
    RN_LOG("largest mappings (address + size in MB: MB used, tag):%s\n", s);
}
// A line every 10 s of play: how the frame, the heat, each core and the kernel's memory compressor go together over time
static void play_report(void) {
    extern int frame_deadline_threads(void);
    extern _Atomic uint64_t ind_frames; extern void rn_cores_line(int, char *, size_t);
    extern double ind_cpu_joules(double *); static double j0, p0; double p = 0, j = ind_cpu_joules(&p);
    static uint64_t t0, f0; static vm_statistics64_data_t v0; uint64_t now = rn_now();
    if ((uint32_t)peek(0x144c6c514, 4) != 2) { t0 = 0; return; }
    if (t0 && now - t0 < 10000000000ull) return;
    static mach_port_t host; if (!host) host = mach_host_self();
    vm_statistics64_data_t v; mach_msg_type_number_t n = HOST_VM_INFO64_COUNT; memset(&v, 0, sizeof v);
    bool ok = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&v, &n) == KERN_SUCCESS;
    char cores[200]; rn_cores_line(0, cores, sizeof cores); uint64_t f = ind_frames;
    if (t0) {
        double s = (now - t0) / 1e9; uint64_t k = f - f0;
        RN_LOG("play: %.1f ms a frame, heat %d of 3, low power mode %s, cores %s; %d threads on the frame's deadline\n", k ? s * 1e3 / k : 0.0, (int)NSProcessInfo.processInfo.thermalState, NSProcessInfo.processInfo.lowPowerModeEnabled ? "on" : "off", cores, frame_deadline_threads());
        RN_LOG("play: the CPU took %.2f W, %.2f of it on the fast cores\n", (j - j0) / s, (p - p0) / s);
        char un[900]; extern void unpack_line(char *, size_t, double); unpack_line(un, sizeof un, s); RN_LOG("play: unpacked a second: %s\n", un);
        #define A_SECOND(x) ((double)(v.x - v0.x) * vm_kernel_page_size / 1048576.0 / s)
        if (ok) RN_LOG("play: MB a second on the whole phone: %.1f compressed, %.1f uncompressed, %.1f to disk, %.1f back, %.1f zeroed; %llu MB free\n", A_SECOND(compressions), A_SECOND(decompressions),
                       A_SECOND(swapouts), A_SECOND(swapins), A_SECOND(zero_fill_count), (unsigned long long)v.free_count * vm_kernel_page_size >> 20);
        #undef A_SECOND
    }
    t0 = now; f0 = f; v0 = v; j0 = j; p0 = p;
}
static void *watch_memory(void *arg) {
    pthread_setname_np("memory log");
    uint64_t t0 = rn_now(), last = 0; int64_t said = -1;
    for (;;) {
        task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS) {
            int64_t mb = (int64_t)(vi.phys_footprint >> 20); uint64_t now = rn_now();
            uint64_t left = os_proc_available_memory() >> 20, since = now - last;
            bool in_level = (uint32_t)peek(0x144c6c514, 4) == 2, busy = !in_level && now - t0 < 60000000000ull;   // starting up: everything, as it changes
            if (said < 0 || (llabs(mb - said) >= (left < 1536 ? 64 : 256) && (busy || since > 5000000000ull)) || since > 30000000000ull || (left < 100 && since > 2000000000ull)) {
                RN_LOG("memory: %.1f s: %lld MB used, %llu MB left before iOS's limit\n", (now - t0) / 1e9, mb,
                       (unsigned long long)os_proc_available_memory() >> 20);
                if (busy) {
                    extern void rn_mem_report(void); rn_mem_report();   // (by kind; what is left of the total is the game's own)
                    memory_map();
                }
                { extern double rn_alloc_ms(void); extern int64_t rn_alloc_waiting(void); extern void rn_alloc_stats(int64_t *, int64_t *, double *); int64_t allocs, made; double held; rn_alloc_stats(&allocs, &made, &held);
                { extern _Atomic uint64_t ind_sem_sleeps, ind_sem_wakes; static uint64_t s0, w0; static double t0; double t = CFAbsoluteTimeGetCurrent(); uint64_t a = ind_sem_sleeps, b = ind_sem_wakes;
                  if (t0 && t > t0) RN_LOG("job semaphores: %.0f sleeps and %.0f wakes a second\n", (a - s0) / (t - t0), (b - w0) / (t - t0));
                  s0 = a; w0 = b; t0 = t; }
                  RN_LOG("command allocators: %lld (%lld made so far), the free ones hold %.0f MB; %lld released but not gone; %.0f ms went into making and releasing them so far\n", allocs, made, held, (long long)rn_alloc_waiting(), rn_alloc_ms());
                  extern void rn_alloc_more(double *, double *, uint64_t *); double most, each; uint64_t low; rn_alloc_more(&most, &each, &low);
                  RN_LOG("command allocators: the free ones held %.0f MB at most, %.2f MB a command buffer, %llu let go\n", most, each, (unsigned long long)low); }
                { static int n; if (++n == 4 || n % 40 == 0) { extern void ind_pools_log(const char *); ind_pools_log("now"); } }
                said = mb; last = now;
            }
        }
        watch_faults();
        @autoreleasepool { play_report(); }
        startup_log();
        usleep((uint32_t)peek(0x144c6fcdc, 4) == 7 && rn_now() - t0 > 60000000000ull ? 1000000 : 250000);
    }
    return NULL;
}
static void watch_exits(void) {
    struct sigaction a = {0};
    a.sa_sigaction = on_trap; a.sa_flags = SA_SIGINFO | SA_RESETHAND | SA_ONSTACK;
    sigaction(SIGTRAP, &a, NULL); sigaction(SIGSYS, &a, NULL);
    atexit(on_exit_log);
}
static void watch_start(void) {
    RN_LOG("start-up: the app's own hold on the game's addresses is at 0x%llx: %s\n", (unsigned long long)hold_at, hold_ok ? "it covers them" : "no use, given up");
    pthread_t t; if (!pthread_create(&t, NULL, watch_memory, NULL)) pthread_detach(t);
}

// Before main(): the renderer reads the variable when it makes its first shader
__attribute__((constructor)) static void ios_start(void) {
    @autoreleasepool {
        watch_exits();
        const char *home = getenv("HOME");
        if (home) {
            show_logs(home);
            bool have = [[NSBundle mainBundle] pathForResource:@"doom" ofType:@"metallib"] != nil;
            if (!have && !getenv("RT_RN_SHADER_CAPTURE")) {
                char dir[1100];
                snprintf(dir, sizeof dir, "%s/Documents/spirv", home);
                setenv("RT_RN_SHADER_CAPTURE", dir, 1);
            }
        }
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        // (the memory lines from here, not before main(): the log file is open once the game's thread runs, a moment after this)
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            static dispatch_once_t once; dispatch_once(&once, ^{ dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{ watch_start(); }); });
            RN_LOG("app: active\n"); app_back();
            UIApplication.sharedApplication.idleTimerDisabled = YES;   // (a controller doesn't count as use: the phone would lock)
        }];
        [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) { RN_LOG("app: not active\n"); app_away(); }];
        [nc addObserverForName:UIApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification *n) { RN_LOG("app: iOS or the user is closing it\n"); }];
        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            RN_LOG("app: memory warning from iOS, %llu MB left\n", (unsigned long long)os_proc_available_memory() >> 20); }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
                    usingBlock:^(NSNotification *n) { app_gone(); }];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil
                    usingBlock:^(NSNotification *n) { app_back(); }];
        [nc addObserverForName:UISceneDidActivateNotification object:nil queue:nil usingBlock:^(NSNotification *n) { app_back(); }];
        // (a controller that connects can make the app inactive with no "active" after it: DOOM's port froze there)
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
            if (!front && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) { RN_LOG("app: in front, but nothing said so\n"); app_back(); } }];
        rn_swap_clean();
    }
}
#endif
