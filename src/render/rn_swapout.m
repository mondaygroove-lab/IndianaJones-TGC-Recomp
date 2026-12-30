// iOS: the engine's GPU memory in a file while another app is in front, as in the DOOM Eternal port.
// iOS closes a background app over about 6 GB, and a level takes more than 7. Close to half of that is the engine's
// private heaps (vkAllocateMemory, rn_resource.m): textures, geometry and render targets it won't load again. When the
// app goes inactive, GPU work is paused (rn_ios.m) and each heap's bytes are copied, whole and raw (one buffer over the
// heap), into a file mapped into memory, whose pages don't count against the app; the heap is then emptied (purgeable:
// its memory given back) and taken out of the residency set, at once, so that a save that is overtaken by the
// background has still freed what it got to. GPU work is allowed while the app is inactive, not in the background: what
// wasn't saved by then stays as it was. Before GPU work goes on, the heaps get memory again and the bytes come back.
// As long as GPU work is paused a saved copy stays good, so a switch back and forth goes on from where it was.
// All of it runs on one serial queue (rn_ios.m), never on two threads.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE || defined(SWAP_TEST)
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include "rn.h"
#include "rn_mtl.h"
#include "rn_objects.h"
#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <unistd.h>

typedef struct { void *heap; uint64_t size, at; bool saved, emptied; } Swap;   // saved: the file holds its bytes
static Swap *sw; static uint32_t nsw;
static RnMemory **mems; static uint32_t nmems, capmems;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;   // mems
static int fd = -1;
#define CHUNK (256ull << 20)
#define PAGE_UP(n) (((n) + 16383) & ~16383ull)

// rn_resource.m: the heaps there are. Neither happens while GPU work is paused
void rn_swap_track(RnMemory *m, bool add) {
    pthread_mutex_lock(&mu);
    if (add) {
        if (nmems == capmems) { capmems = capmems ? capmems * 2 : 256; mems = realloc(mems, capmems * sizeof *mems); }
        mems[nmems++] = m;
    } else for (uint32_t i = 0; i < nmems; i++) if (mems[i] == m) { mems[i] = mems[--nmems]; break; }
    pthread_mutex_unlock(&mu);
}
static id<MTLDevice> mdev(void) { return RN_OBJ(id<MTLDevice>, rn_gpu.mtl); }
static id<MTLCommandQueue> queue(void) { static id<MTLCommandQueue> q; if (!q) q = [mdev() newCommandQueue]; return q; }
static const char *file_path(void) {
    static char path[1024]; if (!path[0]) snprintf(path, sizeof path, "%s/gpu-swap.bin", NSTemporaryDirectory().fileSystemRepresentation);
    return path;
}
void rn_swap_clean(void) { if (fd < 0) unlink(file_path()); }   // at launch: one left by a run that iOS closed

// everything committed has run (nothing more is: the caller has closed the gate)
static bool idle(void) {
    static id<MTLSharedEvent> ev[2]; static uint64_t v; void *q[2] = { rn_mtl_queue4(), rn_mtl_queue4_present() };
    ++v;
    for (int i = 0; i < 2; i++) if (q[i]) { if (!ev[i]) ev[i] = [mdev() newSharedEvent]; [(__bridge id<MTL4CommandQueue>)q[i] signalEvent:ev[i] value:v]; }
    for (int i = 0; i < 2; i++) if (q[i] && ![ev[i] waitUntilSignaledValue:v timeoutMS:3000]) return false;
    return true;
}
// [off, off + len) of the heap to the file or back; whether the GPU did it
static bool copy_chunk(id<MTLHeap> h, uint64_t off, uint64_t len, uint64_t at, bool out) {
    uint64_t room = PAGE_UP(len);
    void *p = mmap(NULL, room, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)at);
    if (p == MAP_FAILED) { static int said; if (said++ < 4) RN_LOG("gpu swap: the file can't be mapped (%s)\n", strerror(errno)); return false; }
    bool ok = false;
    @autoreleasepool {
        id<MTLBuffer> file = [mdev() newBufferWithBytesNoCopy:p length:room options:MTLResourceStorageModeShared deallocator:nil];
        id<MTLBuffer> bytes = [h newBufferWithLength:len options:h.resourceOptions offset:off];
        if (file && bytes) {
            id<MTLCommandBuffer> cb = [queue() commandBuffer]; id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
            if (out) [e copyFromBuffer:bytes sourceOffset:0 toBuffer:file destinationOffset:0 size:len];
            else [e copyFromBuffer:file sourceOffset:0 toBuffer:bytes destinationOffset:0 size:len];
            [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
            ok = cb.status == MTLCommandBufferStatusCompleted;
            if (!ok) { static int said; if (said++ < 8) RN_LOG("gpu swap: a copy %s stopped (%s)\n", out ? "out" : "back", cb.error.localizedDescription.UTF8String ?: "?"); }
        } else { static int said; if (said++ < 4) RN_LOG("gpu swap: no buffer over a heap of %llu MB\n", (unsigned long long)h.size >> 20); }
    }
    if (ok && out) msync(p, room, MS_ASYNC);
    munmap(p, room);
    return ok;
}
static bool copy_heap(Swap *s, bool out, bool (*stop)(void)) {
    for (uint64_t o = 0; o < s->size; o += CHUNK) {
        if (stop()) return false;
        if (!copy_chunk((__bridge id<MTLHeap>)s->heap, o, MIN(s->size - o, CHUNK), s->at + o, out)) return false;
    }
    return true;
}
static void forget(void) {   // the list and the file
    for (uint32_t i = 0; i < nsw; i++) CFRelease(sw[i].heap);
    free(sw); sw = NULL; nsw = 0;
    if (fd >= 0) { close(fd); fd = -1; unlink(file_path()); }
}
static bool begin(void) {   // the list, largest first, and a file for it
    if (!idle()) { RN_LOG("gpu swap: the GPU didn't finish in 3 s: nothing saved\n"); return false; }
    uint64_t total = 0;
    pthread_mutex_lock(&mu);
    sw = calloc(nmems ? nmems : 1, sizeof *sw);
    for (uint32_t i = 0; i < nmems; i++) { id<MTLHeap> h = RN_OBJ(id<MTLHeap>, mems[i]->heap); sw[nsw++] = (Swap){ (void *)CFBridgingRetain(h), h.size, 0, false, false }; }
    pthread_mutex_unlock(&mu);
    for (uint32_t i = 1; i < nsw; i++) for (uint32_t j = i; j > 0 && sw[j].size > sw[j - 1].size; j--) { Swap t = sw[j]; sw[j] = sw[j - 1]; sw[j - 1] = t; }
    for (uint32_t i = 0; i < nsw; i++) { sw[i].at = total; total += PAGE_UP(sw[i].size); }
    struct statfs fs; uint64_t space = statfs(NSTemporaryDirectory().fileSystemRepresentation, &fs) ? 0 : (uint64_t)fs.f_bavail * fs.f_bsize;
    if (!total || space < total + (1ull << 30)) { RN_LOG("gpu swap: %llu MB to save, %llu MB free on the phone: not saved\n", (unsigned long long)total >> 20, (unsigned long long)space >> 20); forget(); return false; }
    fd = open(file_path(), O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (fd < 0 || ftruncate(fd, (off_t)total)) { RN_LOG("gpu swap: no file of %llu MB (%s)\n", (unsigned long long)total >> 20, strerror(errno)); forget(); return false; }
    return true;
}
// GPU work is paused: save every heap and give its memory back. stop: the app is wanted again
void rn_swap_save(bool (*stop)(void)) {
    uint64_t t0 = rn_now(), total = 0, out = 0, given = 0; uint32_t n = 0;
    if (stop() || (!nsw && !begin())) return;
    for (uint32_t i = 0; i < nsw && !stop(); i++) {
        if (sw[i].emptied) continue;
        if (!sw[i].saved) { if (!copy_heap(&sw[i], true, stop)) break; sw[i].saved = true; out += sw[i].size; }
        rn_resident(sw[i].heap, false); rn_resident_commit();   // (while it is resident, emptying it changes nothing)
        [(__bridge id<MTLHeap>)sw[i].heap setPurgeableState:MTLPurgeableStateEmpty];
        sw[i].emptied = true; given += sw[i].size;
    }
    for (uint32_t i = 0; i < nsw; i++) { total += sw[i].size; n += sw[i].emptied; }
    RN_LOG("gpu swap: %.0f MB written, %.0f MB given back in %.0f ms; %u of %u blocks (%.0f MB in all) are in the file\n", out / 1048576.0, given / 1048576.0, (rn_now() - t0) / 1e6, n, nsw, total / 1048576.0);
}
uint64_t rn_swap_pending(void) { uint64_t t = 0; for (uint32_t i = 0; i < nsw; i++) if (sw[i].emptied) t += sw[i].size; return t; }   // bytes to take back
// before GPU work goes on. false: not all of it is back (stopped, or the GPU refused): once more later
bool rn_swap_restore(bool (*stop)(void)) {
    if (!nsw) return true;
    uint64_t t0 = rn_now(), back = 0; uint32_t n = 0; bool ok = true;
    for (uint32_t i = 0; ok && i < nsw; i++) {
        if (!sw[i].emptied) continue;
        [(__bridge id<MTLHeap>)sw[i].heap setPurgeableState:MTLPurgeableStateNonVolatile];
        if (copy_heap(&sw[i], false, stop)) { rn_resident(sw[i].heap, true); sw[i].emptied = false; back += sw[i].size; n++; }
        else { [(__bridge id<MTLHeap>)sw[i].heap setPurgeableState:MTLPurgeableStateEmpty]; ok = false; }   // (the file still has it)
    }
    rn_resident_commit();
    if (!ok) { RN_LOG("gpu swap: %u blocks (%.0f MB) copied back, %.0f MB still in the file\n", n, back / 1048576.0, rn_swap_pending() / 1048576.0); return false; }
    { extern void rn_sparse_remap(void); if (n) rn_sparse_remap(); }   // (rn_resource.m)
    if (n) RN_LOG("gpu swap: %u blocks (%.0f MB) copied back in %.0f ms\n", n, back / 1048576.0, (rn_now() - t0) / 1e6);
    forget();
    return true;
}
#endif
