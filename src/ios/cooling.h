// Automatic cooling (the COOL button, touch_controls.m), looked at once a second. While the phone says it is hot (iOS's
// thermal state: 2 serious, 3 critical) the 3D is drawn smaller, a step every 20 seconds, the first after 20 as well
// (the size is the last thing to go); a minute without heat gives
// a step back. Never under about 900 pixels across, unless it is critical: a low SCREEN size is already the saving.
#include <stdint.h>
typedef struct { int step; double hot, cool; } Cooling;   // step: 0 none, 1 to 3
static inline void cooling_tick(Cooling *c, int thermal, double seconds) {
    if (thermal >= 2) {
        c->cool = 0; c->hot += seconds;
        if (thermal >= 3) { c->step = 3; c->hot = 0; }
        else if (c->hot >= 20) { if (c->step < 3) c->step++; c->hot = 0; }
    } else {
        c->hot = 0; c->cool += seconds;
        if (c->cool >= 60) { if (c->step) c->step--; c->cool = 0; }
    }
}
static inline int cooling_scale(const Cooling *c, int thermal, int width) {   // the largest render scale in %, 0 for any
    static const int scale[4] = { 0, 70, 60, 50 };
    int s = scale[c->step];
    if (!s || !width || thermal >= 3) return s;
    int least = (88000 + width - 1) / width;   // 880 pixels
    return s >= least ? s : least < 100 ? least : 100;
}
static inline int cooling_fps(int thermal) { return thermal >= 3 ? 20 : thermal == 2 ? 30 : 0; }
