// The job system's semaphores, without the runtime's general wait. Its workers go to sleep and wake up at every gap in a
// frame, and handles.c takes one lock for all of the game's handles, then a condition variable, for each: with the wait and
// its lock's own waits that was the largest system-call stack in every log (h_wait < F_140519c40; 1 thread in 10 at a time).
// These are a count and a sleep on its address: no lock, and no system call for a release nobody waits for. Made at three
// places in the engine only (F_140517f90, F_140518290), and only ever waited for one at a time (WaitForSingleObject).
// The Makefile renames handles.c's own functions to fw_*, for every other handle.
#include "rt.h"
#include "frame_deadline.h"
#include <errno.h>
#include <os/os_sync_wait_on_address.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
void fw_kernel32_CreateSemaphoreA(CPU *c); void fw_kernel32_ReleaseSemaphore(CPU *c);
void fw_kernel32_WaitForSingleObject(CPU *c); void fw_kernel32_CloseHandle(CPU *c);
void cocoa_pump(int wait_ms);

typedef struct { _Alignas(128) _Atomic uint32_t count; _Atomic uint32_t waiting; } Sem;
#define HANDLES 65536   // (handles.c: multiples of 4 below HANDLES * 4)
static Sem *_Atomic sems[HANDLES];
_Atomic uint64_t ind_sem_sleeps, ind_sem_wakes;   // logged by rn_ios.m
static Sem *sem_of(uint64_t h) { return h & 3 || h / 4 >= HANDLES ? NULL : atomic_load_explicit(&sems[h / 4], memory_order_acquire); }

static bool take(Sem *s) {
    uint32_t n = atomic_load(&s->count);
    while (n) if (atomic_compare_exchange_weak(&s->count, &n, n - 1)) return true;
    return false;
}
void job_sem_release(void *sem, uint32_t n) {
    Sem *s = sem; if (!n) return;
    atomic_fetch_add(&s->count, n);
    uint32_t w = atomic_load(&s->waiting);   // (after the count, as the waiter reads the count after this: one of the two sees the other)
    if (!w) return;
    ind_sem_wakes++;
    if (n >= w) os_sync_wake_by_address_all(&s->count, 4, OS_SYNC_WAKE_BY_ADDRESS_NONE);
    else while (n-- && !os_sync_wake_by_address_any(&s->count, 4, OS_SYNC_WAKE_BY_ADDRESS_NONE)) {}
}
bool job_sem_wait(void *sem, uint32_t ms) {
    Sem *s = sem; if (take(s)) return true;
    if (!ms) return false;
    uint64_t end = ms == 0xFFFFFFFFu ? 0 : clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + ms * 1000000ull; bool got, on_main = pthread_main_np();
    atomic_fetch_add(&s->waiting, 1); ind_sem_sleeps++;
    while (!(got = take(s))) {
        uint64_t left = 0;
        if (end) { uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); if (now >= end) break; left = end - now; }
        if (on_main) { cocoa_pump(0); if (!left || left > 4000000) left = 4000000; }   // (as handles.c: the run loop goes on)
        if (left) os_sync_wait_on_address_with_timeout(&s->count, 0, 4, OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, left);
        else os_sync_wait_on_address(&s->count, 0, 4, OS_SYNC_WAIT_ON_ADDRESS_NONE);
    }
    atomic_fetch_sub(&s->waiting, 1);
    return got;
}
void *job_sem_new(uint32_t count) { Sem *s = aligned_alloc(128, sizeof(Sem)); atomic_init(&s->count, count); atomic_init(&s->waiting, 0); return s; }

void I_kernel32_dll_CreateSemaphoreA(CPU *c) {
    uint64_t from = rd64(c->rsp); uint32_t count = (uint32_t)A1;
    fw_kernel32_CreateSemaphoreA(c);   // (the handle's number is the runtime's)
    uint64_t h = c->rax;
    if (from != 0x140518075ull && from != 0x140518095ull && from != 0x140518503ull) return;
    static int off = -1; if (off < 0) { const char *e = getenv("RT_JOB_SEM"); off = e && *e == '0'; }
    if (off || !h || h & 3 || h / 4 >= HANDLES) return;
    atomic_store_explicit(&sems[h / 4], job_sem_new(count), memory_order_release);
    static _Atomic int n; if (!n++) rt_log("[jobs] the job system's semaphores: sleeping on an address\n");
}
void I_kernel32_dll_ReleaseSemaphore(CPU *c) {
    Sem *s = sem_of(A0); if (!s) { fw_kernel32_ReleaseSemaphore(c); return; }
    if (A2) wr32(A2, atomic_load(&s->count));
    job_sem_release(s, (uint32_t)A1); RET(1);
}
void I_kernel32_dll_WaitForSingleObject(CPU *c) {
    Sem *s = sem_of(A0); if (!s) { fw_kernel32_WaitForSingleObject(c); return; }
    // (a priority another thread set for this one is applied in h_wait, by the thread itself: a wait for nothing does it)
    static __thread uint32_t nth; if (nth++ % 256 == 0) { uint32_t h_wait(int, const uint64_t *, int, uint32_t); h_wait(0, NULL, 0, 0); }
    bool worker = (uint32_t)A1 == 0xFFFFFFFFu && !pthread_main_np();   // (a job worker, idle: it joins or leaves the frame's deadline here)
    if (worker) frame_deadline_self();
    bool got = job_sem_wait(s, (uint32_t)A1);
    if (worker) frame_deadline_self();   // (it may have been woken to end)
    RET(got ? 0 : 0x102);
}
void I_kernel32_dll_CloseHandle(CPU *c) {
    if (sem_of(A0)) atomic_store(&sems[A0 / 4], NULL);   // (the semaphore itself stays: a thread may still be leaving it)
    fw_kernel32_CloseHandle(c);
}
