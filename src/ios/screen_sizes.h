// The picture sizes offered on the phone: by the SCREEN button (touch_controls.m), in the game's own Resolution menu
// (display.c) and at launch (../galaxy_steam.c). All of one shape, the screen's, since the game's menu groups sizes by their
// exact ratio: whole multiples of the ratio in small numbers (an iPhone Air's 2736x1260 is 76:35, which the runtime's own
// list of common widths has nothing for, so the menu had two sizes).
#include <math.h>
#include <stdint.h>
enum { SCREEN_SIZES = 6 };
// The width chosen, kept for each screen by its size in pixels: a foldable phone has two. ("screenW" alone: IPA 16's, for all)
#define SCREEN_KEY "screenW-%ux%u"
static inline int screen_sizes(uint32_t W, uint32_t H, uint32_t out[SCREEN_SIZES][2]) {   // smallest first
    if (!W || !H) return 0;
    uint32_t a = 0, b = 0, p, q; double r = (double)W / H, best = 1;
    for (q = 1; q <= 16 && !a; q++) {   // (display.c moves sizes within 0.2 % of a simple ratio onto it: the same here)
        p = (uint32_t)lround(r * q); if (p && fabs((double)p / q - r) / r <= 0.002) { a = p; b = q; }
    }
    if (!a) { uint32_t g = W, m = H; while (m) { uint32_t t = g % m; g = m; m = t; } if (g >= 18) { a = W / g; b = H / g; } }
    for (q = 17; q <= 48 && !b; q++) { p = (uint32_t)lround(r * q); double e = fabs((double)p / q - r) / r; if (e < best) { best = e; a = p; out[0][1] = q; } }
    if (!b) b = out[0][1];
    uint32_t top = W / a < H / b ? W / a : H / b; int n = 0;
    if (a * top != W || b * top != H) while (top > 1 && ((a * top) & 1 || (b * top) & 1)) top--;   // (even, but for the screen's own)
    static const double part[SCREEN_SIZES] = { 0.5, 0.56, 2 / 3.0, 7 / 9.0, 8 / 9.0, 1 };
    for (int i = 0; i < SCREEN_SIZES; i++) {
        uint32_t k = i == SCREEN_SIZES - 1 ? top : (uint32_t)lround(top * part[i] / 2) * 2, w = a * k, h = b * k;
        if (i < SCREEN_SIZES - 1 && ((w | h) & 1)) continue;
        if ((uint64_t)w * h < 690000 || (n && out[n - 1][0] >= w)) continue;
        out[n][0] = w; out[n][1] = h; n++;
    }
    return n;
}
// The size to start with: the one chosen (0: none), or the largest under 1.6 million pixels (galaxy_steam.c says why)
static inline int screen_pick(uint32_t s[SCREEN_SIZES][2], int n, uint32_t chosen) {
    int at = 0;
    for (int i = 0; i < n; i++) if (s[i][0] == chosen) return i;
    for (int i = 0; i < n; i++) if ((uint64_t)s[i][0] * s[i][1] <= 1600000) at = i;
    return at;
}
