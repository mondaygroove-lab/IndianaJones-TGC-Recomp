// Indiana Jones and the Great Circle on Recomp-Framework's win64 target: the game's settings (see framework/win64/runtime/game.h). Every name
// the runtime needs for this game comes from here.
#include "game.h"
#include <stdlib.h>

// The GOG release: nothing of it needs the Steam client, so the runtime's Steam layer always runs offline. The game's
// Steam calls reach that layer through GOG's wrapper DLL (src/galaxy_steam.c).
__attribute__((constructor)) static void gog_offline(void) { setenv("INDIANAJONESANDTHEGREATCIRCLE_STEAM_OFFLINE", "1", 1); }
#ifdef HOST_IOS
// The game's thread priorities reach iOS (the runtime's handles.c). Without this every thread runs at the same default one.
// The game's own: reading from the disk and the controller above normal, the job workers normal. None of these goes below
// normal, so no texture work is sent to the small cores. RT_THREAD_QOS can't be switched off by a value: leave it out here.
__attribute__((constructor)) static void thread_priorities(void) { setenv("RT_THREAD_QOS", "1", 0); }
#endif

const RtGame rt_game = {
    .name = "Indiana Jones and the Great Circle",
    .exe = "TheGreatCircle.exe",                         // the Windows executable in the game folder
    .win_dir = "C:\\GOG Games\\Indiana Jones and the Great Circle",     // where the game believes it is installed (no trailing backslash)
    .data_name = "indiana-jones-and-the-great-circle-recomp",                  // ~/Library/Application Support/indiana-jones-and-the-great-circle-recomp: other drives, saves, settings
    .log_name = "IndianaJonesandtheGreatCircle-recomp",        // ~/Library/Logs/IndianaJonesandtheGreatCircle-recomp.log
    .env_prefix = "INDIANAJONESANDTHEGREATCIRCLE",           // INDIANAJONESANDTHEGREATCIRCLE_GAME_DIR, INDIANAJONESANDTHEGREATCIRCLE_STEAM_OFFLINE, INDIANAJONESANDTHEGREATCIRCLE_CLOUD ...
    .steam_folder = "The Great Circle",       // steamapps/common/The Great Circle, for finding the game
    .steam_app_id = 2677660,         // the game's Steam app ID (0: no Steam)
    .steam_remote_storage = RT_STEAM_STORAGE_LOCAL,   // its profile (settings, the EULA) and saves go only through Steam's
                                                      // storage API: kept on this Mac, in the data folder's steam_cloud/
    .relaunch_prefix = "TheGreatCircle",        // the game starting an exe named TheGreatCircle* relaunches the app
    .computer_name = "MAC",
    // The GOG release's exe is plain: it is translated and loaded as it is. Any other build is refused.
    .exe_sha256 = "16eab3f4827d37ef93111173a831b0f668ef8bdffa4442c740f2574f23dcc120",
    .steam_offline_logged_off = 1,   // no online sign-in to wait for
    .offline_no_http = 1,            // and no web requests
    // CPUID reports AVX2, as in the Steam port, and the AVX2 code is translated (RECOMP_AVX in the Makefile). In this exe
    // that is Intel's texture compressor and a few others, each with SSE versions it would use with 0 here
    .cpu_avx2 = 1,
    // id Tech hides the cursor and re-centers it every frame
    .virtual_cursor = 1,
    // Temporal anti-aliasing off (r_antialiasing 4 is the game's default): its resolve smears and flashes on this
    // renderer (every other frame blurred, some frames one flat color) until that pass is fixed
    // No safe-mode question after a session that didn't end cleanly: the runtime answers "Yes" to every message box, and
    // safe mode deletes the saved video settings (TheGreatCircleConfig.local), so they were lost at every launch
#ifdef HOST_IOS
    // Found in the DOOM and Wolfenstein iPhone ports: memory given back beside data still in use on a 16 KB page, and
    // videos silent after the audio device was reset
    .decommit_within_host_pages = 1,
    .mastering_voice_starts_engine = 1,
#endif
#ifdef HOST_IOS
    // (r_mode -1, r_renderWidth / Height 0: the size of the screen the game is given, galaxy_steam.c, and not the one its
    // settings kept: a kept size won over a larger screen chosen since, F_140c9ab60)
    .extra_args = (const char *const[]){ "+set", "r_antialiasing", "0", "+set", "com_safemodeCheckAfterCrash", "0",
                                         "+set", "r_mode", "-1", "+set", "r_renderWidth", "0", "+set", "r_renderHeight", "0", NULL },
#else
    .extra_args = (const char *const[]){ "+set", "r_antialiasing", "0", "+set", "com_safemodeCheckAfterCrash", "0", NULL },
#endif
};
