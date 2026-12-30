// The frame's deadline, told to iOS. Some 40 s into a level iOS took the game off the two fast cores for good, at heat "fair",
// and not even a GPU with a third less to do brought them back (logs 45 and 46: fast cores 0 %, the four others 100 % at
// 1.35 GHz, 60 ms a frame). Its performance controller sees threads that are always busy and no reason to hurry them. The
// threads that make a frame therefore join one os_workgroup interval, and each frame is an interval with its time to be
// done. (The nxnative project found the same on an iPad Pro M4 and this cure, its issue 1573 and pull request 2495.)
// A thread can only join and leave by itself: the job workers do it where they wait for work (job_sem.c), and the thread
// that presents once a frame. All have left before the game can end them: outside a level nobody belongs to it.
#include "rt.h"
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <os/clock.h>
#include <os/workgroup.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include "frame_deadline.h"
_Atomic bool frame_deadline_on;
static _Atomic(os_workgroup_interval_t) group; static _Atomic int joined_n; static _Atomic bool gave_up;
static __thread bool mine; static __thread os_workgroup_join_token_s token;
static bool open_;   // an interval has started and not finished; under `mu`
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

int frame_deadline_threads(void) { return joined_n; }
void frame_deadline_set(bool on) {   // from one thread only (rn_vk_indy.m)
    if (on && !group && !gave_up) {
        const char *e = getenv("RT_FRAME_DEADLINE");
        void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
        os_workgroup_interval_t (*make)(const char *, os_clockid_t, os_workgroup_attr_t) = h ? (void *)dlsym(h, "AudioWorkIntervalCreate") : NULL;
        os_workgroup_interval_t g = make && !(e && *e == '0') ? make("frame", OS_CLOCK_MACH_ABSOLUTE_TIME, NULL) : NULL;
        if (!g) { gave_up = true; rt_log("[deadline] iOS made no work interval\n"); return; }
        group = g;
    }
    bool want = on && group && !gave_up;
    if (atomic_exchange(&frame_deadline_on, want) != want) { static _Atomic int n; if (n++ < 40) rt_log("[deadline] %s\n", want ? "each frame has one" : "off"); }
}
// The calling thread joins or leaves, as wanted now
void frame_deadline_self(void) {
    bool want = frame_deadline_on; if (want == mine) return;
    os_workgroup_interval_t g = group;
    if (!want) {
        // the interval in progress ends with the last thread that could end it
        pthread_mutex_lock(&mu); if (open_) { (void)!os_workgroup_interval_finish(g, NULL); open_ = false; } pthread_mutex_unlock(&mu);
        os_workgroup_leave(g, &token); mine = false; joined_n--; return;
    }
    int r = os_workgroup_join(g, &token);
    if (r) { gave_up = true; frame_deadline_on = false; rt_log("[deadline] a thread could not join: error %d\n", r); return; }
    mine = true; joined_n++;
}
// On the thread that presents: a frame's work is over as its present begins, and the next frame's starts after the present
// has waited for the screen and the GPU. (61 had no gap between them: every frame looked late, and iOS ran the fast cores at
// 3.75 GHz for a frame that then waited 16 ms for the GPU.)
void frame_deadline_end(void) {
    if (!mine) return;
    pthread_mutex_lock(&mu); if (open_) { (void)!os_workgroup_interval_finish(group, NULL); open_ = false; } pthread_mutex_unlock(&mu);
}
void frame_deadline_begin(uint64_t due_ns) {
    frame_deadline_self(); if (!mine) return;
    static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    pthread_mutex_lock(&mu);
    if (open_) (void)!os_workgroup_interval_finish(group, NULL);
    uint64_t now = mach_absolute_time(); int r = os_workgroup_interval_start(group, now, now + due_ns * tb.denom / tb.numer, NULL); open_ = !r;
    pthread_mutex_unlock(&mu);
    static _Atomic int said; if (r && said++ < 5) rt_log("[deadline] a frame could not be started: error %d\n", r);
}
