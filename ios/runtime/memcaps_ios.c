// Settings > Indiana Jones and the Great Circle > Graphics > "Texture pool" over the game's texture quality setting.
//
// The texture quality setting sizes id Tech's streaming pool (is_poolSize) in idGameSettings (0x1414222d0): 1024,
// 1536, 2048, 3072, 4096 or 4608 MB. ios/Makefile builds that code with each of those numbers passed through
// ios_pool_clamp, so High or Ultra texture quality keeps its other settings but the pool stays at the app's setting:
// the game sets the cvar itself, at its usual time, only to a smaller number (changing it ourselves while a level
// loads made the engine stop: "Unsupported heap size").
#include <stdlib.h>
void rt_log(const char *fmt, ...);
unsigned ios_pool_clamp(unsigned mb) {
    const char *e = getenv("RT_POOL_MB"); unsigned cap = e ? (unsigned)atoi(e) : 0;
    unsigned v = cap && mb > cap ? cap : mb;
    rt_log("[memory] texture quality sets the texture pool to %u MB%s (Settings: %u MB)\n", v, v != mb ? " instead of its own size" : "", cap);
    return v;
}

// The shadow quality setting's shadow map atlas (r_shadowAtlasWidth and Height, 0x141422000): at most 4096, a quarter
// of the memory of 8192 (about 64 MB instead of 256 MB at 32 bits); the quality's other shadow settings stay as chosen.
// RT_SHADOW_MAX=8192: the game's own size.
unsigned ios_shadow_clamp(unsigned size) {
    const char *e = getenv("RT_SHADOW_MAX"); unsigned cap = e ? (unsigned)atoi(e) : 4096;
    unsigned v = cap && size > cap ? cap : size;
    rt_log("[memory] shadow quality sets the shadow map atlas to %u%s\n", v, v != size ? " instead of its own size" : "");
    return v;
}
