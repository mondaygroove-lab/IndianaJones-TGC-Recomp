// Metal 4 (see rn_mtl.h)
#include <stdatomic.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <mach/mach.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_pipeline.h"
#include "rn_mtl.h"

static id<MTL4CommandQueue> q4, q4p;   // q4p: the present copies' own queue (rn_swap.m)
__thread int rn_commit_tag;   // 1: the command buffer being committed is the present copy (rn_gap_add)
static id<MTLDevice> dev(void) { return RN_OBJ(id<MTLDevice>, rn_gpu.mtl); }

void rn_mtl_init(void) {
    static bool done; if (done) return; done = true;
    id<MTLDevice> d = dev();
    q4 = [d newMTL4CommandQueue]; q4p = [d newMTL4CommandQueue];
    if (!q4 || !q4p) { RN_LOG("Metal 4: no command queue\n"); abort(); }
}
void *rn_mtl_queue4(void) { return (__bridge void *)q4; }
void *rn_mtl_queue4_present(void) { return (__bridge void *)q4p; }
void rn_mtl_residency(void *set) {
    if (q4 && set) [q4 addResidencySet:RN_OBJ(id<MTLResidencySet>, set)];
    if (q4p && set) [q4p addResidencySet:RN_OBJ(id<MTLResidencySet>, set)];
}

// ---------------- command buffers ----------------
typedef void (^Done)(double, double, NSError *);
// An allocator and the command buffers that record into it one after another: the next begins once the one before it was
// ended (rn_cb_end), and all is reset when the last of them has run on the GPU. (Each had an allocator of its own, over a
// megabyte however little went into it: 130 at once, more than could be kept from one frame to the next, so 10 to 20 were
// made again every frame at 0.5 ms each. Logs 36 to 38.) A command buffer always goes with the same allocator and goes
// before it: one reused with another after its last was released crashed in Metal (its storage was gone:
// IOGPUMetalCommandBufferStorageAllocSidebandBuffer, on the phone).
#define ARENA_CBS 16
@interface RnArena : NSObject { @public id<MTL4CommandAllocator> alloc; id<MTL4CommandBuffer> cb[ARENA_CBS];
    int begun, out; uint64_t size, given; }   // begun since the reset, out: of them not finished; size: the allocator's when it was given back, at the time given
@end
@implementation RnArena
@end
@interface RnCB4 : NSObject {
@public
    id<MTL4CommandBuffer> cb;
    id<MTL4CommandAllocator> alloc;
    RnArena *arena;                 // the allocator above and the command buffers that share it
    bool over;                      // nothing more is recorded into it: Metal's command buffer was ended
    NSMutableArray<Done> *done;
    uint64_t serial;
    double created; char kinds[16]; int nkinds;   // RT_RN_TIMELINE (rn_debug.m)
    bool used;                      // something was encoded into it
    _Atomic bool ended;             // its completion was handled (the present queue's: present_sweep)
    bool finished; NSMutableArray *after;   // (cb_commit: empty command buffers that complete when this one does)
}
@end
@implementation RnCB4
@end

// Goes with an allocator, to count the ones that are really gone (something in Metal may keep one past its release)
static _Atomic int64_t alloc_gone;
@interface RnAllocEnd : NSObject
@end
@implementation RnAllocEnd
- (void)dealloc { alloc_gone++; }
@end
static pthread_mutex_t pool_mu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<RnArena *> *free_alloc;
static NSMutableArray<RnArena *> *part_alloc;   // begun, not full, and none recording into them now
// A level load has hundreds of command buffers alive at once (602 in one run, against some 200 in play), and an
// allocator keeps its memory when it is reset: the ones that play doesn't need would hold it for good. The pool hands
// out the last one returned first, so the ones at its start are the unused ones, and the fewest that were free at any
// moment of the last second is how many of them there are: those are released.
static NSUInteger alloc_least;      // the fewest free allocators since alloc_trimmed (under pool_mu)
static uint64_t alloc_trimmed;      // when the unused ones were last released
static _Atomic int64_t alloc_made, alloc_freed;
static RnArena *pool_take(void) {
    pthread_mutex_lock(&pool_mu);
    RnArena *o = part_alloc.lastObject;
    if (o) [part_alloc removeLastObject];
    else if ((o = free_alloc.lastObject)) [free_alloc removeLastObject];
    if (o) { o->begun++; o->out++; }
    alloc_least = MIN(alloc_least, free_alloc.count);
    pthread_mutex_unlock(&pool_mu);
    return o;
}
// An allocator keeps its memory when it is reset, so each grows to the most it was ever asked for: with no limit the 20 to 25
// in play came to 700 MB and iOS closed the app (54, log 40). What is let go is made again, at some 0.2 ms of CPU time a MB
// (5 ms a frame when the limit emptied them down to 64 MB: logs 36 to 39). So: ALLOC_KEEP stays, over it only the excess goes,
// the largest first, and less stays when iOS would have under ALLOC_SPARE left, down to ALLOC_LEAST. They are released right
// here, on the thread that gives one back: a background queue fell behind in a level's first frames.
#include <TargetConditionals.h>
#define ALLOC_KEEP (160ull << 20)
#define ALLOC_LEAST (64ull << 20)
#define ALLOC_SPARE (200ull << 20)
static _Atomic uint64_t alloc_most, alloc_cbs, alloc_bytes, alloc_low;   // for the log: the most the free ones held, what a command buffer takes, how often some went
static _Atomic uint64_t alloc_ns;   // spent making and releasing them
static void arena_free(RnArena *a) { for (int i = 0; i < ARENA_CBS; i++) a->cb[i] = nil; a->alloc = nil; }
// An allocator is let go a tenth of a second after it came back, not at once: this runs in Metal's report that a command
// buffer is done, and Metal can still be putting that one's memory away (61, log prev-16: "Assertion failed: (_allocatedSize
// == 0)" in IOGPUMetalDeviceShmemPool's dealloc, from here)
static struct { RnArena *__strong a; uint64_t at; } grave[512]; static uint32_t grave_at, grave_n;   // a ring, oldest first
static pthread_mutex_t grave_mu = PTHREAD_MUTEX_INITIALIZER;
static void arena_later(NSArray<RnArena *> *old) {
    for (NSUInteger next = 0;;) {
        RnArena *go = nil; uint64_t now = rn_now();
        pthread_mutex_lock(&grave_mu);
        for (; next < old.count && grave_n < 512; next++, grave_n++) { uint32_t i = (grave_at + grave_n) % 512; grave[i].a = old[next]; grave[i].at = now; }
        if (grave_n && (now - grave[grave_at].at > 100000000ull || next < old.count)) { go = grave[grave_at].a; grave[grave_at].a = nil; grave_at = (grave_at + 1) % 512; grave_n--; }
        pthread_mutex_unlock(&grave_mu);
        if (!go) return;
        arena_free(go);
    }
}
static void pool_give(RnArena *o) {
    NSMutableArray<RnArena *> *old = nil;
    o->size = o->alloc.allocatedSize; o->given = rn_now();
    pthread_mutex_lock(&pool_mu);
    if (!free_alloc) free_alloc = [NSMutableArray new];
    [free_alloc addObject:o];
#if TARGET_OS_IPHONE
    uint64_t held = 0;
    for (RnArena *f in free_alloc) held += f->size;
    extern size_t os_proc_available_memory(void);
    if (held > alloc_most) alloc_most = held;
    uint64_t keep = ALLOC_KEEP, left = held > ALLOC_LEAST ? held + os_proc_available_memory() : 0;   // (what there would be without them)
    if (left && left < keep + ALLOC_SPARE) keep = left > ALLOC_LEAST + ALLOC_SPARE ? left - ALLOC_SPARE : ALLOC_LEAST;
    while (held > keep && free_alloc.count > 1) {
        NSUInteger big = 0;
        for (NSUInteger k = 1; k < free_alloc.count; k++) if (free_alloc[k]->size > free_alloc[big]->size) big = k;
        RnArena *f = free_alloc[big];
        held -= f->size; [free_alloc removeObjectAtIndex:big]; alloc_low++;
        if (!old) old = [NSMutableArray new];
        [old addObject:f];
    }
    alloc_least = MIN(alloc_least, free_alloc.count);
#endif
    pthread_mutex_unlock(&pool_mu);
    alloc_freed += old.count;
    uint64_t t0 = rn_now(); arena_later(old); alloc_ns += rn_now() - t0;   // (the ones from before whose time has come, too)
}
// releases the allocators nothing needed for a second, away from the caller: one takes some 0.1 ms
static void alloc_trim(void) {
    uint64_t now = rn_now();
    NSArray *unused = nil;
    pthread_mutex_lock(&pool_mu);
    if (now - alloc_trimmed > 1000000000ull) {
        NSRange r = NSMakeRange(0, alloc_trimmed ? MIN(alloc_least, free_alloc.count) : 0);
        if (r.length) {
            unused = [free_alloc subarrayWithRange:r];
            [free_alloc removeObjectsInRange:r];
        }
        alloc_least = free_alloc.count;
        alloc_trimmed = now;
    }
    pthread_mutex_unlock(&pool_mu);
    if (!unused) return;
    alloc_freed += unused.count;
#if TARGET_OS_IPHONE
    arena_later(unused);
#else
    __block NSArray *last = unused;
    unused = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ last = nil; });
#endif
}
// for the log: how many allocators there are, how many were made, and what the free ones hold
void rn_alloc_stats(int64_t *now, int64_t *made, double *free_mb) {
    uint64_t held = 0;
    pthread_mutex_lock(&pool_mu);
    for (RnArena *a in free_alloc) held += a->alloc.allocatedSize;
    pthread_mutex_unlock(&pool_mu);
    *made = alloc_made;
    *now = alloc_made - alloc_freed;
    *free_mb = held / 1048576.0;
}
double rn_alloc_ms(void) { return alloc_ns / 1e6; }
void rn_alloc_more(double *most, double *each, uint64_t *low) { uint64_t n = alloc_cbs; *most = alloc_most / 1048576.0; *each = n ? alloc_bytes / 1048576.0 / n : 0; *low = alloc_low; }
int64_t rn_alloc_waiting(void) { return alloc_freed - alloc_gone; }   // released here, not gone yet

// The command buffers that exist (recording, or committed and not finished), by creation order: a deferred release
// waits for every one that existed when it was asked for (they don't retain what they use, and the engine records
// some long before it submits them: a level load, a stalled frame).
static pthread_mutex_t live_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t *live, live_next = 1; static uint32_t nlive, live_cap;   // (grows: one left out would let what it uses be freed under it)
static uint64_t live_add(void) {
    pthread_mutex_lock(&live_mu);
    uint64_t s = live_next++;
    if (nlive == live_cap) { live_cap = live_cap ? live_cap * 2 : 1024; live = realloc(live, live_cap * sizeof *live); }
    live[nlive++] = s;
    pthread_mutex_unlock(&live_mu);
    return s;
}
static void live_remove(uint64_t s) {
    pthread_mutex_lock(&live_mu);
    for (uint32_t i = 0; i < nlive; i++) if (live[i] == s) { live[i] = live[--nlive]; break; }
    pthread_mutex_unlock(&live_mu);
}
static uint64_t live_oldest(uint64_t *next) {
    pthread_mutex_lock(&live_mu);
    uint64_t m = live_next; for (uint32_t i = 0; i < nlive; i++) if (live[i] < m) m = live[i];
    if (next) *next = live_next;
    pthread_mutex_unlock(&live_mu);
    return m;
}
static void *cb_new(void);
// (The game's threads have no autorelease pool: what Metal autoreleases in here, an encoder that keeps its command buffer
// among it, would stay until the thread ends.)
void *rn_cb_new(void) { @autoreleasepool { return cb_new(); } }
// The allocator and Metal's command buffer are taken at the first thing encoded: a fifth of the engine's command buffers
// record nothing and never need them.
static void cb_begin(RnCB4 *w) {
    if (w->over) { static _Atomic int said; if (said++ < 8) RN_LOG("command buffer %llu: used after its end (work '%s')\n", (unsigned long long)w->serial, w->kinds); }
    if (w->cb) return;
    RnArena *a = pool_take();
    if (!a) {
        uint64_t t0 = rn_now();
        a = [RnArena new]; a->begun = a->out = 1;
        a->alloc = [dev() newCommandAllocator];
        alloc_made++;
        static char end; objc_setAssociatedObject(a->alloc, &end, [RnAllocEnd new], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        alloc_ns += rn_now() - t0;
    }
    int k = a->begun - 1;   // (this one's alone: no other begins until it ends)
    if (!a->cb[k]) a->cb[k] = [dev() newCommandBuffer];
    w->arena = a; w->alloc = a->alloc; w->cb = a->cb[k];
    [w->cb beginCommandBufferWithAllocator:w->alloc];
}
// nothing more is recorded into it: the next command buffer may have its allocator
static void cb_end(RnCB4 *w) {
    if (!w->cb || w->over) return;
    [w->cb endCommandBuffer]; w->over = true;
    pthread_mutex_lock(&pool_mu);
    if (!part_alloc) part_alloc = [NSMutableArray new];
    if (w->arena->begun < ARENA_CBS) [part_alloc addObject:w->arena];
    pthread_mutex_unlock(&pool_mu);
}
void rn_cb_end(void *cb) { if (cb) @autoreleasepool { cb_end((__bridge RnCB4 *)cb); } }
static void *cb_new(void) {
    RnCB4 *w = [RnCB4 new];
    w->done = [NSMutableArray new];
    w->serial = live_add();
    { extern double CACurrentMediaTime(void); w->created = CACurrentMediaTime(); }
    return RN_RETAIN(w);
}
// a mark in the command buffer's timeline entry (rn_debug.m): what kind of work went into it
void rn_cb_note(void *cb, char c) { if (!cb) return; RnCB4 *w = (__bridge RnCB4 *)cb; if (w->nkinds < 15) w->kinds[w->nkinds++] = c; }
void *rn_cb_mtl4(void *cb) { if (!cb) return NULL; RnCB4 *w = (__bridge RnCB4 *)cb; @autoreleasepool { cb_begin(w); } w->used = true; return (__bridge void *)w->cb; }
void rn_cb_done(void *cb, void (^h)(double, double, NSError *)) {
    if (!cb) return;
    [((__bridge RnCB4 *)cb)->done addObject:h];
}
static void recycle(RnCB4 *w) { @autoreleasepool {
    live_remove(w->serial);
    RnArena *a = w->arena;
    if (!a) return;   // (nothing was encoded)
    cb_end(w);
    w->alloc = nil; w->cb = nil; w->arena = nil;
    pthread_mutex_lock(&pool_mu);
    bool last = --a->out == 0;
    if (last) [part_alloc removeObjectIdenticalTo:a];
    pthread_mutex_unlock(&pool_mu);
    if (!last) return;
    alloc_cbs += a->begun; alloc_bytes += a->alloc.allocatedSize;
    [a->alloc reset]; a->begun = 0;
    pool_give(a);
    a = nil;
    alloc_trim();
} }
void (*rn_cb_hook)(void *cb, bool committed);   // rn_rt.m: a command buffer is committed (in queue order) or dropped
// Encode-only run (RT_RN_ENCODE_ONLY=1): everything is recorded into real command buffers, and none of
// them is ever committed, so nothing the game records can run on (or hang) the GPU. Run under Metal's validation
// layer (MTL_DEBUG_LAYER=1) it checks every call the real renderer makes. Each buffer's completion handlers are
// called as if it had run without error.
bool rn_encode_only(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("RT_RN_ENCODE_ONLY"); v = e && e[0] && strcmp(e, "0");
        if (v) RN_LOG("encode-only run: command buffers are recorded and dropped, none reaches the GPU\n");
    }
    return v;
}
// what this thread last asked Metal for, for the crash log (rn_ios.m): a fault inside Metal has no names of ours
__thread const char *rn_step; __thread void *rn_step_obj;
// The present queue's command buffers, until they complete. After a GPU error (another program's is enough: ours are
// "discarded, innocent victim") Metal goes on running that queue and no longer calls its feedback handlers: each frame
// then lost its command allocator, and, counted as running for good, held back every deferred release. So the queue also
// signals an event after each one, and one whose event came without its feedback is
// completed here, a few frames later. (debugging) RT_RN_LOSE_FEEDBACK=N: the feedback after the Nth is ignored
typedef struct { void *w; uint64_t at; } PresentWait;
static PresentWait pwait[256]; static uint32_t npwait; static uint64_t pwait_at; static id<MTLSharedEvent> pwait_done;
static pthread_mutex_t pwait_mu = PTHREAD_MUTEX_INITIALIZER;
static void present_sweep(RnCB4 *w) {   // w was committed on the present queue
    enum { LATE = 8 };
    RnCB4 *late[256]; uint32_t n = 0;
    pthread_mutex_lock(&pwait_mu);
    if (!pwait_done) pwait_done = [dev() newSharedEvent];
    [q4p signalEvent:pwait_done value:++pwait_at];
    uint64_t ran = pwait_done.signaledValue; uint32_t k = 0;
    for (uint32_t i = 0; i < npwait; i++) {
        RnCB4 *p = (__bridge RnCB4 *)pwait[i].w;
        if (p->ended) { CFRelease(pwait[i].w); continue; }
        if (pwait[i].at + LATE <= ran) { late[n++] = (__bridge_transfer RnCB4 *)pwait[i].w; continue; }
        pwait[k++] = pwait[i];
    }
    npwait = k;
    if (npwait < 256) pwait[npwait++] = (PresentWait){RN_RETAIN(w), pwait_at};
    pthread_mutex_unlock(&pwait_mu);
    for (uint32_t i = 0; i < n; i++) {
        if (atomic_exchange(&late[i]->ended, true)) continue;
        static _Atomic int said; if (!said++) RN_LOG("present queue: Metal no longer reports its command buffers' completion (a GPU error); going by its event\n");
        for (Done h in late[i]->done) h(0, 0, nil);
        recycle(late[i]);
    }
}
static void cb_commit(void *cb, bool present);
void rn_cb_commit(void *cb) { @autoreleasepool { cb_commit(cb, false); } }
void rn_cb_commit_present(void *cb) { @autoreleasepool { cb_commit(cb, true); } }   // on the present queue
static void cb_commit(void *cb, bool present) {
    if (!cb) return;
    rn_count_add(0);
    if (rn_encode_only()) {
        if (rn_cb_hook) rn_cb_hook(cb, false);
        RnCB4 *w = (__bridge_transfer RnCB4 *)cb;
        cb_end(w);
        NSArray<Done> *hs = w->done;
        static _Atomic uint64_t dropped; if (++dropped % 5000 == 0) RN_LOG("encode-only: %llu command buffers recorded and dropped\n", dropped);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{   // (as Metal calls them: off this thread)
            for (Done h in hs) h(0, 0, nil);
            recycle(w);
        });
        return;
    }
    RN_IOS_GATE;   // (rn_ios.m: no GPU work from the background)
    rn_step_obj = cb; rn_step = "commit hook";
    if (rn_cb_hook) rn_cb_hook(cb, true);
    rn_step = "residency";
    rn_resident_commit();   // what it uses that was made while it recorded
    RnCB4 *w = (__bridge_transfer RnCB4 *)cb;
    NSArray<Done> *hs = w->done;
    // Nothing was encoded into it (over a third of the engine's command buffers: a context that recorded nothing,
    // the part of one before a render pass that got its own): it is not sent to the GPU. Its handlers (the engine's
    // timestamps among them) still run in commit order: when the command buffer committed before it completes.
    static pthread_mutex_t last_mu = PTHREAD_MUTEX_INITIALIZER; static RnCB4 *last;
    static int send_empty = -1; if (send_empty < 0) send_empty = getenv("RT_RN_COMMIT_EMPTY") != NULL;
    if (!w->used && !present && !send_empty) {
        void (^finish)(void) = ^{ for (Done h in hs) h(0, 0, nil); recycle(w); };
        pthread_mutex_lock(&last_mu);
        bool wait = last && !last->finished;
        if (wait) [last->after addObject:finish];
        pthread_mutex_unlock(&last_mu);
        if (!wait) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), finish);
        rn_count_site(9);
        return;
    }
    if (!w->cb) cb_begin(w);
    rn_step = "end";
    cb_end(w);
    if (!present) { w->after = [NSMutableArray new]; pthread_mutex_lock(&last_mu); last = w; pthread_mutex_unlock(&last_mu); }
    MTL4CommitOptions *o = [MTL4CommitOptions new];
    extern double CACurrentMediaTime(void); double committed = CACurrentMediaTime(); int tag = rn_commit_tag;
    uint64_t serial = w->serial; double created = w->created; NSString *kinds = @(w->kinds);
    [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        if (present) {
            static int lose = -1; if (lose < 0) lose = getenv("RT_RN_LOSE_FEEDBACK") ? atoi(getenv("RT_RN_LOSE_FEEDBACK")) : 0;
            static _Atomic int seen; if (lose && ++seen > lose) return;
            if (atomic_exchange(&w->ended, true)) return;
        }
        if (!present) rn_gap_add(committed, fb.GPUStartTime, fb.GPUEndTime, tag);
        rn_timeline_add(serial, created, committed, fb.GPUStartTime, fb.GPUEndTime, kinds, present ? 2 : tag);
        rn_trace_cb(serial, created, committed, fb.GPUStartTime, fb.GPUEndTime, kinds.UTF8String, present ? 2 : tag);
        {   // an error, or over a second from here to the end: which command buffer, on which queue, waiting or running
            static _Atomic int said; double end = CACurrentMediaTime();
            if ((fb.error || end - committed > 1.0) && said++ < 60)
                RN_LOG("GPU: command buffer %llu (%s queue, tag %d, work '%s') %s: sent at %.3f, started %.0f ms later, ran %.0f ms, reported %.0f ms after that%s%s\n", (unsigned long long)serial,
                       present ? "present" : "main", tag, kinds.UTF8String, fb.error ? "FAILED" : "late", committed, (fb.GPUStartTime - committed) * 1e3, (fb.GPUEndTime - fb.GPUStartTime) * 1e3,
                       (end - fb.GPUEndTime) * 1e3, fb.error ? ": " : "", fb.error ? fb.error.description.UTF8String : "");
        }
        for (Done h in hs) h(fb.GPUStartTime, fb.GPUEndTime, fb.error);
        if (!present) {   // the GPU-busy clock over every command buffer: the part of [start, end] not covered yet
            extern _Atomic uint64_t rn_gpu_all_ns;
            static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static double covered;
            double s0 = fb.GPUStartTime, e0 = fb.GPUEndTime;
            pthread_mutex_lock(&mu);
            double from = s0 > covered ? s0 : covered;
            if (e0 > from) rn_gpu_all_ns += (uint64_t)((e0 - from) * 1e9);
            if (e0 > covered) covered = e0;
            pthread_mutex_unlock(&mu);
            pthread_mutex_lock(&last_mu);
            w->finished = true; NSArray *after = w->after; w->after = nil;
            if (last == w) last = nil;
            pthread_mutex_unlock(&last_mu);
            for (void (^f)(void) in after) f();
        }
        recycle(w);
    }];
    id<MTL4CommandBuffer> one = w->cb;
    {   // time the calling thread spends inside the commit call, by the command buffer's tag (rn_debug.m logs it)
        extern _Atomic uint64_t rn_call_ns[8], rn_call_max[8], rn_call_n[8];
        uint64_t t0 = rn_now();
        rn_step = "commit";
        [present ? q4p : q4 commit:&one count:1 options:o];
        rn_step = NULL;
        uint64_t dt = rn_now() - t0; int k = tag & 7;
        rn_call_ns[k] += dt; rn_call_n[k]++;
        uint64_t mx = rn_call_max[k]; while (dt > mx && !atomic_compare_exchange_weak(&rn_call_max[k], &mx, dt)) {}
    }
    if (present) { static int off = -1; if (off < 0) off = getenv("RT_RN_NO_SWEEP") != NULL; if (!off) present_sweep(w); }
}
void rn_cb_drop(void *cb) { @autoreleasepool {
    if (!cb) return;
    if (rn_cb_hook) rn_cb_hook(cb, false);
    RnCB4 *w = (__bridge_transfer RnCB4 *)cb;
    recycle(w);
} }
void rn_queue_signal(void *event, uint64_t value) {
    if (!event) { static _Atomic int said; if (said++ < 8) RN_LOG("queue: signal of %llu with no event: left out\n", (unsigned long long)value); return; }
    rn_step = "signal"; rn_step_obj = event;
    [q4 signalEvent:RN_OBJ(id<MTLSharedEvent>, event) value:value];
    rn_step = NULL;
}

// ---------------- encoders and bindings ----------------
static id<MTL4ArgumentTable> new_table(void) {
    static MTL4ArgumentTableDescriptor *d; static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [MTL4ArgumentTableDescriptor new];
        d.maxBufferBindCount = 31; d.maxTextureBindCount = 8; d.maxSamplerStateBindCount = 2;
    });
    NSError *err = nil;
    id<MTL4ArgumentTable> t = [dev() newArgumentTableWithDescriptor:d error:&err];
    if (!t) RN_LOG("Metal 4: argument table: %s\n", err.localizedDescription.UTF8String);
    return t;
}
#define M4_WORK (MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure)
void **rn_spare_tables(void) { static __thread void *at[3]; return at; }
static void *table(void **at, int stage) {   // unretained: the caller bridges it
    if (!at[stage]) at[stage] = RN_RETAIN(new_table());
    return at[stage];
}
#define TABLE(at, stage) ((__bridge id<MTL4ArgumentTable>)table((at) ? (at) : rn_spare_tables(), (stage)))

static void *cb_encoder(void *cb, int kind, MTLRenderPassDescriptor *rp, void **at);
void *rn_cb_encoder(void *cb, int kind, MTLRenderPassDescriptor *rp, void **at) { @autoreleasepool { return cb_encoder(cb, kind, rp, at); } }
static void *cb_encoder(void *cb, int kind, MTLRenderPassDescriptor *rp, void **at) {
    rn_count_add(2 + kind);
    cb_begin((__bridge RnCB4 *)cb);
    id<MTL4CommandBuffer> b = ((__bridge RnCB4 *)cb)->cb;
    { RnCB4 *w = (__bridge RnCB4 *)cb; w->used = true; if (w->nkinds < 15) w->kinds[w->nkinds++] = "?RCBA"[kind < 0 || kind > 4 ? 0 : kind]; }
    if (!at) at = rn_spare_tables();
    if (kind == RN_ENC_RENDER) {
        MTL4RenderPassDescriptor *d = [MTL4RenderPassDescriptor new];
        for (int i = 0; i < 8; i++) if (rp.colorAttachments[i].texture) d.colorAttachments[i] = rp.colorAttachments[i];
        if (rp.depthAttachment.texture) d.depthAttachment = rp.depthAttachment;
        if (rp.stencilAttachment.texture) d.stencilAttachment = rp.stencilAttachment;
        d.renderTargetWidth = rp.renderTargetWidth; d.renderTargetHeight = rp.renderTargetHeight;
        d.defaultRasterSampleCount = rp.defaultRasterSampleCount;
        id<MTL4RenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:d];
        if (!e) return NULL;
        [e setArgumentTable:TABLE(at, RN_VERT) atStages:MTLRenderStageVertex];
        [e setArgumentTable:TABLE(at, RN_FRAG) atStages:MTLRenderStageFragment];
        if (rn_nsparse) [e barrierAfterQueueStages:MTLStageResourceState beforeStages:MTLStageVertex | MTLStageObject | MTLStageMesh | MTLStageFragment
                                 visibilityOptions:MTL4VisibilityOptionNone];
        rn_trace_begin(cb, ((__bridge RnCB4 *)cb)->serial, (__bridge void *)e, kind, (__bridge void *)rp);
        return RN_RETAIN(e);
    }
    id<MTL4ComputeCommandEncoder> e = [b computeCommandEncoder];
    if (!e) return NULL;
    [e setArgumentTable:TABLE(at, RN_COMP)];
    // sparse buffer pages the engine bound before this was committed (vkQueueBindSparse) are mapped before it runs
    if (rn_nsparse) [e barrierAfterQueueStages:MTLStageResourceState beforeStages:M4_WORK visibilityOptions:MTL4VisibilityOptionNone];
    rn_trace_begin(cb, ((__bridge RnCB4 *)cb)->serial, (__bridge void *)e, kind, NULL);
    return RN_RETAIN(e);
}

void rn_bind_buffer(void *enc, void **at, int stage, __unsafe_unretained id<MTLBuffer> b, uint64_t offset, uint32_t index) {
    [TABLE(at, stage) setAddress:b.gpuAddress + offset atIndex:index];
}
void rn_bind_address(void *enc, void **at, int stage, uint64_t address, uint32_t index) {
    [TABLE(at, stage) setAddress:address atIndex:index];
}
uint64_t rn_ring_gpu(uint32_t size, uint8_t **cpu);   // rn_draw.m
void rn_bind_bytes(void *enc, void **at, int stage, const void *bytes, uint32_t length, uint32_t index) {
    uint8_t *cpu; uint64_t a = rn_ring_gpu(length, &cpu);
    memcpy(cpu, bytes, length);
    [TABLE(at, stage) setAddress:a atIndex:index];
}
void rn_bind_texture(void *enc, void **at, int stage, __unsafe_unretained id<MTLTexture> t, uint32_t index) {
    [TABLE(at, stage) setTexture:t.gpuResourceID atIndex:index];
}

static bool no_queue_barrier(void) { static int v = -1; if (v < 0) v = getenv("RT_RN_NO_QUEUE_BARRIER") != NULL; return v; }
void rn_enc_barrier(void *enc, int kind) {
    if (!enc) return;
    rn_count_add(1);
    rn_trace_barrier(enc);
    if (kind != RN_ENC_RENDER)
        [RN_OBJ(id<MTL4ComputeCommandEncoder>, enc) barrierAfterEncoderStages:M4_WORK beforeEncoderStages:M4_WORK visibilityOptions:MTL4VisibilityOptionDevice];
}

// Everything committed to the queue before this (compute or blit) encoder has finished, and is visible,
// before the encoder's work starts. Acceleration structure builds and ray traces read what earlier passes wrote
// (skinned vertices, instance buffers, the structures themselves) by GPU address: nothing else orders them.
void rn_enc_after_queue(void *enc) {
    if (!enc || no_queue_barrier()) return;
    [RN_OBJ(id<MTL4ComputeCommandEncoder>, enc) barrierAfterQueueStages:M4_WORK | MTLStageVertex | MTLStageFragment
                                                          beforeStages:M4_WORK visibilityOptions:MTL4VisibilityOptionDevice];
}
// the same for a render pass: its draws (their indirect records, vertex and fragment reads) start after everything
// committed before. The order fence only orders encoders inside one command buffer, so a pass that opens a command
// buffer could otherwise read what the previous one's compute is still writing (strandsrastercomposite after the
// strands passes, which end the command buffer before it)
void rn_render_after_queue(void *enc) {
    if (!enc || no_queue_barrier()) return;
    [RN_OBJ(id<MTL4RenderCommandEncoder>, enc) barrierAfterQueueStages:M4_WORK | MTLStageVertex | MTLStageFragment
                                                         beforeStages:MTLStageVertex | MTLStageObject | MTLStageMesh | MTLStageFragment
                                                    visibilityOptions:MTL4VisibilityOptionDevice];
}

// Beside acceleration structure builds (rn_debug.m): after everything committed before except the builds.
void rn_after_queue_beside(void *enc, int kind) {
    if (!enc) return;
    MTLStages after = MTLStageDispatch | MTLStageBlit | MTLStageVertex | MTLStageFragment;
    if (kind == RN_ENC_RENDER)
        [RN_OBJ(id<MTL4RenderCommandEncoder>, enc) barrierAfterQueueStages:after
                                                             beforeStages:MTLStageVertex | MTLStageObject | MTLStageMesh | MTLStageFragment
                                                        visibilityOptions:MTL4VisibilityOptionDevice];
    else
        [RN_OBJ(id<MTL4ComputeCommandEncoder>, enc) barrierAfterQueueStages:after beforeStages:M4_WORK visibilityOptions:MTL4VisibilityOptionDevice];
}
// What the encoder records from here on waits for the builds too. It is put in the middle of an encoder, before the
// first draw or dispatch that uses a structure. vertex: a vertex shader uses it (none of the game's does)
void rn_after_structures(void *enc, int kind, bool vertex) {
    if (!enc) return;
    if (kind == RN_ENC_RENDER) {
        MTLStages before = MTLStageFragment;
        if (vertex) before |= MTLStageVertex | MTLStageObject | MTLStageMesh;
        [RN_OBJ(id<MTL4RenderCommandEncoder>, enc) barrierAfterQueueStages:MTLStageAccelerationStructure beforeStages:before
                                                        visibilityOptions:MTL4VisibilityOptionDevice];
    }
    else
        [RN_OBJ(id<MTL4ComputeCommandEncoder>, enc) barrierAfterQueueStages:MTLStageAccelerationStructure beforeStages:M4_WORK
                                                         visibilityOptions:MTL4VisibilityOptionDevice];
}

// with overlap (rn_debug.m): the vertex stage after the compute, copy and acceleration structure work committed
// before, the fragment stage after the fragment stages committed before as well
void rn_render_after_queue_overlap(void *enc) {
    if (!enc || no_queue_barrier()) return;
    [RN_OBJ(id<MTL4RenderCommandEncoder>, enc) barrierAfterQueueStages:M4_WORK
                                                         beforeStages:MTLStageVertex | MTLStageObject | MTLStageMesh | MTLStageFragment
                                                    visibilityOptions:MTL4VisibilityOptionDevice];
    [RN_OBJ(id<MTL4RenderCommandEncoder>, enc) barrierAfterQueueStages:MTLStageFragment beforeStages:MTLStageFragment
                                                    visibilityOptions:MTL4VisibilityOptionDevice];
}

uint64_t rn_cb_mark(void) { uint64_t next; live_oldest(&next); return next; }
bool rn_cb_gone(uint64_t mark) { return live_oldest(NULL) >= mark; }

// ---------------- deferred release ----------------
bool rn_lean(void) {
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("RT_RN_LEAN");
        on = e && *e ? *e != '0' : TARGET_OS_IPHONE;
        RN_LOG("memory: %s\n", on ? "freed as soon as the GPU is done, structures in heaps (lean)" : "freed two seconds late");
    }
    return on;
}
// Kept two seconds, far longer than any frame in flight. Lean: a quarter of one (as DOOM Eternal's iPhone port: a level
// load or a settings change otherwise holds the old and the new resources together); either way not before every command
// buffer of that time is gone.
static uint64_t defer_ns(void) { return rn_lean() ? 250000000ull : 2000000000ull; }
typedef struct { void *obj; uint64_t t, cb; bool resident; } Deferred;   // cb: every command buffer before this one has to be gone
static Deferred *dq; static uint32_t dq_head, dq_n, dq_cap;   // a ring that grows: never released early (a level's
static pthread_mutex_t dq_mu = PTHREAD_MUTEX_INITIALIZER;     // streaming retires thousands of structures a second)
static void defer_drain(uint64_t now, uint64_t oldest) {   // (dq_mu held)
    // (a sum, not a difference: another thread may have queued one after now was read)
    while (dq_n && now > dq[dq_head].t + defer_ns() && dq[dq_head].cb <= oldest) {
        if (dq[dq_head].resident) rn_resident(dq[dq_head].obj, false);
        CFRelease(dq[dq_head].obj); dq_head = (dq_head + 1) % dq_cap; dq_n--;
    }
}
// Lean: a release otherwise waits for the next one to be asked for, and what a level left can sit there until then. Four
// times a second the ones that are due go, and the ray tracing heaps they emptied (rn_rt.m)
static void defer_timer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static dispatch_source_t timer;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 4, NSEC_PER_SEC / 20);
        dispatch_source_set_event_handler(timer, ^{
            @autoreleasepool {
                extern void rn_rt_trim(void);
                uint64_t oldest = live_oldest(NULL);
                pthread_mutex_lock(&dq_mu); defer_drain(rn_now(), oldest); pthread_mutex_unlock(&dq_mu);
                rn_rt_trim();
            }
        });
        dispatch_resume(timer);
    });
}
static void defer(void *obj, bool resident) {
    if (!obj) return;
    if (rn_lean()) defer_timer();
    uint64_t now = rn_now(), next, oldest = live_oldest(&next);
    pthread_mutex_lock(&dq_mu);
    defer_drain(now, oldest);
    if (dq_n == dq_cap) {
        uint32_t cap = dq_cap ? dq_cap * 2 : 4096; Deferred *n = malloc(cap * sizeof *n);
        for (uint32_t i = 0; i < dq_n; i++) n[i] = dq[(dq_head + i) % dq_cap];
        free(dq); dq = n; dq_cap = cap; dq_head = 0;
        if (cap > 4096) RN_LOG("deferred releases: %u pending\n", dq_n);
    }
    dq[(dq_head + dq_n++) % dq_cap] = (Deferred){obj, now, next, resident};
    pthread_mutex_unlock(&dq_mu);
}
void rn_defer_release(void *obj) { defer(obj, false); }
// a resident allocation: it stays in the residency set until it is released too (in flight work may still use it)
void rn_defer_retire(void *obj) { defer(obj, true); }

// ---------------- waiting for the GPU ----------------
// vkDeviceWaitIdle(device): everything submitted has run. The engine calls it before it frees and reallocates its
// resources (settings changes such as turning ray tracing on); Metal 4 command buffers don't keep what they use alive,
// so returning early let the GPU read freed memory (and hang).
void rn_wait_idle(void) {
    static id<MTLSharedEvent> ev; static uint64_t v;
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    if (!ev) ev = [dev() newSharedEvent];
    rn_queue_signal((__bridge void *)ev, ++v);
    uint64_t t0 = rn_now();
    if (![ev waitUntilSignaledValue:v timeoutMS:5000]) RN_LOG("device wait idle: timed out\n");
    static uint64_t total; total += rn_now() - t0;
    if (v <= 5 || v % 100 == 0) RN_LOG("device wait idle: %llu calls, %.1f ms waited in all\n", (unsigned long long)v, total / 1e6);
    pthread_mutex_unlock(&mu);
}
void I_vulkan_1_dll_vkDeviceWaitIdle(CPU *c) {
#if TARGET_OS_IPHONE
    {   // each wait stops the game until the GPU is done. A level has no reason for more than a few: who asks, then
        static uint64_t from; static uint32_t n, said; uint64_t now = rn_now();
        if (now - from > 10000000000ull) { from = now; n = 0; }
        if (++n >= 5 && n % 20 == 5 && said < 12 && *(const volatile uint32_t *)(uintptr_t)0x144c6c514ull == 2) {
            said++; RN_LOG("device wait idle: %u in %.1f s of a level, asked for by:\n", n, (now - from) / 1e9); rt_backtrace(c);
        }
    }
#endif
    rn_wait_idle(); RET(VK_SUCCESS);
}
