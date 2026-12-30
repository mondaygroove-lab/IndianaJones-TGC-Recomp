// ---- iOS: where the app's CPU memory is (appended to kernel32.c by ios/Makefile, for the region table) ----
// Every 30 s while the footprint is over 3 GB (and once on request: rt_ios_vm_census), the app's memory map is walked
// and each entry's memory in use (pages written, in RAM or compressed) is added to:
//   - the game's VirtualAlloc reservation it lies in (the 12 largest are listed: base, reserved size, in use),
//   - else its kind by the map entry's tag: malloc (the game's HeapAlloc / malloc and ours), the game's exe image,
//     GPU driver memory mapped into the app, code, stacks, other.
// GPU memory that isn't mapped into the app (Metal private textures) is the footprint minus what the map holds.
// Log lines: "[memmap] ...".
#include <mach/mach.h>
#include <malloc/malloc.h>
static int census_cmp(const void *a, const void *b) {
    const Region *x = a, *y = b; return x->base < y->base ? -1 : x->base > y->base;
}
typedef struct { uint64_t base, size, used, comp; } CensusRow;
static int census_row_cmp(const void *a, const void *b) {
    const CensusRow *x = a, *y = b; return x->used < y->used ? 1 : x->used > y->used ? -1 : 0;
}
void rt_ios_vm_census(const char *why) {
    static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
    if (pthread_mutex_trylock(&one)) return;
    pthread_mutex_lock(&vmu);
    int n = nregions;
    Region *rs = malloc(sizeof(Region) * (n ? n : 1));
    memcpy(rs, regions, sizeof(Region) * n);
    pthread_mutex_unlock(&vmu);
    qsort(rs, n, sizeof *rs, census_cmp);
    CensusRow *rows = calloc(n ? n : 1, sizeof *rows);
    for (int i = 0; i < n; i++) { rows[i].base = rs[i].base; rows[i].size = rs[i].size; }
    enum { K_GUEST, K_MALLOC, K_IMAGE, K_GPU, K_CODE, K_STACK, K_OTHER, K_N };
    static const char *kname[K_N] = { "game reservations", "malloc (game heaps + ours)", "game exe image", "GPU driver (mapped)", "code", "stacks", "other" };
    uint64_t used[K_N] = {0}, comp[K_N] = {0};
    uint64_t pg = (uint64_t)getpagesize();
    vm_address_t addr = 0; vm_size_t sz = 0;
    int ri = 0;
    for (;;) {
        vm_region_extended_info_data_t info; mach_msg_type_number_t cnt = VM_REGION_EXTENDED_INFO_COUNT; mach_port_t obj = MACH_PORT_NULL;
        if (vm_region_64(mach_task_self(), &addr, &sz, VM_REGION_EXTENDED_INFO, (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        if (info.share_mode == SM_PRIVATE || info.share_mode == SM_COW || info.share_mode == SM_PRIVATE_ALIASED || info.share_mode == SM_LARGE_PAGE) {
            uint64_t u = (uint64_t)(info.pages_dirtied + info.pages_swapped_out) * pg, cp = (uint64_t)info.pages_swapped_out * pg;
            if (u) {
                while (ri < n && rows[ri].base + rows[ri].size <= addr) ri++;
                int k;
                if (ri < n && addr >= rows[ri].base && addr < rows[ri].base + rows[ri].size) { rows[ri].used += u; rows[ri].comp += cp; k = K_GUEST; }
                else if (info.user_tag >= VM_MEMORY_MALLOC && info.user_tag <= VM_MEMORY_MALLOC_PROB_GUARD) k = K_MALLOC;
                else if (addr >= 0x140000000ull && addr < 0x150000000ull) k = K_IMAGE;
                else if (info.user_tag == VM_MEMORY_IOACCELERATOR || info.user_tag == VM_MEMORY_IOKIT || info.user_tag == VM_MEMORY_IOSURFACE) k = K_GPU;
                else if (info.protection & VM_PROT_EXECUTE || info.user_tag == VM_MEMORY_DYLIB || info.user_tag == VM_MEMORY_DYLD) k = K_CODE;
                else if (info.user_tag == VM_MEMORY_STACK) k = K_STACK;
                else k = K_OTHER;
                used[k] += u; comp[k] += cp;
            }
        }
        addr += sz;
    }
    task_vm_info_data_t ti; mach_msg_type_number_t tc = TASK_VM_INFO_COUNT;
    uint64_t foot = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&ti, &tc) == KERN_SUCCESS ? ti.phys_footprint : 0;
    malloc_statistics_t ms = {0}; malloc_zone_statistics(NULL, &ms);
    uint64_t mapped = 0; for (int k = 0; k < K_N; k++) mapped += used[k];
    const double M = 1048576.0;
    rt_log("[memmap] %s: footprint %.0f MB; in the memory map %.0f MB, so about %.0f MB not mapped (GPU textures and buffers)\n",
           why, foot / M, mapped / M, foot > mapped ? (foot - mapped) / M : 0.0);
    for (int k = 0; k < K_N; k++) rt_log("[memmap]   %-27s %6.0f MB (%.0f MB of it compressed)\n", kname[k], used[k] / M, comp[k] / M);
    rt_log("[memmap]   malloc in use %.0f MB in %u blocks (%.0f MB taken from the system)\n", ms.size_in_use / M, ms.blocks_in_use, ms.size_allocated / M);
    // the game's reservations: by size class, then the largest users
    static const uint64_t cls[] = { 1ull << 20, 16ull << 20, 64ull << 20, 256ull << 20, 1ull << 30, ~0ull };
    static const char *cname[] = { "< 1 MB", "1-16 MB", "16-64 MB", "64-256 MB", "256 MB-1 GB", ">= 1 GB" };
    uint64_t cres[6] = {0}, cuse[6] = {0}; int ccount[6] = {0};
    for (int i = 0; i < n; i++) { int c = 0; while (rows[i].size >= cls[c]) c++; cres[c] += rows[i].size; cuse[c] += rows[i].used; ccount[c]++; }
    for (int c = 0; c < 6; c++) if (ccount[c])
        rt_log("[memmap]   reservations %-11s %5d: reserved %7.0f MB, in use %6.0f MB\n", cname[c], ccount[c], cres[c] / M, cuse[c] / M);
    qsort(rows, n, sizeof *rows, census_row_cmp);
    for (int i = 0; i < n && i < 12 && rows[i].used >= (8ull << 20); i++)
        rt_log("[memmap]   #%-2d 0x%llx: reserved %.0f MB, in use %.0f MB (%.0f MB compressed)\n", i + 1, (unsigned long long)rows[i].base,
               rows[i].size / M, rows[i].used / M, rows[i].comp / M);
    free(rows); free(rs);
    pthread_mutex_unlock(&one);
}
static void *census_thread(void *arg) {
    (void)arg;
    for (int t = 0;; t++) {
        sleep(30);
        task_vm_info_data_t ti; mach_msg_type_number_t tc = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&ti, &tc) == KERN_SUCCESS && ti.phys_footprint > (3ull << 30)) {
            char w[32]; snprintf(w, sizeof w, "t=%ds", (t + 1) * 30); rt_ios_vm_census(w);
        }
    }
    return NULL;
}
__attribute__((constructor)) static void census_start(void) {
    pthread_t th; if (!pthread_create(&th, NULL, census_thread, NULL)) pthread_detach(th);
}
