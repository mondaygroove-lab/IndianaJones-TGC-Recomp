#!/usr/bin/env python3
"""Derive display_ios.c from framework/runtime/display.c: one UIScreen-backed display, no CoreGraphics (from the DOOM iOS port).
usage: gen_display_ios.py <repo root> [<output file>]"""
import sys
root = sys.argv[1] if len(sys.argv) > 1 else '.'
src = open(f'{root}/framework/runtime/display.c').read()
def rep(old, new):
    global src
    assert old in src, old[:40]
    src = src.replace(old, new, 1)
rep('// user32/gdi32 displays: monitors, display modes and gamma, backed by CoreGraphics.',
    '// GENERATED from framework/runtime/display.c by ios/scripts/gen_display_ios.py: do not edit.\n'
    '// user32/gdi32 displays on iOS: one display (the screen), backed by UIScreen through cocoa_ios.m.')
rep('#include <CoreGraphics/CoreGraphics.h>\n',
    '#include <CoreFoundation/CoreFoundation.h>\nvoid cocoa_ios_screen(int *w, int *h, int *hz);\ntypedef uint32_t CGDirectDisplayID;\n')
rep('static uint32_t mode_hz(CGDisplayModeRef m) { double r = CGDisplayModeGetRefreshRate(m); return r > 0 ? (uint32_t)(r + 0.5) : 60; }\n', '')
a = src.index('static void disp_init(void) {'); b = src.index('static int disp_count(void)')
new = r'''static void disp_fill(Disp *d, int sw, int sh, int shz) {
    d->id = 1; d->w = (uint32_t)sw; d->h = (uint32_t)sh; d->hz = (uint32_t)shz; d->x = d->y = 0;
    snap_ratio(&d->w, &d->h);
    // A screen whose shape is no simple ratio (the iPhone Duo's inner panel, 2852x2006, reduces to 1426:1003) got
    // no ladder below, so the game offered only the full panel size. Round it to the closest ratio with a
    // denominator up to 16 (17:12 there: 2822x1992), never larger than the panel; it is scaled to the screen anyway.
    {
        uint32_t g = d->w, b = d->h; while (b) { uint32_t t = g % b; g = b; b = t; }
        if (g && d->w / g > 64) {
            double r = (double)d->w / d->h, be = 1e9; uint32_t bp = 0, bq = 0;
            for (uint32_t q = 1; q <= 16; q++) {
                uint32_t p = (uint32_t)lround(r * q); double e = fabs((double)p / q - r);
                if (p && e < be - 1e-9) { be = e; bp = p; bq = q; }
            }
            if (bp) {
                uint32_t k = d->h / bq; if (k * bp > d->w) k = d->w / bp;
                if (bp & 1) k &= ~1u;   // even widths
                if (k) { d->w = k * bp; d->h = k * bq; }
            }
        }
    }
    d->capw = d->w; d->caph = d->h;
    // a ladder of common widths at the screen's own aspect ratio (Windows drivers list these as scaled modes)
    {
        uint32_t g = d->w, b = d->h; while (b) { uint32_t t = g % b; g = b; b = t; }
        uint32_t p = d->w / g, q = d->h / g;
        static const uint32_t widths[] = { 1280, 1440, 1600, 1680, 1920, 2240, 2560, 2880, 3200, 3840, 5120 };
        for (size_t i = 0; p <= 64 && i < sizeof widths / sizeof *widths; i++) {
            uint32_t k = widths[i] / p;
            if (p & 1) k &= ~1u;   // even widths
            if (k && k * p <= d->capw) add_mode(d, k * p, k * q, d->hz);
        }
    }
    d->nw = d->w; d->nh = d->h;
    add_mode(d, d->w, d->h, d->hz);
    // Refresh rates: every size also at 60, 40 and 30 Hz (the ones a ProMotion screen divides evenly), so the game's
    // video menu offers them. A rate the game picks becomes the frame rate cap (cocoa_ios_game_hz, boot_ios.m). The
    // current (desktop) rate is 60, for battery and heat; the screen's own top rate (120) is listed too.
    {
        static const uint32_t extra[] = { 60, 40, 30 };
        int n0 = d->nmodes;
        for (int i = 0; i < n0; i++)
            for (size_t r = 0; r < sizeof extra / sizeof *extra; r++)
                if (extra[r] < d->hz) add_mode(d, d->modes[i].w, d->modes[i].h, extra[r]);
        if (d->hz > 60) d->hz = 60;
    }
    qsort(d->modes, d->nmodes, sizeof(Mode), mode_cmp);
}
static void disp_log(const Disp *d) {
    rt_log("[display] DISPLAY1: %ux%u @ %u Hz primary, %d modes\n", d->nw, d->nh, d->hz, d->nmodes);
    if (getenv("RT_LIST_MODES")) for (int i = 0; i < d->nmodes; i++) rt_log("[display]   %ux%u @ %u\n", d->modes[i].w, d->modes[i].h, d->modes[i].hz);
}
static void disp_init(void) {
    int sw, sh, shz;
    cocoa_ios_screen(&sw, &sh, &shz);
    disp_fill(&disps[0], sw, sh, shz);
    disp_log(&disps[0]);
    ndisp = 1;
}
// The screen changed under the running game (an external display attached or removed): the display becomes the new
// screen with a mode ladder at its shape, and its current mode the one at the same step (the width closest to the
// current mode's), which the caller gives the game window. The game reads this table without a lock, so the new mode
// list is built aside and swapped in; the old one is left allocated (a reader may still hold it).
int display_ios_refresh(int sw, int sh, int shz, int *cw, int *ch) {
    pthread_once(&disp_once, disp_init);
    Disp *d = &disps[0], n; memset(&n, 0, sizeof n);
    uint32_t ow = d->w, oh = d->h;
    disp_fill(&n, sw, sh, shz);
    Mode best = { n.nw, n.nh, n.hz };
    for (int i = 0; i < n.nmodes; i++) {
        long dd = labs((long)n.modes[i].w - (long)ow), db = labs((long)best.w - (long)ow);
        if (dd < db) best = n.modes[i];
    }
    d->hz = n.hz; d->capw = n.capw; d->caph = n.caph; d->nw = n.nw; d->nh = n.nh;
    d->nmodes = 0; d->modes = n.modes; d->nmodes = n.nmodes;
    d->w = best.w; d->h = best.h;
    disp_log(d);
    rt_log("[display] screen changed: display mode %ux%u (was %ux%u)\n", d->w, d->h, ow, oh);
    *cw = (int)best.w; *ch = (int)best.h;
    return 1;
}
'''
src = src[:a] + new + src[b:]
# ChangeDisplaySettings with a refresh rate (DM_DISPLAYFREQUENCY): the game's choice becomes the frame rate cap; no DEVMODE
# (back to the desktop mode) is the desktop's 60
rep('    if (flags & 2) return;   // CDS_TEST\n',
    '    if (flags & 2) return;   // CDS_TEST\n'
    '    { extern void cocoa_ios_game_hz(unsigned hz);\n'
    '      uint32_t hz = dm && (rd32(dm + L->fields) & 0x400000u) ? rd32(dm + L->freq) : dm ? 0 : 60;\n'
    '      rt_log("[display] the game asks for %ux%u @ %u Hz (fields 0x%x)\\n", w, h, hz, dm ? rd32(dm + L->fields) : 0);\n'
    '      if (hz && hz != d->hz) { d->hz = hz; rt_log("[display] refresh rate %u Hz\\n", hz); }\n'
    '      if (hz) cocoa_ios_game_hz(hz); }\n')
a = src.index('    const char *apply = getenv("RT_GAMMA");')
b = src.index('    pthread_mutex_unlock(&gamma_mu);\n    RET(1);\n}\n', a)
src = src[:a] + src[b:]
open(sys.argv[2] if len(sys.argv) > 2 else f'{root}/ios/build/display_ios.c', 'w').write(src)
