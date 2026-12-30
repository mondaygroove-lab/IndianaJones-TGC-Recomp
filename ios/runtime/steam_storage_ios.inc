
// ---------------- iOS: ISteamRemoteStorage on local files ----------------
// Appended to ios/build/steam.c by ios/Makefile (the framework stays pristine).
// Indiana Jones and the Great Circle (Steam release) keeps its saves and profile in Steam Cloud through ISteamRemoteStorage. On macOS the
// calls go to the Steam client; an iPhone has none, and offline every call answers 0, so the game could never save.
// Here the calls go to files instead: Documents/SteamCloud/<name> (visible in Finder and the Files app). The folder
// has the same layout as Steam's own copy on Windows (Steam/userdata/<id>/<app id>/remote), so saves can be copied
// between the PC and the phone. Async calls complete at once through the offline call results above.
#include <dirent.h>
#include <sys/stat.h>
#include <errno.h>
#include <limits.h>

static char ios_rs_root[PATH_MAX];
static pthread_mutex_t ios_rs_mu = PTHREAD_MUTEX_INITIALIZER;
static const char *ios_rs_dir(void) {
    if (!ios_rs_root[0]) {
        const char *e = rt_game_env("CLOUD_DIR");
        if (e && *e) snprintf(ios_rs_root, sizeof ios_rs_root, "%s", e);
        else snprintf(ios_rs_root, sizeof ios_rs_root, "%s/Documents/SteamCloud", getenv("HOME") ? getenv("HOME") : "/tmp");
        mkdir(ios_rs_root, 0755);
        rt_log("[steam] iOS: remote storage in %s\n", ios_rs_root);
    }
    return ios_rs_root;
}
// the file for a remote-storage name ('\\' becomes '/', no way out of the folder); parents created when writing
static int ios_rs_path(const char *name, char *out, size_t n, int for_write) {
    if (!name || !*name || strstr(name, "..")) return 0;
    snprintf(out, n, "%s/%s", ios_rs_dir(), name);
    for (char *p = out + strlen(ios_rs_root); *p; p++) if (*p == '\\') *p = '/';
    if (for_write) { char d[PATH_MAX]; snprintf(d, sizeof d, "%s", out); for (char *p = d + strlen(ios_rs_root) + 1; *p; p++) if (*p == '/') { *p = 0; mkdir(d, 0755); *p = '/'; } }
    return 1;
}
static int ios_rs_write(const char *name, const void *data, size_t n) {
    char p[PATH_MAX], tmp[PATH_MAX + 8];
    if (!ios_rs_path(name, p, sizeof p, 1)) return 0;
    snprintf(tmp, sizeof tmp, "%s.tmp", p);
    FILE *f = fopen(tmp, "wb"); if (!f) { rt_log("[steam] iOS: cannot write %s (%d)\n", p, errno); return 0; }
    int ok = fwrite(data, 1, n, f) == n; ok &= fclose(f) == 0;
    ok = ok && rename(tmp, p) == 0;
    static int logged; if (logged++ < 20) rt_log("[steam] iOS: wrote %s (%zu bytes)%s\n", name, n, ok ? "" : " FAILED");
    return ok;
}
static int32_t ios_rs_read(const char *name, void *buf, uint32_t off, uint32_t n) {
    char p[PATH_MAX]; if (!ios_rs_path(name, p, sizeof p, 0)) return 0;
    FILE *f = fopen(p, "rb"); if (!f) return 0;
    if (off) fseek(f, off, SEEK_SET);
    size_t r = fread(buf, 1, n, f); fclose(f);
    return (int32_t)r;
}
static int64_t ios_rs_size(const char *name, int64_t *mtime) {
    char p[PATH_MAX]; struct stat st;
    if (!ios_rs_path(name, p, sizeof p, 0) || stat(p, &st) || !S_ISREG(st.st_mode)) return -1;
    if (mtime) *mtime = st.st_mtime;
    return st.st_size;
}
// the call result is ready at once (the offline ones wait OFFLINE_DELAY_MS, like a failing network)
static uint64_t ios_rs_complete(int id, const void *data, int size) {
    uint64_t h = complete_call(id, data, size);
    pthread_mutex_lock(&smu); CallResult *r = offline_result(h); if (r) r->ready_ms = 0; pthread_mutex_unlock(&smu);
    return h;
}

// FileReadAsync data, kept until FileReadAsyncComplete copies it out
typedef struct { uint64_t h; void *data; uint32_t n; } IosPending;
static IosPending ios_pend[64];
// FileWriteStream*: the stream's bytes collect in memory and are written on close
typedef struct { uint64_t h; char name[260]; uint8_t *data; size_t n, cap; } IosStream;
static IosStream ios_streams[16];
static uint64_t ios_next_stream = 0x494f5300000001ull;

#define IOS_NAME(op, ret) char nb_[512]; const char *name = rt_steam_storage_name(op, A1 ? STR(A1) : "", nb_, sizeof nb_); if (!name) { RET(ret); return; }
#define IOS_ASK(op, ret) { char nb_[8]; if (!rt_steam_storage_name(op, "", nb_, sizeof nb_)) { RET(ret); return; } }
static void ios_FileWrite(CPU *c, int i, int s) { IOS_NAME(RT_RS_WRITE, 0) RET(ios_rs_write(name, PTR(A2), (uint32_t)A3)); }
static void ios_FileRead(CPU *c, int i, int s) { IOS_NAME(RT_RS_READ, 0) RET((uint32_t)ios_rs_read(name, PTR(A2), 0, (uint32_t)A3)); }
// RemoteStorageFileWriteAsyncComplete_t (1331) { EResult }
static void ios_FileWriteAsync(CPU *c, int i, int s) {
    IOS_NAME(RT_RS_WRITE, 0)
    int32_t res = ios_rs_write(name, PTR(A2), (uint32_t)A3) ? 1 : 2;   // k_EResultOK / k_EResultFail
    RET(ios_rs_complete(1331, &res, 4));
}
// RemoteStorageFileReadAsyncComplete_t (1332), Windows layout { SteamAPICall_t h; EResult; uint32 nOffset; uint32 cubRead }
static void ios_FileReadAsync(CPU *c, int i, int s) {
    IOS_NAME(RT_RS_READ, 0)
    uint32_t off = (uint32_t)A2, want = (uint32_t)A3;
    void *buf = malloc(want ? want : 1);
    int64_t size = ios_rs_size(name, NULL);
    int32_t got = size >= 0 ? ios_rs_read(name, buf, off, want) : 0;
    uint8_t r[24] = {0}; int32_t res = size >= 0 ? 1 : 9;   // k_EResultOK / k_EResultFileNotFound
    memcpy(r + 8, &res, 4); memcpy(r + 12, &off, 4); memcpy(r + 16, &got, 4);   // (r + 0: the call's handle, below)
    pthread_mutex_lock(&ios_rs_mu);
    IosPending *p = NULL;
    for (int k = 0; k < 64 && !p; k++) if (!ios_pend[k].h) p = &ios_pend[k];
    if (!p) { p = &ios_pend[0]; free(p->data); }
    p->data = buf; p->n = (uint32_t)got;
    uint64_t hh = ios_rs_complete(1332, r, 24);
    p->h = hh;
    pthread_mutex_unlock(&ios_rs_mu);
    pthread_mutex_lock(&smu); CallResult *cr = offline_result(hh); if (cr) memcpy(cr->data, &hh, 8); pthread_mutex_unlock(&smu);
    RET(hh);
}
static void ios_FileReadAsyncComplete(CPU *c, int i, int s) {
    pthread_mutex_lock(&ios_rs_mu);
    int ok = 0;
    for (int k = 0; k < 64; k++) if (ios_pend[k].h == A1) {
        uint32_t n = (uint32_t)A3 < ios_pend[k].n ? (uint32_t)A3 : ios_pend[k].n;
        memcpy(PTR(A2), ios_pend[k].data, n); free(ios_pend[k].data); ios_pend[k] = (IosPending){0}; ok = 1; break;
    }
    pthread_mutex_unlock(&ios_rs_mu);
    RET(ok);
}
static void ios_FileForget(CPU *c, int i, int s) { RET(1); }
static void ios_FileDelete(CPU *c, int i, int s) {
    IOS_NAME(RT_RS_DELETE, 0)
    char p[PATH_MAX]; RET(ios_rs_path(name, p, sizeof p, 0) && unlink(p) == 0);
}
static void ios_FileShare(CPU *c, int i, int s) { int32_t res = 2; uint8_t r[16] = {0}; memcpy(r, &res, 4); RET(ios_rs_complete(1307, r, 16)); }
static void ios_SetSyncPlatforms(CPU *c, int i, int s) { RET(1); }
static void ios_StreamOpen(CPU *c, int i, int s) {
    IOS_NAME(RT_RS_STREAM, ~0ull)
    pthread_mutex_lock(&ios_rs_mu);
    IosStream *st = NULL; for (int k = 0; k < 16 && !st; k++) if (!ios_streams[k].h) st = &ios_streams[k];
    uint64_t h = ~0ull;
    if (st) { memset(st, 0, sizeof *st); st->h = h = ios_next_stream++; snprintf(st->name, sizeof st->name, "%s", name); }
    pthread_mutex_unlock(&ios_rs_mu);
    RET(h);
}
static IosStream *ios_stream(uint64_t h) { for (int k = 0; k < 16; k++) if (ios_streams[k].h == h) return &ios_streams[k]; return NULL; }
static void ios_StreamChunk(CPU *c, int i, int s) {
    IOS_ASK(RT_RS_STREAM, 0)
    pthread_mutex_lock(&ios_rs_mu);
    IosStream *st = ios_stream(A1); int ok = 0; size_t n = (uint32_t)A3;
    if (st) {
        if (st->n + n > st->cap) { st->cap = (st->n + n) * 2; st->data = realloc(st->data, st->cap); }
        memcpy(st->data + st->n, PTR(A2), n); st->n += n; ok = 1;
    }
    pthread_mutex_unlock(&ios_rs_mu);
    RET(ok);
}
static void ios_StreamClose(CPU *c, int i, int s) {
    IOS_ASK(RT_RS_STREAM, 0)
    pthread_mutex_lock(&ios_rs_mu);
    IosStream *st = ios_stream(A1); int ok = 0;
    if (st) { ok = ios_rs_write(st->name, st->data ? (void *)st->data : (void *)"", st->n); free(st->data); memset(st, 0, sizeof *st); }
    pthread_mutex_unlock(&ios_rs_mu);
    RET(ok);
}
static void ios_StreamCancel(CPU *c, int i, int s) {
    pthread_mutex_lock(&ios_rs_mu);
    IosStream *st = ios_stream(A1); if (st) { free(st->data); memset(st, 0, sizeof *st); }
    pthread_mutex_unlock(&ios_rs_mu);
    RET(st != NULL);
}
static void ios_FileExists(CPU *c, int i, int s) { IOS_NAME(RT_RS_READ, 0) RET(ios_rs_size(name, NULL) >= 0); }
static void ios_FilePersisted(CPU *c, int i, int s) { RET(A1 && ios_rs_size(STR(A1), NULL) >= 0); }
static void ios_GetFileSize(CPU *c, int i, int s) { IOS_NAME(RT_RS_READ, 0) int64_t n = ios_rs_size(name, NULL); RET((uint32_t)(n < 0 ? 0 : n)); }
static void ios_GetFileTimestamp(CPU *c, int i, int s) { IOS_NAME(RT_RS_READ, 0) int64_t t = 0; ios_rs_size(name, &t); RET((uint64_t)t); }
static void ios_GetSyncPlatforms(CPU *c, int i, int s) { RET(0xffffffffu); }   // k_ERemoteStoragePlatformAll

// the file list (GetFileCount builds it, GetFileNameAndSize reads it; names stay valid until the next count)
static char ios_names[1024][260]; static int32_t ios_sizes[1024]; static int ios_nnames;
static void ios_list(const char *dir, const char *rel) {
    DIR *d = opendir(dir); if (!d) return;
    struct dirent *e;
    while ((e = readdir(d)) && ios_nnames < 1024) {
        if (e->d_name[0] == '.' || strstr(e->d_name, ".tmp")) continue;
        char full[PATH_MAX], r[260]; struct stat st;
        snprintf(full, sizeof full, "%s/%s", dir, e->d_name);
        snprintf(r, sizeof r, "%s%s%s", rel, *rel ? "/" : "", e->d_name);
        if (stat(full, &st)) continue;
        if (S_ISDIR(st.st_mode)) ios_list(full, r);
        else if (S_ISREG(st.st_mode)) { snprintf(ios_names[ios_nnames], 260, "%s", r); ios_sizes[ios_nnames++] = (int32_t)st.st_size; }
    }
    closedir(d);
}
static void ios_GetFileCount(CPU *c, int i, int s) {
    IOS_ASK(RT_RS_LIST, 0)
    pthread_mutex_lock(&ios_rs_mu); ios_nnames = 0; ios_list(ios_rs_dir(), ""); int n = ios_nnames; pthread_mutex_unlock(&ios_rs_mu);
    static int logged; if (logged++ < 3) rt_log("[steam] iOS: %d files in remote storage\n", n);
    RET((uint32_t)n);
}
static void ios_GetFileNameAndSize(CPU *c, int i, int s) {
    int k = (int)A1;
    if (k < 0 || k >= ios_nnames) { if (A2) wr32(A2, 0); RET(G("")); return; }
    if (A2) wr32(A2, (uint32_t)ios_sizes[k]);
    RET(G(ios_names[k]));
}
static void ios_GetQuota(CPU *c, int i, int s) { if (A1) wr64(A1, 1ull << 30); if (A2) wr64(A2, 1ull << 29); RET(1); }
static void ios_CloudOn(CPU *c, int i, int s) { RET(1); }
static void ios_SetCloudForApp(CPU *c, int i, int s) { }

__attribute__((constructor)) static void ios_remote_storage_slots(void) {   // after steam_slots (defined earlier in this file)
    if (!rt_game.steam_remote_storage) return;
    static const slotfn rs[] = { ios_FileWrite, ios_FileRead, ios_FileWriteAsync, ios_FileReadAsync, ios_FileReadAsyncComplete,
        ios_FileForget, ios_FileDelete, ios_FileShare, ios_SetSyncPlatforms, ios_StreamOpen, ios_StreamChunk, ios_StreamClose,
        ios_StreamCancel, ios_FileExists, ios_FilePersisted, ios_GetFileSize, ios_GetFileTimestamp, ios_GetSyncPlatforms,
        ios_GetFileCount, ios_GetFileNameAndSize, ios_GetQuota, ios_CloudOn, ios_CloudOn, ios_SetCloudForApp };
    for (size_t k = 0; k < sizeof rs / sizeof *rs; k++) impl[IF_REMOTESTORAGE][k] = rs[k];
}
