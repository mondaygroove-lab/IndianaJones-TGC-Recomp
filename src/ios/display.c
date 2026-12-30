// The framework's display.c with the phone's screen sizes in its list of modes (screen_sizes.h), for the game's own
// Resolution menu. Compiled in its place (Makefile, PLATFORM=ios): the framework itself stays as it is.
#define host_displays phone_displays
#include "../../framework/win64/runtime/display.c"
#undef host_displays
#include "screen_sizes.h"
int host_displays(HostDisplay *displays, int max);
int phone_displays(HostDisplay *displays, int max) {
    int n = host_displays(displays, max); if (n < 1) return n;
    HostDisplay *d = &displays[0]; uint32_t s[SCREEN_SIZES][2];
    int c = screen_sizes(d->current.pixel_width, d->current.pixel_height, s);
    HostDisplayMode *m = realloc(d->modes, sizeof *m * (size_t)(d->mode_count + c)); if (!m) return n;
    d->modes = m;
    for (int i = 0; i < c; i++) m[d->mode_count++] = (HostDisplayMode){ .pixel_width = s[i][0], .pixel_height = s[i][1], .refresh_hz = d->current.refresh_hz };
    return n;
}
