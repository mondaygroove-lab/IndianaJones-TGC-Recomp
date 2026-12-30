// GalaxySteamWrapper64.dll for the GOG release. The GOG build of TheGreatCircle.exe calls the Steam API through GOG's
// wrapper, a DLL that exports Steam's own function names and answers them from GOG Galaxy. There is no Galaxy client
// for the runtime to reach, so each call goes to the runtime's own Steam layer (framework/win64/runtime/steam.c), which
// runs offline here (src/game.c). All eleven functions the exe imports are below; Galaxy64.dll's two are in galaxy.c.
#include "rt.h"
#include <stdlib.h>
#include <string.h>
#ifdef HOST_IOS
#include "host/display.h"
#include <CoreFoundation/CoreFoundation.h>
#include "ios/screen_sizes.h"
#endif
#define FORWARD(name) \
    void I_steam_api64_dll_##name(CPU *c); \
    void I_galaxysteamwrapper64_dll_##name(CPU *c) { I_steam_api64_dll_##name(c); }
FORWARD(SteamAPI_Init)
FORWARD(SteamAPI_Shutdown)
FORWARD(SteamAPI_RunCallbacks)
FORWARD(SteamAPI_GetHSteamUser)
#ifdef HOST_IOS
// iOS has one memory limit for the whole app, and the engine's file cache takes 512 MB of it, whole. The launch line
// didn't change it (a cheat setting), and the engine makes the cache while it starts. Its C++ constructors register
// Steam callbacks before that, before it reads its settings' defaults: fs_streamCacheSize (0x143eb64c0) starts at 256
// here. The value's string and the default's stay one pointer, as the engine expects of an unchanged setting.
static void small_file_cache(void) {
    static char mb[] = "256";
    uint64_t in = rd64(0x143eb64c0ull), value = in ? rd64(in) : 0;
    if (!value || value != rd64(in + 0x30) || strcmp(PTR(value), "512")) { rt_log("[ios] file cache: left as it is\n"); return; }
    wr64(in, G(mb)); wr64(in + 0x30, G(mb));
    if (rd32(in + 8)) wr32(in + 8, 256);   // (already read: 0 before that)
    rt_log("[ios] file cache: 256 MB, not 512\n");
}
// The engine makes as many general job workers as there are cores (6), and three more for special work, beside Metal's own
// threads. 5 here while COOL is on (read once, at the launch). Not 4: only with more than 4 does it keep one worker free of
// low-priority jobs (F_140518290). jobs_numThreads (0x143ea76a0) is -1, as many as fit; set the same way as the cache above.
static void fewer_workers(void) {
    static char want[] = "5";
    Boolean set = false; Boolean cool = CFPreferencesGetAppBooleanValue(CFSTR("cool"), kCFPreferencesCurrentApplication, &set);
    if (set && !cool) { rt_log("[ios] job workers: the game's own number (COOL is off)\n"); return; }
    uint64_t in = rd64(0x143ea76a0ull), value = in ? rd64(in) : 0;
    if (!value || value != rd64(in + 0x30) || strcmp(PTR(value), "-1")) { rt_log("[ios] job workers: left as they are\n"); return; }
    wr64(in, G(want)); wr64(in + 0x30, G(want));
    if (rd32(in + 8)) wr32(in + 8, 5);   // (already read: 0 before that)
    rt_log("[ios] job workers: 5 and the engine's 3, not 6 and 3\n");
}
// A worker with nothing to do looks for work in a loop for jobs_parkAfterUs (50 us) before it sleeps, at every gap in a frame:
// four of them showed the same 32 % of a core each in the logs. 10 us while COOL is on (read as the workers start).
static void sleepy_workers(void) {
    static char want[] = "10";
    Boolean set = false; Boolean cool = CFPreferencesGetAppBooleanValue(CFSTR("cool"), kCFPreferencesCurrentApplication, &set);
    if (set && !cool) return;
    uint64_t in = rd64(0x143ea7970ull), value = in ? rd64(in) : 0;
    if (!value || value != rd64(in + 0x30) || strcmp(PTR(value), "50")) { rt_log("[ios] job workers' sleep: left as it is\n"); return; }
    wr64(in, G(want)); wr64(in + 0x30, G(want));
    if (rd32(in + 8)) wr32(in + 8, 10);
    rt_log("[ios] job workers sleep after 10 us without work, not 50\n");
}
// The game renders at a part of the screen's width and height and iOS scales the picture up: its full-size buffers take
// about 250 bytes a pixel (its own estimate, F_141a60400), 860 MB at an iPhone Air's 2736x1260 and 380 MB at 1824x840. The
// first level loaded with 36 MB left before iOS's limit and the app was ended. RT_DESKTOP is the runtime's (display.c),
// read when the game first asks about the screen, after this. An RT_DESKTOP already set is kept. The size is
// the one last chosen, with the SCREEN button or in the game's Resolution menu (both keep it for this screen, SCREEN_KEY).
static void small_desktop(void) {
    HostDisplay d = {0};
    if (getenv("RT_DESKTOP") || host_displays(&d, 1) < 1) return;
    free(d.modes);
    uint32_t s[SCREEN_SIZES][2], W = d.current.pixel_width, H = d.current.pixel_height; int n = screen_sizes(W, H, s);
    if (!n) return;
    CFStringRef key = CFStringCreateWithFormat(NULL, NULL, CFSTR(SCREEN_KEY), W, H);
    Boolean set = false; CFIndex chosen = CFPreferencesGetAppIntegerValue(key, kCFPreferencesCurrentApplication, &set);
    CFRelease(key);
    if (!set) chosen = CFPreferencesGetAppIntegerValue(CFSTR("screenW"), kCFPreferencesCurrentApplication, &set);
    int i = screen_pick(s, n, set && chosen > 0 ? (uint32_t)chosen : 0);
    char v[32]; snprintf(v, sizeof v, "%ux%u", s[i][0], s[i][1]);
    setenv("RT_DESKTOP", v, 1);
    rt_log("[ios] screen size: %s on a %ux%u screen (%s)\n", v, W, H, set && s[i][0] == (uint32_t)chosen ? "chosen" : "the default");
}
void I_steam_api64_dll_SteamAPI_RegisterCallback(CPU *c);
void I_galaxysteamwrapper64_dll_SteamAPI_RegisterCallback(CPU *c) {
    static int done; if (!done++) { small_file_cache(); fewer_workers(); sleepy_workers(); small_desktop(); }
    I_steam_api64_dll_SteamAPI_RegisterCallback(c);
}
#else
FORWARD(SteamAPI_RegisterCallback)
#endif
FORWARD(SteamAPI_UnregisterCallback)
FORWARD(SteamAPI_RegisterCallResult)
FORWARD(SteamAPI_UnregisterCallResult)
FORWARD(SteamInternal_ContextInit)
FORWARD(SteamInternal_CreateInterface)
FORWARD(SteamInternal_FindOrCreateUserInterface)
